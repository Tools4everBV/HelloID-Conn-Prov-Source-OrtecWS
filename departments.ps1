########################################################################
# HelloID-Conn-Prov-Source-OrtecWS-Departments
#
# Version: 2.0.0 (shared response cache rework)
#
# The departments import needs the exact same HelloIDShiftExport payload
# as the persons import. Instead of calling Ortec a second time per
# import cycle, this script first tries the response cache written by
# persons.ps1 ({CachePath}/ortec-last-response.xml). Only when the
# cache is missing or older than ResponseCacheHours does it call Ortec
# itself (and refresh the cache).
#
# The persons and departments imports run CONCURRENTLY (HelloID starts
# them at the same time, order unknown), so this script may read the
# cache from either the current or the previous cycle. Both are fine:
# the cache file is swapped atomically (temp + rename), so a read never
# sees a partial write, and a department list at most one cycle old is
# harmless. With imports running 3x per 24 hours (every ~8 hours), the
# default ResponseCacheHours of 10 covers one full cycle plus runtime
# jitter, so this script normally never calls Ortec itself.
#
# Department stability: the import window only contains departments that
# somebody is rostered in over the next few days, so a quiet department
# would flip in and out of the HelloID snapshot. The contract state file
# written by persons.ps1 records every department seen per contract
# group, and this script merges those in for RetentionDays. The state is
# read-only here.
#
# Without a CachePath the script always calls Ortec, writes nothing and
# exports only the departments of the window (HistoricalDays at least 1).
########################################################################

# Initialize default values
$config = $configuration | ConvertFrom-Json

# Enable TLS1.2
[System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12

#region functions
function Resolve-OrtecWSError {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [object]
        $ErrorObject
    )
    process {
        $httpErrorObj = [PSCustomObject]@{
            ScriptLineNumber = $ErrorObject.InvocationInfo.ScriptLineNumber
            Line             = $ErrorObject.InvocationInfo.Line
            ErrorDetails     = $ErrorObject.Exception.Message
            FriendlyMessage  = $ErrorObject.Exception.Message
        }
        if (-not [string]::IsNullOrEmpty($ErrorObject.ErrorDetails.Message)) {
            $httpErrorObj.ErrorDetails = $ErrorObject.ErrorDetails.Message
        }
        elseif ($ErrorObject.Exception.GetType().FullName -eq 'System.Net.WebException') {
            if ($null -ne $ErrorObject.Exception.Response) {
                $streamReaderResponse = [System.IO.StreamReader]::new($ErrorObject.Exception.Response.GetResponseStream()).ReadToEnd()
                if (-not [string]::IsNullOrEmpty($streamReaderResponse)) {
                    $httpErrorObj.ErrorDetails = $streamReaderResponse
                }
            }
        }
        try {
            $httpErrorObj.FriendlyMessage = $httpErrorObj.ErrorDetails
        }
        catch {
            $httpErrorObj.FriendlyMessage = "Error: [$($httpErrorObj.ErrorDetails)] [$($_.Exception.Message)]"
        }
        Write-Output $httpErrorObj
    }
}

function Invoke-OrtecWSRestMethod {
    [CmdletBinding()]
    param (
        [Parameter()]
        [string]
        $Method,

        [Parameter()]
        [string]
        $Uri,

        [Parameter()]
        [string]
        $ContentType,

        [Parameter()]
        [object]
        $Body,

        [Parameter()]
        [object]
        $Headers,

        [Parameter()]
        [int]
        $TimeoutSec = 300,

        [Parameter()]
        [int]
        $MaxRetries = 2
    )

    process {
        try {
            $splatParams = @{
                Uri         = $Uri
                Method      = $Method
                ContentType = $ContentType
                Headers     = $Headers
                Body        = $Body
            }

            # Retry transient transport failures (timeout, connection
            # reset, gateway error).
            $attempt = 0
            $responseXml = $null
            while ($null -eq $responseXml) {
                $attempt++
                try {
                    $responseXml = Invoke-WebRequest @splatParams -TimeoutSec $TimeoutSec -Verbose:$false -UseBasicParsing
                }
                catch {
                    if ($attempt -gt $MaxRetries) {
                        throw
                    }
                    $delaySeconds = [math]::Pow(2, $attempt)
                    Write-Warning "OrtecWS call failed (attempt $attempt of $($MaxRetries + 1)): $($_.Exception.Message). Retrying in $delaySeconds second(s)."
                    Start-Sleep -Seconds $delaySeconds
                }
            }

            $response = [xml]$responseXml.content
            $result = $response.Envelope.Body.SendMessageResponse.SendMessageResult

            # Anything other than a populated employee list is treated as
            # a failure, so an unusable response never empties the
            # department list in HelloID.
            if ([string]::IsNullOrWhiteSpace($result)) {
                $preview = [string]$responseXml.content
                if ($preview.Length -gt 500) { $preview = $preview.Substring(0, 500) + '...' }
                throw "The OrtecWS response did not contain a SendMessageResult. Response: [$preview]"
            }
            if ($result -eq '<?xml version="1.0"?><PSK>The PSK is not correct</PSK>') {
                throw 'The PSK is not correct.'
            }
            if ($result -notlike '*<employees><employee>*') {
                $preview = [string]$result
                if ($preview.Length -gt 500) { $preview = $preview.Substring(0, 500) + '...' }
                throw "The OrtecWS response did not contain any employees. Response: [$preview]"
            }

            Write-Output $result
        }
        catch {
            $PSCmdlet.ThrowTerminatingError($_)
        }
    }
}

function Get-StateDepartments {
    # Departments recently seen, read from the contract state written by
    # the persons import. Without this a department disappears from the
    # HelloID snapshot the moment nobody works there inside the import
    # window, and comes back the next time somebody does. The state is
    # only read here; the persons import owns it.
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [string]
        $Path,

        [Parameter(Mandatory)]
        [int]
        $MaxAgeDays,

        [Parameter(Mandatory)]
        [datetime]
        $Today
    )
    process {
        $departments = @{}

        if ($MaxAgeDays -gt 0 -and (Test-Path -Path $Path)) {
            try {
                $json = Get-Content -Path $Path -Raw -Encoding UTF8
                if (-not [string]::IsNullOrWhiteSpace($json)) {
                    $parsed = $json | ConvertFrom-Json
                    $cutoff = $Today.AddDays(-$MaxAgeDays).ToString('yyyy-MM-dd')

                    foreach ($property in $parsed.PSObject.Properties) {
                        $entry = $property.Value
                        if ([string]::IsNullOrWhiteSpace($entry.dptCode)) { continue }
                        if ([string]::IsNullOrWhiteSpace($entry.lastSeen) -or $entry.lastSeen -lt $cutoff) { continue }

                        $key = [string]$entry.dptCode
                        if (-not $departments.ContainsKey($key)) {
                            $departments[$key] = [PSCustomObject]@{
                                DptCode = $entry.dptCode
                                DptName = $entry.dptName
                            }
                        }
                    }
                }
            }
            catch {
                Write-Warning "Could not read the contract state from [$Path]: $($_.Exception.Message). Only the departments in this import window are exported."
            }
        }

        Write-Output $departments
    }
}

function Get-ConfigNumber {
    # Validates a numeric configuration field up front, so a typo fails
    # with a clear message instead of somewhere inside the SOAP request.
    [CmdletBinding()]
    param (
        [Parameter()]
        [AllowNull()]
        [string]
        $Value,

        [Parameter(Mandatory)]
        [string]
        $Name,

        [Parameter(Mandatory)]
        [double]
        $Default
    )
    process {
        if ([string]::IsNullOrWhiteSpace($Value)) {
            Write-Output $Default
            return
        }
        $parsed = 0.0
        if (-not [double]::TryParse($Value, [System.Globalization.NumberStyles]::Any, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$parsed)) {
            throw "Configuration field '$Name' must be a number, but is [$Value]."
        }
        Write-Output $parsed
    }
}

function Get-CachedOrtecResponse {
    # Returns the cached raw response XML written by persons.ps1, or
    # $null when the cache is missing, unreadable, or older than
    # MaxAgeHours. Any cache problem falls back to a live call.
    #
    # The payload lives in its own XML file; the metadata file next to it
    # carries the timestamp and is written last, so metadata is never
    # newer than the payload it describes.
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [string]
        $Path,

        [Parameter(Mandatory)]
        [string]
        $MetaPath,

        [Parameter(Mandatory)]
        [double]
        $MaxAgeHours
    )
    process {
        $result = $null
        if ($MaxAgeHours -gt 0 -and (Test-Path -Path $Path) -and (Test-Path -Path $MetaPath)) {
            try {
                $meta = Get-Content -Path $MetaPath -Raw -Encoding UTF8 | ConvertFrom-Json
                # PowerShell 7 ConvertFrom-Json auto-converts full ISO 8601
                # strings to [datetime]; Windows PowerShell 5.1 keeps them
                # as strings. Handle both.
                if ($meta.fetchedAt -is [datetime]) {
                    $fetchedAt = $meta.fetchedAt.ToUniversalTime()
                }
                else {
                    $fetchedAt = [datetime]::Parse([string]$meta.fetchedAt, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal)
                }
                $ageHours = ((Get-Date).ToUniversalTime() - $fetchedAt).TotalHours
                if ($ageHours -le $MaxAgeHours) {
                    $xml = Get-Content -Path $Path -Raw -Encoding UTF8
                    if (-not [string]::IsNullOrWhiteSpace($xml)) {
                        Write-Information "Using cached OrtecWS response from [$($meta.fetchedAt)] ($([math]::Round($ageHours, 1)) hours old)"
                        $result = $xml
                    }
                }
            }
            catch {
                Write-Warning "Could not read response cache from [$Path]: $($_.Exception.Message). Falling back to a live request."
            }
        }
        Write-Output $result
    }
}
#endregion

try {
    # Resolve cache configuration
    $actionMessage = "resolving cache configuration"

    # Without a CachePath every import calls Ortec itself and exports only
    # the departments of this window.
    $useCache = -not [string]::IsNullOrWhiteSpace($config.CachePath)

    if ($useCache) {
        if (-not (Test-Path -Path $config.CachePath)) {
            $null = New-Item -Path $config.CachePath -ItemType Directory -Force
        }
        $statePath = Join-Path -Path $config.CachePath -ChildPath 'ortec-contract-state.json'
        $responseCachePath = Join-Path -Path $config.CachePath -ChildPath 'ortec-last-response.xml'
        $responseMetaPath = Join-Path -Path $config.CachePath -ChildPath 'ortec-last-response.meta.json'
    }

    $responseCacheHours = [double](Get-ConfigNumber -Value $config.ResponseCacheHours -Name 'ResponseCacheHours' -Default 10)
    $historicalDays = [int](Get-ConfigNumber -Value $config.HistoricalDays -Name 'HistoricalDays' -Default 0)
    $futureDays = [int](Get-ConfigNumber -Value $config.FutureDays -Name 'FutureDays' -Default 7)
    $requestTimeoutSeconds = [int](Get-ConfigNumber -Value $config.RequestTimeoutSeconds -Name 'RequestTimeoutSeconds' -Default 300)
    $maxRetries = [int](Get-ConfigNumber -Value $config.MaxRetries -Name 'MaxRetries' -Default 2)
    $retentionDays = [int](Get-ConfigNumber -Value $config.RetentionDays -Name 'RetentionDays' -Default 90)

    if (-not $useCache -and $historicalDays -lt 1) {
        # Same window as the stateless persons import.
        Write-Warning "'HistoricalDays' must be at least 1 without a 'CachePath', but is [$historicalDays]. Using 1."
        $historicalDays = 1
    }

    # Try the response cache written by persons.ps1 first
    $actionMessage = "reading cached OrtecWS response"

    $rawResponse = if ($useCache) { Get-CachedOrtecResponse -Path $responseCachePath -MetaPath $responseMetaPath -MaxAgeHours $responseCacheHours } else { $null }

    if ($null -eq $rawResponse) {
        # Cache miss: call Ortec directly and refresh the cache
        $actionMessage = "building SOAP request for HelloIDShiftExport"

        $xmlRequest = @"
<?xml version="1.0" encoding="utf-8"?>
<soap:Envelope xmlns:soap="http://www.w3.org/2003/05/soap-envelope"
        xmlns:cais="http://www.ortec.com/CAIS"
        xmlns:wsa="http://schemas.xmlsoap.org/ws/2004/08/addressing">
    <soap:Header xmlns:wsa="http://www.w3.org/2005/08/addressing">
        <wsa:Action>http://www.ortec.com/CAIS/IApplicationIntegrationService/SendMessage</wsa:Action>
        <wsa:ReplyTo>
            <wsa:Address>http://www.w3.org/2005/08/addressing/anonymous</wsa:Address>
        </wsa:ReplyTo>
    </soap:Header>
    <soap:Body>
        <cais:SendMessage>
            <cais:message>
                <![CDATA[
<XML>
    <parameters>
        <beginDate>$((Get-Date).Date.AddDays(-$historicalDays).ToString("yyyy-MM-ddTHH:mm:ss"))</beginDate>
        <endDate>$((Get-Date).Date.AddDays($futureDays).ToString("yyyy-MM-ddTHH:mm:ss"))</endDate>
    </parameters>
    <psk>$($config.Apikey)</psk>
</XML>
                ]]>
            </cais:message>
            <cais:commandName>HelloIDShiftExport</cais:commandName>
        </cais:SendMessage>
    </soap:Body>
</soap:Envelope>
"@

        # Set authentication headers
        $actionMessage = "setting authentication headers"

        $headers = [System.Collections.Generic.Dictionary[string, string]]::new()
        $headers.Add("Authorization", "Basic $([System.Convert]::ToBase64String([System.Text.Encoding]::ASCII.GetBytes("$($config.ApiUsername):$($config.ApiPassword)")))")

        # Invoke the SOAP request
        $actionMessage = "retrieving employee shift data"

        $splatParams = @{
            Uri         = "$($config.BaseUrl)/CAIS/ApplicationIntegration/$($config.ServerName)/SOAP12"
            Method      = 'POST'
            Body        = $xmlRequest
            Headers     = $headers
            ContentType = 'application/soap+xml; charset=utf-8'
            TimeoutSec  = $requestTimeoutSeconds
            MaxRetries  = $maxRetries
        }

        $rawResponse = Invoke-OrtecWSRestMethod @splatParams

        # Refresh the cache; failures here must not fail the import
        $actionMessage = "caching raw OrtecWS response"

        if ($useCache) {
            try {
                # Payload first, metadata second - see Get-CachedOrtecResponse.
                $tempResponsePath = "$responseCachePath.tmp"
                ([string]$rawResponse) | Set-Content -Path $tempResponsePath -Encoding UTF8
                Move-Item -Path $tempResponsePath -Destination $responseCachePath -Force

                $meta = [ordered]@{
                    fetchedAt = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
                }
                $tempMetaPath = "$responseMetaPath.tmp"
                ($meta | ConvertTo-Json -Depth 3) | Set-Content -Path $tempMetaPath -Encoding UTF8
                Move-Item -Path $tempMetaPath -Destination $responseMetaPath -Force
            }
            catch {
                Write-Warning "Could not write response cache to [$responseCachePath]: $($_.Exception.Message)"
            }
        }
    }

    [xml]$response = $rawResponse

    # Extract departments from the response
    $actionMessage = "extracting departments from shift data"

    # A window without any shifts yields an empty <shifts/> element;
    # without the null filter that exports one empty department.
    $departments = @($response.XML.shifts.shift) | Where-Object { $null -ne $_ } | ForEach-Object {
        [PSCustomObject]@{
            DptCode = $_.dptCode
            DptName = $_.dptName
        }
    }

    Write-Information "Retrieved [$($departments.Count)] departments"

    # Merge with the departments recorded in the contract state, so a
    # quiet department does not flip in and out of the snapshot. Keyed on
    # DptCode, the ExternalId exported below and on the contracts; the
    # current window wins, since its names are the freshest.
    $actionMessage = "merging departments with the contract state"

    $departmentsByKey = if ($useCache) { Get-StateDepartments -Path $statePath -MaxAgeDays $retentionDays -Today (Get-Date).Date } else { @{} }
    $windowKeys = @{}

    foreach ($dept in $departments) {
        $key = [string]$dept.DptCode
        $windowKeys[$key] = $true
        $departmentsByKey[$key] = $dept
    }

    $stateOnlyCount = $departmentsByKey.Count - $windowKeys.Count
    if ($stateOnlyCount -gt 0) {
        Write-Information "Kept [$stateOnlyCount] department(s) that have no shifts in this window but were seen within [$retentionDays] days"
    }

    $uniqueDepartments = $departmentsByKey.Values | Sort-Object DptCode

    # Export unique departments to HelloID
    $actionMessage = "exporting unique departments to HelloID"
    $exportedDepartments = 0

    foreach ($dept in $uniqueDepartments) {
        $department = [PSCustomObject]@{
            ExternalId        = $dept.DptCode
            DisplayName       = $dept.DptName
            ManagerExternalId = ""  # Not available in OrtecWS response
            ParentExternalId  = ""  # Not available in OrtecWS response
        }

        Write-Output ($department | ConvertTo-Json -Depth 10)
        $exportedDepartments++
    }

    Write-Information "Exported [$exportedDepartments] unique departments"
}
catch {
    $ex = $PSItem

    if ( $($ex.Exception.GetType().FullName -eq 'Microsoft.PowerShell.Commands.HttpResponseException') -or
        $($ex.Exception.GetType().FullName -eq 'System.Net.WebException')) {
        $errorObj = Resolve-OrtecWSError -ErrorObject $ex

        $auditMessage = "Error $($actionMessage). Error: $($errorObj.FriendlyMessage)"
        $warningMessage = "Error at Line [$($ex.InvocationInfo.ScriptLineNumber)]: $($ex.InvocationInfo.Line). Error: $($errorObj.ErrorDetails)"
    }
    else {
        $auditMessage = "Error $($actionMessage). Error: $($ex.Exception.Message)"
        $warningMessage = "Error at Line [$($ex.InvocationInfo.ScriptLineNumber)]: $($ex.InvocationInfo.Line). Error: $($ex.Exception.Message)"
    }

    Write-Warning $warningMessage

    throw $auditMessage
}
