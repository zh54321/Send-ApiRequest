<#
.SYNOPSIS
    Sends a single API request with retry, pagination, and robust error parsing.

.DESCRIPTION
    Send-ApiRequest is a generic wrapper around Invoke-RestMethod.
    It supports automatic pagination, retry logic for transient failures,
    custom headers/query parameters, proxy usage, and improved response error parsing.
	
    .LINK
    https://github.com/zh54321/Send-ApiRequest
#>

function Add-ApiQueryParameters {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [string]$Uri,

        [hashtable]$QueryParameters
    )

    if (-not $QueryParameters -or $QueryParameters.Count -eq 0) {
        return $Uri
    }

    $pairs = foreach ($entry in $QueryParameters.GetEnumerator()) {
        $value = $entry.Value
        if ($value -is [System.Collections.IEnumerable] -and -not ($value -is [string])) {
            $value = ($value -join ',')
        }

        "{0}={1}" -f $entry.Key, [uri]::EscapeDataString([string]$value)
    }

    $queryString = ($pairs -join '&')
    $fragmentIndex = $Uri.IndexOf('#')

    if ($fragmentIndex -ge 0) {
        $baseUri = $Uri.Substring(0, $fragmentIndex)
        $fragment = $Uri.Substring($fragmentIndex)
    }
    else {
        $baseUri = $Uri
        $fragment = ''
    }

    if ($baseUri -match '\?') {
        $separator = if ($baseUri.EndsWith('?') -or $baseUri.EndsWith('&')) { '' } else { '&' }
    }
    else {
        $separator = '?'
    }

    return "$baseUri$separator$queryString$fragment"
}

function Get-ApiErrorDetails {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [System.Management.Automation.ErrorRecord]$ErrorRecord
    )

    $statusCode = $null
    $errorCode = $null
    $errorMessage = $null
    $rawBody = $null

    if ($ErrorRecord.Exception.Response) {
        $response = $ErrorRecord.Exception.Response

        if ($null -ne $response.StatusCode) {
            try {
                if ($response.StatusCode -is [int]) {
                    $statusCode = [int]$response.StatusCode
                }
                elseif ($response.StatusCode.PSObject.Properties.Name -contains 'value__') {
                    $statusCode = [int]$response.StatusCode.value__
                }
                else {
                    $statusCode = [int]$response.StatusCode
                }
            } catch {
            }
        }

        try {
            # Compare by type name: [System.Net.Http.HttpResponseMessage] is not a
            # resolvable type literal on Windows PowerShell 5.1 and would throw here.
            if ($response.GetType().FullName -eq 'System.Net.Http.HttpResponseMessage') {
                $rawBody = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
            }
            elseif ($response.PSObject.Methods.Name -contains 'GetResponseStream') {
                $stream = $response.GetResponseStream()
                if ($stream) {
                    $reader = New-Object System.IO.StreamReader($stream)
                    $rawBody = $reader.ReadToEnd()
                    $reader.Close()
                    $stream.Close()
                }
            }
            elseif ($response.PSObject.Properties.Name -contains 'Content' -and $response.Content) {
                if ($response.Content -is [string]) {
                    $rawBody = $response.Content
                }
                elseif ($response.Content.PSObject.Methods.Name -contains 'ReadAsStringAsync') {
                    $rawBody = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
                }
            }
        } catch {
            Write-Debug "Error body extraction failed: $($_.Exception.Message)"
        }
    }

    if ([string]::IsNullOrWhiteSpace($rawBody) -and $ErrorRecord.ErrorDetails -and $ErrorRecord.ErrorDetails.Message) {
        $rawBody = $ErrorRecord.ErrorDetails.Message
    }

    if (-not [string]::IsNullOrWhiteSpace($rawBody)) {
        try {
            $parsedError = $rawBody | ConvertFrom-Json -ErrorAction Stop

            if ($parsedError.error) {
                $errorCode = [string]$parsedError.error.code
                $errorMessage = [string]$parsedError.error.message
            }
            else {
                if ($parsedError.code) { $errorCode = [string]$parsedError.code }
                if ($parsedError.message) { $errorMessage = [string]$parsedError.message }
            }
        } catch {
        }
    }

    if ([string]::IsNullOrWhiteSpace($errorMessage) -and $ErrorRecord.Exception.Message) {
        $errorMessage = ($ErrorRecord.Exception.Message -split "`r?`n")[0]
    }

    return [pscustomobject]@{
        StatusCode   = $statusCode
        ErrorCode    = $errorCode
        ErrorMessage = $errorMessage
        RawBody      = $rawBody
    }
}

function Get-ApiErrorCategory {
    [CmdletBinding()]
    param (
        [int]$StatusCode
    )

    switch ($StatusCode) {
        400 { return [System.Management.Automation.ErrorCategory]::InvalidArgument }
        401 { return [System.Management.Automation.ErrorCategory]::AuthenticationError }
        403 { return [System.Management.Automation.ErrorCategory]::PermissionDenied }
        404 { return [System.Management.Automation.ErrorCategory]::ObjectNotFound }
        409 { return [System.Management.Automation.ErrorCategory]::ResourceExists }
        429 { return [System.Management.Automation.ErrorCategory]::LimitsExceeded }
        500 { return [System.Management.Automation.ErrorCategory]::InvalidResult }
        502 { return [System.Management.Automation.ErrorCategory]::ProtocolError }
        503 { return [System.Management.Automation.ErrorCategory]::ResourceUnavailable }
        504 { return [System.Management.Automation.ErrorCategory]::OperationTimeout }
        default { return [System.Management.Automation.ErrorCategory]::NotSpecified }
    }
}

function Get-ApiNextLink {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        $Response
    )

    foreach ($propertyName in @('@odata.nextLink', 'nextLink', 'odata.nextLink')) {
        if ($Response.PSObject.Properties.Name -contains $propertyName) {
            $nextLink = [string]$Response.$propertyName
            if (-not [string]::IsNullOrWhiteSpace($nextLink)) {
                return $nextLink
            }
        }
    }

    return $null
}

function Get-ApiLogUri {
    # Scheme, host, port and path only. The query string (for example a pagination skip token)
    # is replaced by a marker and the fragment is dropped, so neither is printed or reported.
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [string]$Uri
    )

    $parsedUri = $null
    if ([uri]::TryCreate($Uri, [System.UriKind]::Absolute, [ref]$parsedUri)) {
        $logUri = "{0}://{1}{2}" -f $parsedUri.Scheme, $parsedUri.Authority, $parsedUri.AbsolutePath
        $hasQuery = -not [string]::IsNullOrEmpty($parsedUri.Query)
    }
    else {
        $logUri = ($Uri -split '[?#]', 2)[0]
        $hasQuery = $Uri.Contains('?')
    }

    if ($hasQuery) {
        $logUri += '?[omitted]'
    }

    return $logUri
}

function Test-ApiSameOrigin {
    # True if Uri is an absolute URI with the same scheme, host and effective port as Reference.
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [uri]$Reference,

        [string]$Uri
    )

    $candidate = $null
    if ([string]::IsNullOrWhiteSpace($Uri) -or -not [uri]::TryCreate($Uri, [System.UriKind]::Absolute, [ref]$candidate)) {
        return $false
    }

    return (
        [string]::Equals($candidate.Scheme, $Reference.Scheme, [System.StringComparison]::OrdinalIgnoreCase) -and
        [string]::Equals($candidate.Host, $Reference.Host, [System.StringComparison]::OrdinalIgnoreCase) -and
        $candidate.Port -eq $Reference.Port
    )
}

function Get-ApiProviderToken {
    # Runs the caller's access token provider once and validates its output.
    # Returns the token, or the id and a fixed message of the failure. Provider output and
    # error text are never returned, written or read, because they may contain secrets.
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [scriptblock]$AccessTokenProvider
    )

    $failedMessage = 'The access token provider failed. No request was sent.'
    $invalidMessage = 'The access token provider must return exactly one non-empty string containing only the raw token, without a "Bearer " prefix or whitespace. No request was sent.'

    # Set explicitly: PowerShell would otherwise resolve these names through the caller's scopes.
    $output = @()
    $completed = $false

    try {
        # One-pass loop: a break or continue issued by the provider stops here instead of
        # unwinding into the retry and pagination loops of Send-ApiRequest. $completed then
        # stays $false.
        foreach ($null in 1) {
            # 2>&1 keeps non-terminating provider errors out of this module's error stream.
            $output = @(& $AccessTokenProvider 2>&1)
            $completed = $true
        }
    }
    catch [System.Management.Automation.PipelineStoppedException] {
        throw
    }
    catch {
        # The exception text may contain secrets and is deliberately not read.
        return [pscustomobject]@{ Token = $null; FailureId = 'AccessTokenProviderFailed'; Message = $failedMessage }
    }

    if (-not $completed) {
        return [pscustomobject]@{ Token = $null; FailureId = 'AccessTokenProviderFailed'; Message = $failedMessage }
    }

    foreach ($item in $output) {
        if ($item -is [System.Management.Automation.ErrorRecord]) {
            return [pscustomobject]@{ Token = $null; FailureId = 'AccessTokenProviderFailed'; Message = $failedMessage }
        }
    }

    if ($output.Count -ne 1) {
        return [pscustomobject]@{ Token = $null; FailureId = 'AccessTokenProviderInvalidOutput'; Message = $invalidMessage }
    }

    $token = $output[0]
    if (-not ($token -is [string]) -or [string]::IsNullOrWhiteSpace($token) -or $token -match '[\s\p{Cc}]') {
        return [pscustomobject]@{ Token = $null; FailureId = 'AccessTokenProviderInvalidOutput'; Message = $invalidMessage }
    }

    return [pscustomobject]@{ Token = [string]$token; FailureId = $null; Message = $null }
}

function New-ApiErrorRecord {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [System.Exception]$Exception,

        [Parameter(Mandatory)]
        [string]$ErrorId,

        [Parameter(Mandatory)]
        [System.Management.Automation.ErrorCategory]$Category
    )

    return New-Object System.Management.Automation.ErrorRecord($Exception, $ErrorId, $Category, $null)
}

function Send-ApiRequest {
    <#
    .SYNOPSIS
        Sends a single HTTP request to any API with retry, pagination, and detailed error parsing.

    .DESCRIPTION
        Wraps Invoke-RestMethod for resilient API calls.
        Handles transient API failures (429/500/502/503/504) with exponential backoff, follows pagination links,
        and extracts structured error details from API response bodies.

    .PARAMETER Method
        HTTP method to use: GET, POST, PATCH, PUT, DELETE.

    .PARAMETER Uri
        Absolute request URI.

    .PARAMETER AccessToken
        Optional bearer token. If provided, Authorization header is set to "Bearer <token>".
        Cannot be combined with -AccessTokenProvider.

    .PARAMETER AccessTokenProvider
        Optional script block that returns the current access token. It is called before every
        HTTP attempt (first request, each page, each retry), so long runs can pick up a
        refreshed token. It must return exactly one non-empty string: the raw token, without
        "Bearer " or whitespace. Named only; cannot be combined with -AccessToken or an
        Authorization header in -AdditionalHeaders. -Uri must be an absolute http or https URI.

        If the provider fails or returns invalid output, no request is sent and a terminating
        error is raised (id AccessTokenProviderFailed or AccessTokenProviderInvalidOutput) that
        contains no provider text. PowerShell itself still records the provider's own errors in
        $Error and -ErrorVariable, so keep tokens out of its error messages.

        Pagination links that are not absolute or point to a different scheme, host or port are
        not followed: a non-terminating error ApiContinuationOriginRejected is written and
        nothing is returned. Verbose output and HTTP error records show query strings as
        "?[omitted]".

    .PARAMETER Body
        Optional request body.
        By default, non-string bodies are serialized as JSON.

    .PARAMETER MaxRetries
        Maximum retry attempts for transient status codes (429, 500, 502, 503, 504).
        Default: 6

    .PARAMETER UserAgent
        User-Agent header value.

    .PARAMETER Proxy
        Optional proxy URL (for example http://127.0.0.1:8080).

    .PARAMETER SkipCertificateCheck
        If set, forwards SkipCertificateCheck to Invoke-RestMethod.
        If not supported by the current PowerShell runtime, a warning is shown and execution continues.

    .PARAMETER DisablePagination
        Disables automatic following of nextLink pagination.

    .PARAMETER VerboseMode
        Writes request and pagination progress to console.

    .PARAMETER Silent
        Suppresses informational retry and failure host output.
        Errors are still emitted via Write-Error.

    .PARAMETER RawJson
        Returns JSON string output instead of PowerShell objects.

    .PARAMETER QueryParameters
        Hashtable of query parameters to append to the initial URI.

    .PARAMETER AdditionalHeaders
        Additional headers merged into the request (overrides defaults if same key is provided).

    .PARAMETER JsonDepthRequest
        JSON serialization depth for request body conversion.

    .PARAMETER JsonDepthResponse
        JSON serialization depth when using -RawJson.

    .EXAMPLE
        Send-ApiRequest -Method GET -Uri 'https://management.azure.com/subscriptions?api-version=2022-12-01' -AccessToken $token

    .EXAMPLE
        $provider = { Get-CurrentAccessToken }
        Send-ApiRequest -Method GET -Uri 'https://graph.microsoft.com/v1.0/users' -AccessTokenProvider $provider

        Get-CurrentAccessToken stands for the caller's own function that returns a valid token.

    .EXAMPLE
        Send-ApiRequest -Method GET -Uri 'https://graph.microsoft.com/v1.0/users' -AccessToken $token -QueryParameters @{ '$top' = 50 }

    .EXAMPLE
        Send-ApiRequest -Method POST -Uri 'https://api.contoso.local/v1/items' `
            -Body @{ name = 'item01'; enabled = $true } `
            -AdditionalHeaders @{ 'x-trace-id' = 'abc123' }
    #>
    # Positions are explicit so that existing positional calls bind exactly as before and
    # -AccessTokenProvider stays named only.
    [CmdletBinding()]
    param (
        [Parameter(Mandatory, Position = 0)]
        [ValidateSet("GET", "POST", "PATCH", "PUT", "DELETE")]
        [string]$Method,

        [Parameter(Mandatory, Position = 1)]
        [string]$Uri,

        [Parameter(Position = 2)]
        [string]$AccessToken,

        [scriptblock]$AccessTokenProvider,

        [Parameter(Position = 3)]
        [object]$Body,

        [Parameter(Position = 4)]
        [int]$MaxRetries = 6,

        [Parameter(Position = 5)]
        [string]$UserAgent = "Mozilla/5.0 (Windows NT 10.0; Microsoft Windows 10.0.19045; en-us) PowerShell/7.5.0",

        [Parameter(Position = 6)]
        [string]$Proxy,

        [switch]$SkipCertificateCheck,
        [switch]$DisablePagination,
        [switch]$VerboseMode,
        [switch]$Silent,
        [switch]$RawJson,

        [Parameter(Position = 7)]
        [hashtable]$QueryParameters,

        [Parameter(Position = 8)]
        [hashtable]$AdditionalHeaders,

        [Parameter(Position = 9)]
        [int]$JsonDepthRequest = 10,

        [Parameter(Position = 10)]
        [int]$JsonDepthResponse = 10
    )

    $useProvider = $PSBoundParameters.ContainsKey('AccessTokenProvider')

    if ($useProvider) {
        $conflictMessage = $null

        if ($PSBoundParameters.ContainsKey('AccessToken')) {
            $conflictMessage = 'Use either -AccessToken or -AccessTokenProvider, not both.'
        }
        elseif ($null -eq $AccessTokenProvider) {
            $conflictMessage = '-AccessTokenProvider must not be null.'
        }
        elseif ($AdditionalHeaders) {
            foreach ($key in $AdditionalHeaders.Keys) {
                if ([string]::Equals([string]$key, 'Authorization', [System.StringComparison]::OrdinalIgnoreCase)) {
                    $conflictMessage = 'Do not combine -AccessTokenProvider with an Authorization header in -AdditionalHeaders.'
                    break
                }
            }
        }

        if ($conflictMessage) {
            $PSCmdlet.ThrowTerminatingError((New-ApiErrorRecord -Exception (New-Object System.ArgumentException($conflictMessage)) -ErrorId 'AccessTokenParameterConflict' -Category InvalidArgument))
        }
    }

    $retryableStatusCodes = @(429, 500, 502, 503, 504)
    $results = New-Object 'System.Collections.Generic.List[object]'
    $seenNextLinks = New-Object 'System.Collections.Generic.HashSet[string]'
    $sawValueResponse = $false
    $irmSupportsSkipCertificateCheck = (Get-Command Invoke-RestMethod).Parameters.ContainsKey('SkipCertificateCheck')

    $headers = @{
        'User-Agent' = $UserAgent
    }

    if ($AccessToken) {
        $headers['Authorization'] = "Bearer $AccessToken"
    }

    if ($AdditionalHeaders) {
        foreach ($key in $AdditionalHeaders.Keys) {
            $headers[$key] = $AdditionalHeaders[$key]
        }
    }

    if (-not $headers.ContainsKey('Content-Type')) {
        $headers['Content-Type'] = 'application/json'
    }

    if (-not $headers.ContainsKey('Accept')) {
        $headers['Accept'] = 'application/json'
    }

    $currentUri = Add-ApiQueryParameters -Uri $Uri -QueryParameters $QueryParameters
    $requestMethod = $Method
    $requestBody = $Body

    # Provider mode: the initial URI defines the only origin a token may be sent to.
    $initialUri = $null
    if ($useProvider) {
        if (-not [uri]::TryCreate($currentUri, [System.UriKind]::Absolute, [ref]$initialUri) -or
            $initialUri.Scheme -notin @('http', 'https')) {
            $PSCmdlet.ThrowTerminatingError((New-ApiErrorRecord -Exception (New-Object System.ArgumentException('With -AccessTokenProvider, -Uri must be an absolute http or https URI.')) -ErrorId 'AccessTokenParameterConflict' -Category InvalidArgument))
        }
    }

    while (-not [string]::IsNullOrWhiteSpace($currentUri)) {
        $retryCount = 0
        $response = $null

        do {
            $irmParams = @{
                Uri         = $currentUri
                Method      = $requestMethod
                Headers     = $headers
                ErrorAction = 'Stop'
            }

            if ($Proxy) {
                $irmParams['Proxy'] = $Proxy
            }

            if ($SkipCertificateCheck) {
                if ($irmSupportsSkipCertificateCheck) {
                    $irmParams['SkipCertificateCheck'] = $true
                }
                elseif (-not $Silent) {
                    Write-Warning "SkipCertificateCheck is not supported by this PowerShell version. Continuing without it."
                }
            }

            if ($null -ne $requestBody) {
                if ($requestBody -is [byte[]]) {
                    $irmParams['Body'] = $requestBody
                }
                else {
                    if ($requestBody -is [string]) {
                        $bodyString = $requestBody
                    }
                    else {
                        $bodyString = ($requestBody | ConvertTo-Json -Depth $JsonDepthRequest -Compress)
                    }

                    # Send pre-encoded UTF-8 bytes. Windows PowerShell 5.1 otherwise encodes a
                    # string body using the system ANSI code page, corrupting non-ASCII content
                    # (a charset in the Headers hashtable is ignored by that runtime).
                    $irmParams['Body'] = [System.Text.Encoding]::UTF8.GetBytes($bodyString)
                }
            }

            # Provider mode: resolve a token for this attempt only, outside the HTTP try/catch so
            # provider failures never reach HTTP error parsing or retries. A per-attempt copy of
            # the headers keeps earlier tokens and the caller's hashtable untouched.
            if ($useProvider) {
                $resolvedToken = Get-ApiProviderToken -AccessTokenProvider $AccessTokenProvider
                if ($resolvedToken.FailureId) {
                    $PSCmdlet.ThrowTerminatingError((New-ApiErrorRecord -Exception (New-Object System.Security.Authentication.AuthenticationException($resolvedToken.Message)) -ErrorId $resolvedToken.FailureId -Category AuthenticationError))
                }

                $attemptHeaders = $headers.Clone()
                $attemptHeaders['Authorization'] = "Bearer $($resolvedToken.Token)"
                $irmParams['Headers'] = $attemptHeaders
            }

            try {
                if ($VerboseMode) {
                    $logUri = if ($useProvider) { Get-ApiLogUri -Uri $currentUri } else { $currentUri }
                    Write-Host ("[*] Request [{0}]: {1}" -f $requestMethod, $logUri)
                }

                $response = Invoke-RestMethod @irmParams
                break
            }
            catch {
                $errorDetails = Get-ApiErrorDetails -ErrorRecord $_
                $statusCode = $errorDetails.StatusCode

                if ($statusCode -in $retryableStatusCodes -and $retryCount -lt $MaxRetries) {
                    $retryDelaySeconds = [int][math]::Pow(2, $retryCount)

                    if (-not $Silent) {
                        if ($statusCode -eq 429) {
                            Write-Host ("[i] Request was throttled (429). Retrying automatically in {0}s (attempt {1}/{2}). No action needed." -f $retryDelaySeconds, ($retryCount + 1), $MaxRetries)
                        }
                        else {
                            Write-Host ("[i] Request hit a temporary API error ({0}). Retrying automatically in {1}s (attempt {2}/{3})." -f $statusCode, $retryDelaySeconds, ($retryCount + 1), $MaxRetries)
                        }
                    }

                    Start-Sleep -Seconds $retryDelaySeconds
                    $retryCount++
                    continue
                }

                $displayStatus = if ($statusCode) { $statusCode } else { "unknown" }
                $displayCode = if ($errorDetails.ErrorCode) { $errorDetails.ErrorCode } else { "unknown_error" }
                $displayMessage = if ($errorDetails.ErrorMessage) { $errorDetails.ErrorMessage } else { "No error message returned by API." }

                if (-not $Silent) {
                    Write-Host ("[!] API Request failed with status {0}: {1} - {2}" -f $displayStatus, $displayCode, $displayMessage)
                }

                $msg = "API request failed with status ${displayStatus}: $displayCode - $displayMessage"
                $exception = New-Object System.Exception($msg)
                $errorTarget = if ($useProvider) { Get-ApiLogUri -Uri $currentUri } else { $currentUri }
                $errorRecord = New-Object System.Management.Automation.ErrorRecord(
                    $exception,
                    "ApiRequestFailed",
                    (Get-ApiErrorCategory -StatusCode $statusCode),
                    $errorTarget
                )
                Write-Error -ErrorRecord $errorRecord
                return
            }
        } while ($retryCount -le $MaxRetries)

        if ($null -eq $response) {
            return
        }

        $valueProperty = $response.PSObject.Properties |
            Where-Object { $_.Name -ceq 'value' } |
            Select-Object -First 1

        $isODataCollection = $false
        if ($valueProperty -and -not ($response -is [System.Xml.XmlNode])) {
            $value = $valueProperty.Value
            $isODataCollection = (
                $null -eq $value -or (
                    $value -is [System.Collections.IEnumerable] -and
                    -not ($value -is [string]) -and
                    -not ($value -is [System.Collections.IDictionary]) -and
                    -not ($value -is [System.Xml.XmlNode])
                )
            )
        }

        if ($isODataCollection) {
            $sawValueResponse = $true

            if ($null -ne $value) {
                foreach ($item in @($value)) {
                    $results.Add($item)
                }
            }
        }
        else {
            $results.Add($response)
        }

        if ($DisablePagination) {
            break
        }

        $nextLink = Get-ApiNextLink -Response $response
        if ([string]::IsNullOrWhiteSpace($nextLink)) {
            break
        }

        if (-not $seenNextLinks.Add($nextLink)) {
            Write-Warning "Pagination aborted because the API returned a repeated nextLink."
            break
        }

        # Provider mode: never send a token to another origin. The rejected link is not shown
        # anywhere, because it may carry sensitive query parameters.
        if ($useProvider -and -not (Test-ApiSameOrigin -Reference $initialUri -Uri $nextLink)) {
            $originMessage = 'Pagination stopped: the next-page link is not an absolute URI with the same scheme, host and port as the initial request. No token was sent to it.'
            Write-Error -ErrorRecord (New-ApiErrorRecord -Exception (New-Object System.Security.SecurityException($originMessage)) -ErrorId 'ApiContinuationOriginRejected' -Category SecurityError)
            return
        }

        if ($VerboseMode) {
            $logUri = if ($useProvider) { Get-ApiLogUri -Uri $nextLink } else { $nextLink }
            Write-Host ("[*] Following pagination link: {0}" -f $logUri)
        }

        $currentUri = $nextLink
        $requestMethod = 'GET'
        $requestBody = $null
    }

    if ($results.Count -eq 0) {
        $output = @()
    }
    elseif ($sawValueResponse -or $results.Count -ne 1) {
        $output = $results.ToArray()
    }
    else {
        $output = $results[0]
    }

    if ($RawJson) {
        if ($results.Count -eq 0) {
            return '[]'
        }

        if ($sawValueResponse) {
            return ConvertTo-Json -InputObject $output -Depth $JsonDepthResponse
        }

        $jsonOutput = $output | ConvertTo-Json -Depth $JsonDepthResponse
        return $jsonOutput
    }

    return $output
}

Export-ModuleMember -Function Send-ApiRequest
