#####################################################
# HelloID-Conn-Prov-Source-OrtecWS-Departments
#
# Version: 2.0.0
#
# Exports the departments of the shifts in the import window. With the
# cache on it reuses the departments the persons import saved, instead of
# calling Ortec again. See the README for the cache.
#####################################################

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

function ConvertTo-XmlDocument {
    # Not a [xml] cast: its error message repeats the whole document,
    # personal data included.
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [string]
        $Content
    )
    process {
        $document = [System.Xml.XmlDocument]::new()
        $document.XmlResolver = $null
        try {
            $document.LoadXml($Content)
        }
        catch {
            throw "The OrtecWS response is not valid XML. Response length: [$($Content.Length)] characters."
        }
        Write-Output $document -NoEnumerate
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

            $response = ConvertTo-XmlDocument -Content $responseXml.content
            $result = $response.Envelope.Body.SendMessageResponse.SendMessageResult

            # Anything other than a populated employee list is treated as
            # a failure, so an unusable response never empties the
            # department list in HelloID.
            if ([string]::IsNullOrWhiteSpace($result)) {
                throw "The OrtecWS response did not contain a SendMessageResult. Response length: [$($responseXml.content.Length)] characters."
            }
            if ($result -eq '<?xml version="1.0"?><PSK>The PSK is not correct</PSK>') {
                throw 'The PSK is not correct.'
            }
            if ($result -notlike '*<employees><employee>*') {
                throw "The OrtecWS response did not contain any employees. Response length: [$($responseXml.content.Length)] characters."
            }

            Write-Output $result
        }
        catch {
            $PSCmdlet.ThrowTerminatingError($_)
        }
    }
}

function Save-CacheFile {
    # Writes a cache file atomically (temp file + rename), so a crashed
    # run never leaves a half-written file behind. The persons and
    # departments imports share the folder and run at the same time: a
    # replace can hit a sharing violation, so it is retried, and each
    # script has its own temp file.
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [string]
        $Path,

        [Parameter(Mandatory)]
        [string]
        $Content
    )
    process {
        $tempPath = "$Path.departments.tmp"
        $maxAttempts = 3
        for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
            try {
                $Content | Set-Content -Path $tempPath -Encoding UTF8 -ErrorAction Stop
                Move-Item -Path $tempPath -Destination $Path -Force -ErrorAction Stop
                return
            }
            catch {
                if ($attempt -eq $maxAttempts) {
                    throw
                }
                Start-Sleep -Milliseconds (250 * $attempt)
            }
        }
    }
}

function Get-DepartmentCache {
    # Reads ortec-departments.json, written by both imports: the code,
    # name and last-seen date of every department, and when Ortec was last
    # called. An unreadable file counts as empty.
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [string]
        $Path
    )
    process {
        $cache = [PSCustomObject]@{ FetchedAt = $null; Departments = @{} }
        if (Test-Path -Path $Path) {
            try {
                $parsed = Get-Content -Path $Path -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json
                foreach ($department in $parsed.departments) {
                    $cache.Departments[[string]$department.code] = @{ name = $department.name; lastSeen = [string]$department.lastSeen }
                }
                # PowerShell 7 converts ISO 8601 strings to [datetime],
                # Windows PowerShell 5.1 keeps them as strings.
                if ($parsed.fetchedAt -is [datetime]) {
                    $cache.FetchedAt = $parsed.fetchedAt.ToUniversalTime()
                }
                elseif (-not [string]::IsNullOrWhiteSpace($parsed.fetchedAt)) {
                    $cache.FetchedAt = [datetime]::Parse([string]$parsed.fetchedAt, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal)
                }
            }
            catch {
                Write-Warning "Could not read the department cache from [$Path]: $($_.Exception.Message). Only the departments in this import window are known."
                $cache = [PSCustomObject]@{ FetchedAt = $null; Departments = @{} }
            }
        }
        Write-Output $cache
    }
}

function Update-DepartmentList {
    # Adds the departments of this import window to the known ones and
    # drops those not seen for RetentionDays. When one code has several
    # names, the first in alphabetical order is used.
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [hashtable]
        $Departments,

        [Parameter()]
        [AllowNull()]
        [object[]]
        $Shifts,

        [Parameter(Mandatory)]
        [datetime]
        $Today,

        [Parameter(Mandatory)]
        [int]
        $RetentionDays
    )
    process {
        $todayString = $Today.ToString('yyyy-MM-dd')
        $window = $Shifts | Where-Object { -not [string]::IsNullOrWhiteSpace($_.DptCode) } | Sort-Object -Property DptCode, DptName -Unique
        foreach ($group in ($window | Group-Object -Property DptCode)) {
            $Departments[$group.Name] = @{ name = $group.Group[0].DptName; lastSeen = $todayString }
        }

        $cutoff = $Today.AddDays(-$RetentionDays).ToString('yyyy-MM-dd')
        foreach ($code in @($Departments.Keys)) {
            if ($Departments[$code].lastSeen -lt $cutoff) {
                $Departments.Remove($code)
            }
        }
    }
}

function ConvertTo-DepartmentCacheJson {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [hashtable]
        $Departments
    )
    process {
        $content = [ordered]@{
            fetchedAt   = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
            departments = @($Departments.Keys | Sort-Object | ForEach-Object {
                    [ordered]@{ code = $_; name = $Departments[$_].name; lastSeen = $Departments[$_].lastSeen }
                })
        }
        Write-Output ($content | ConvertTo-Json -Depth 5)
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

#endregion

try {
    # Resolve cache configuration
    $actionMessage = "resolving cache configuration"

    # Without the cache every import calls Ortec itself and exports only the
    # departments of this window.
    $useCache = $config.UseCache -eq $true
    if ($useCache -and [string]::IsNullOrWhiteSpace($config.CachePath)) {
        throw "Configuration field 'CachePath' is required when 'UseCache' is on."
    }

    if ($useCache) {
        if (-not (Test-Path -Path $config.CachePath)) {
            $null = New-Item -Path $config.CachePath -ItemType Directory -Force
        }
        $departmentCachePath = Join-Path -Path $config.CachePath -ChildPath 'ortec-departments.json'
    }

    $responseCacheHours = [double](Get-ConfigNumber -Value $config.ResponseCacheHours -Name 'ResponseCacheHours' -Default 10)
    $historicalDays = [int](Get-ConfigNumber -Value $config.HistoricalDays -Name 'HistoricalDays' -Default 2)
    $futureDays = [int](Get-ConfigNumber -Value $config.FutureDays -Name 'FutureDays' -Default 7)
    $requestTimeoutSeconds = [int](Get-ConfigNumber -Value $config.RequestTimeoutSeconds -Name 'RequestTimeoutSeconds' -Default 300)
    $maxRetries = [int](Get-ConfigNumber -Value $config.MaxRetries -Name 'MaxRetries' -Default 2)
    $retentionDays = [int](Get-ConfigNumber -Value $config.RetentionDays -Name 'RetentionDays' -Default 90)

    if (-not $useCache -and $historicalDays -lt 2) {
        # Same window as the persons import.
        Write-Warning "'HistoricalDays' must be at least 2 when 'UseCache' is off, but is [$historicalDays]. Using 2."
        $historicalDays = 2
    }

    # Reuse what the persons import saved, unless it is too old
    $actionMessage = "reading department cache"

    $today = (Get-Date).Date
    $cache = if ($useCache) { Get-DepartmentCache -Path $departmentCachePath } else { [PSCustomObject]@{ FetchedAt = $null; Departments = @{} } }
    $departmentsByCode = $cache.Departments
    $shifts = @()

    $cacheIsFresh = $responseCacheHours -gt 0 -and $null -ne $cache.FetchedAt -and ((Get-Date).ToUniversalTime() - $cache.FetchedAt).TotalHours -le $responseCacheHours

    if ($cacheIsFresh) {
        Write-Information "Using the departments saved at [$($cache.FetchedAt.ToString('yyyy-MM-ddTHH:mm:ssZ'))]"
    }
    else {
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

        $response = ConvertTo-XmlDocument -Content $rawResponse

        # A window without any shifts yields an empty <shifts/> element;
        # without the null filter that gives one empty department.
        $actionMessage = "extracting departments from shift data"

        $shifts = @($response.XML.shifts.shift) | Where-Object { $null -ne $_ } | ForEach-Object {
            [PSCustomObject]@{
                DptCode = $_.dptCode
                DptName = $_.dptName
            }
        }
        Write-Information "Retrieved [$(@($shifts).Count)] shifts"
    }

    $actionMessage = "merging departments with the cache"

    Update-DepartmentList -Departments $departmentsByCode -Shifts $shifts -Today $today -RetentionDays $retentionDays

    # Failures here must not fail the import
    if ($useCache -and -not $cacheIsFresh -and $dryRun -ne $true) {
        try {
            Save-CacheFile -Path $departmentCachePath -Content (ConvertTo-DepartmentCacheJson -Departments $departmentsByCode)
        }
        catch {
            Write-Warning "Could not write the department cache to [$departmentCachePath]: $($_.Exception.Message)"
        }
    }

    # Export unique departments to HelloID
    $actionMessage = "exporting unique departments to HelloID"
    $exportedDepartments = 0

    foreach ($code in ($departmentsByCode.Keys | Sort-Object)) {
        $department = [PSCustomObject]@{
            ExternalId        = $code
            DisplayName       = $departmentsByCode[$code].name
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

        $auditMessage = "Failed to import departments while $($actionMessage). Error: $($errorObj.FriendlyMessage)"
        $warningMessage = "Error at Line [$($ex.InvocationInfo.ScriptLineNumber)]: $($ex.InvocationInfo.Line). Error: $($errorObj.ErrorDetails)"
    }
    else {
        $auditMessage = "Failed to import departments while $($actionMessage). Error: $($ex.Exception.Message)"
        $warningMessage = "Error at Line [$($ex.InvocationInfo.ScriptLineNumber)]: $($ex.InvocationInfo.Line). Error: $($ex.Exception.Message)"
    }

    Write-Warning $warningMessage

    throw $auditMessage
}
