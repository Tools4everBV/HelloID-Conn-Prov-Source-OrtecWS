#################################################
# HelloID-Conn-Prov-Source-OrtecWS-Persons
#
# Version: 2.0.0
#
# Combines the shifts of an employee into one contract per department and
# function (ContractKeyFields). See the README for the contract rules, the
# cache and the fail-safe behaviour.
#################################################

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
            # reset, gateway error). A failed import is safe but noisy,
            # and Ortec occasionally drops a single call.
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
            # a failure. Returning nothing here would let the caller
            # publish an empty snapshot to HelloID.
            if ([string]::IsNullOrWhiteSpace($result)) {
                throw "The OrtecWS response did not contain a SendMessageResult. Response length: [$($responseXml.content.Length)] characters."
            }
            if ($result -eq '<?xml version="1.0"?><PSK>The PSK is not correct</PSK>') {
                throw 'The PSK is not correct.'
            }
            if ($result -notlike '*<employees><employee>*') {
                throw "The OrtecWS response did not contain any employees. Publishing this as an empty snapshot would remove every person from HelloID. Response length: [$($responseXml.content.Length)] characters."
            }

            Write-Output $result
        }
        catch {
            $PSCmdlet.ThrowTerminatingError($_)
        }
    }
}

function Get-ContractState {
    # Loads the state file. Returns a hashtable keyed by group key.
    # PS 5.1 compatible (no ConvertFrom-Json -AsHashtable).
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [string]
        $Path
    )
    process {
        $state = @{}
        if (Test-Path -Path $Path) {
            $json = Get-Content -Path $Path -Raw -Encoding UTF8 -ErrorAction Stop
            if (-not [string]::IsNullOrWhiteSpace($json)) {
                $parsed = $json | ConvertFrom-Json
                foreach ($property in $parsed.PSObject.Properties) {
                    $entry = @{}
                    foreach ($field in $property.Value.PSObject.Properties) {
                        $entry[$field.Name] = $field.Value
                    }
                    $state[$property.Name] = $entry
                }
            }
        }
        Write-Output $state
    }
}

function Save-ContractState {
    # Losing the state file would restart every period on the next import,
    # so the previous version is kept as a .bak. Only the fields the next
    # import needs are written: no names.
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [hashtable]
        $State,

        [Parameter(Mandatory)]
        [string]
        $Path
    )
    process {
        $ordered = [ordered]@{}
        foreach ($key in ($State.Keys | Sort-Object)) {
            $entry = [ordered]@{}
            foreach ($field in 'employmentSeen', 'lastSeen', 'lastWorked', 'periodStart') {
                $entry[$field] = $State[$key][$field]
            }
            $ordered[$key] = $entry
        }

        if (Test-Path -Path $Path) {
            Copy-Item -Path $Path -Destination "$Path.bak" -Force -ErrorAction SilentlyContinue
        }
        Save-CacheFile -Path $Path -Content ($ordered | ConvertTo-Json -Depth 5)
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
        $tempPath = "$Path.persons.tmp"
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

function Get-PreviousImport {
    # Derives what the previous successful import exported from the state
    # itself: the entries carrying the most recent lastSeen date are
    # exactly the contract groups that were emitted then, and their key
    # prefix is the employee number. Must be called before the current
    # import starts updating lastSeen.
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [hashtable]
        $State
    )
    process {
        $lastSeen = $State.Values |
            ForEach-Object { $_.lastSeen } |
            Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
            Sort-Object -Descending |
            Select-Object -First 1

        $persons = @{}
        if (-not [string]::IsNullOrWhiteSpace($lastSeen)) {
            foreach ($key in $State.Keys) {
                if ($State[$key].lastSeen -eq $lastSeen) {
                    $persons[($key -split '\|')[0]] = $true
                }
            }
        }

        Write-Output ([PSCustomObject]@{
                ImportDate  = $lastSeen
                PersonCount = $persons.Count
            })
    }
}

function Update-EmploymentUnion {
    # The employment field is a union kept in the state, not a snapshot
    # of the import window. An employee with two employment records who
    # only works one of them for a fortnight would otherwise see the
    # field shrink and grow again, mutating a contract that did not
    # change. Members carry their own last-seen date and age out after
    # MaxGapDays, like a contract's period, so an employment record
    # that really ended still disappears - once.
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [hashtable]
        $Entry,

        [Parameter()]
        [AllowEmptyCollection()]
        [string[]]
        $Employments = @(),

        [Parameter(Mandatory)]
        [string]
        $Today,

        [Parameter(Mandatory)]
        [string]
        $Cutoff
    )
    process {
        $seen = @{}

        if ($null -ne $Entry.employmentSeen) {
            # A hashtable in memory, a PSCustomObject when it just came
            # back from the state file.
            if ($Entry.employmentSeen -is [hashtable]) {
                foreach ($member in $Entry.employmentSeen.Keys) {
                    $seen[$member] = [string]$Entry.employmentSeen[$member]
                }
            }
            else {
                foreach ($field in $Entry.employmentSeen.PSObject.Properties) {
                    $seen[$field.Name] = [string]$field.Value
                }
            }
        }

        foreach ($employment in $Employments) {
            if (-not [string]::IsNullOrWhiteSpace($employment)) {
                $seen[$employment] = $Today
            }
        }

        foreach ($member in @($seen.Keys)) {
            if ($seen[$member] -lt $Cutoff) {
                $seen.Remove($member)
            }
        }

        $Entry.employmentSeen = $seen
        $Entry.employment = (($seen.Keys | Sort-Object) -join ',')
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

function Get-ContractKeyField {
    # Validates ContractKeyFields up front, so a typo fails before the
    # Ortec call. Returns the canonical field names in configured order.
    [CmdletBinding()]
    param (
        [Parameter()]
        [AllowNull()]
        [string]
        $Value,

        [Parameter(Mandatory)]
        [string[]]
        $Allowed
    )
    process {
        if ([string]::IsNullOrWhiteSpace($Value)) {
            $Value = 'dptCode,functionCode'
        }
        $fields = [System.Collections.Generic.List[string]]::new()
        foreach ($part in ($Value -split ',')) {
            $name = $part.Trim()
            if ([string]::IsNullOrWhiteSpace($name)) { continue }
            $canonical = $Allowed | Where-Object { $_ -eq $name } | Select-Object -First 1
            if ($null -eq $canonical) {
                throw "Configuration field 'ContractKeyFields' contains [$name]; allowed are: $($Allowed -join ', ')."
            }
            if (-not $fields.Contains($canonical)) {
                $fields.Add($canonical)
            }
        }
        if ($fields.Count -eq 0) {
            throw "Configuration field 'ContractKeyFields' must name at least one of: $($Allowed -join ', ')."
        }
        Write-Output $fields.ToArray() -NoEnumerate
    }
}

function Get-DayGap {
    # Number of days without a shift between two shift days (yyyy-MM-dd):
    # consecutive days have a gap of 0.
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [string]
        $From,

        [Parameter(Mandatory)]
        [string]
        $To
    )
    process {
        $culture = [System.Globalization.CultureInfo]::InvariantCulture
        $days = ([datetime]::ParseExact($To, 'yyyy-MM-dd', $culture) - [datetime]::ParseExact($From, 'yyyy-MM-dd', $culture)).Days
        Write-Output ($days - 1)
    }
}

function Resolve-ContractTimeline {
    # Decides, for one contract group, whether it is emitted today and
    # with which startAt. A period is a run of shift days whose gaps are at
    # most MaxGapDays. Only gaps whose next shift is visible in the window
    # can be bridged, so MaxGapDays is capped at FutureDays by the caller.
    #   shift today, or a gap <= MaxGapDays to the next shift
    #       -> emitted, startAt = start of the current period
    #   otherwise, but a next shift in the window
    #       -> emitted, startAt = that shift (inactive until then)
    #   otherwise -> not emitted
    [CmdletBinding()]
    param (
        [Parameter()]
        [AllowEmptyCollection()]
        [string[]]
        $Days = @(),

        [Parameter()]
        [AllowNull()]
        [string]
        $LastWorked,

        [Parameter()]
        [AllowNull()]
        [string]
        $PeriodStart,

        [Parameter(Mandatory)]
        [string]
        $Today,

        [Parameter(Mandatory)]
        [int]
        $MaxGapDays
    )
    process {
        # Window days up to the last worked day are already accounted for
        # by the state, which knows where that period started.
        $points = [System.Collections.Generic.List[string]]::new()
        if (-not [string]::IsNullOrWhiteSpace($LastWorked)) {
            $points.Add($LastWorked)
        }
        foreach ($day in @($Days | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Sort-Object -Unique)) {
            if ([string]::IsNullOrWhiteSpace($LastWorked) -or $day -gt $LastWorked) {
                $points.Add($day)
            }
        }

        $startOf = @{}
        $previous = $null
        foreach ($point in $points) {
            if ($null -eq $previous) {
                $startOf[$point] = if ($point -eq $LastWorked -and -not [string]::IsNullOrWhiteSpace($PeriodStart)) { $PeriodStart } else { $point }
            }
            elseif ((Get-DayGap -From $previous -To $point) -gt $MaxGapDays) {
                $startOf[$point] = $point
            }
            else {
                $startOf[$point] = $startOf[$previous]
            }
            $previous = $point
        }

        $last = @($points | Where-Object { $_ -le $Today }) | Select-Object -Last 1
        $next = @($points | Where-Object { $_ -ge $Today }) | Select-Object -First 1

        $emit = $false
        $startAt = $null
        if ($null -ne $last -and ($last -eq $Today -or ($null -ne $next -and (Get-DayGap -From $last -To $next) -le $MaxGapDays))) {
            $emit = $true
            $startAt = $startOf[$last]
        }
        elseif ($null -ne $next) {
            $emit = $true
            $startAt = $startOf[$next]
        }

        Write-Output ([PSCustomObject]@{
                Emit        = $emit
                StartAt     = $startAt
                LastWorked  = if ($null -ne $last) { $last } else { $LastWorked }
                PeriodStart = if ($null -ne $last) { $startOf[$last] } else { $PeriodStart }
            })
    }
}

function Get-ShiftDay {
    # The calendar days (yyyy-MM-dd) a shift touches. Shift times are
    # irrelevant for department/function membership, but a night shift
    # counts for both days. One that ends at 00:00 does not count for the
    # new day.
    [CmdletBinding()]
    param (
        [Parameter()]
        [string]
        $From,

        [Parameter()]
        [string]
        $Until
    )
    process {
        if ([string]::IsNullOrWhiteSpace($From)) { return }

        # Invariant culture: the agent's regional settings must not change
        # how an Ortec timestamp is read.
        $culture = [System.Globalization.CultureInfo]::InvariantCulture
        $style = [System.Globalization.DateTimeStyles]::RoundtripKind
        $day = [datetime]::Parse($From, $culture, $style).Date
        Write-Output $day.ToString('yyyy-MM-dd')

        if ([string]::IsNullOrWhiteSpace($Until)) { return }
        $lastDay = [datetime]::Parse($Until, $culture, $style).AddTicks(-1).Date
        while ($day -lt $lastDay) {
            $day = $day.AddDays(1)
            Write-Output $day.ToString('yyyy-MM-dd')
        }
    }
}
#endregion

try {
    # Resolve cache configuration
    $actionMessage = "resolving cache configuration"

    # Without the cache contracts are still aggregated, but the import
    # window is all there is.
    $useCache = $config.UseCache -eq $true
    if ($useCache -and [string]::IsNullOrWhiteSpace($config.CachePath)) {
        throw "Configuration field 'CachePath' is required when 'UseCache' is on."
    }

    if ($useCache) {
        if (-not (Test-Path -Path $config.CachePath)) {
            $null = New-Item -Path $config.CachePath -ItemType Directory -Force
        }
        $statePath = Join-Path -Path $config.CachePath -ChildPath 'ortec-contract-state.json'
        $departmentCachePath = Join-Path -Path $config.CachePath -ChildPath 'ortec-departments.json'
    }

    $retentionDays = [int](Get-ConfigNumber -Value $config.RetentionDays -Name 'RetentionDays' -Default 90)
    $historicalDays = [int](Get-ConfigNumber -Value $config.HistoricalDays -Name 'HistoricalDays' -Default 2)
    $futureDays = [int](Get-ConfigNumber -Value $config.FutureDays -Name 'FutureDays' -Default 7)
    $requestTimeoutSeconds = [int](Get-ConfigNumber -Value $config.RequestTimeoutSeconds -Name 'RequestTimeoutSeconds' -Default 300)
    $maxRetries = [int](Get-ConfigNumber -Value $config.MaxRetries -Name 'MaxRetries' -Default 2)
    $maxShrinkPercentage = [double](Get-ConfigNumber -Value $config.MaxShrinkPercentage -Name 'MaxShrinkPercentage' -Default 50)
    $maxGapDays = [int](Get-ConfigNumber -Value $config.MaxGapDays -Name 'MaxGapDays' -Default 7)

    if (-not $useCache -and $historicalDays -lt 2) {
        # Without state the window is all there is: Friday's shift has to
        # be in it on Sunday to bridge a normal weekend.
        Write-Warning "'HistoricalDays' must be at least 2 when 'UseCache' is off, but is [$historicalDays]. Using 2."
        $historicalDays = 2
    }
    elseif ($historicalDays -lt 1) {
        # Ortec selects shifts on their start, so a night shift that
        # started yesterday is missing from a window that starts today.
        Write-Warning "'HistoricalDays' is 0: a night shift is not returned by Ortec after midnight, so its contract can end during the shift. Use 1 or 2."
    }
    if ($maxGapDays -lt 0) {
        throw "Configuration field 'MaxGapDays' cannot be negative, but is [$maxGapDays]."
    }
    if ($maxGapDays -gt $futureDays) {
        # A gap can only be bridged when the next shift is already in the
        # window; beyond FutureDays it never is.
        Write-Warning "'MaxGapDays' ($maxGapDays) cannot exceed 'FutureDays' ($futureDays): only a gap whose next shift is in the import window can be bridged. Using $futureDays."
        $maxGapDays = $futureDays
    }

    # Contract key: which attributes make two shifts part of the same
    # contract. Each key field brings its id and name along; fields outside
    # the key are only filled when they are unambiguous within a contract.
    $keyFamilies = [ordered]@{
        dptCode      = @('dptId', 'dptCode', 'dptName')
        functionCode = @('functionId', 'functionCode', 'functionName')
        dptCcrCode   = @('dptCcrId', 'dptCcrCode', 'dptCcrName')
        prntDptCode  = @('prntDptId', 'prntDptCode')
    }
    $contractKeyFields = Get-ContractKeyField -Value $config.ContractKeyFields -Allowed @($keyFamilies.Keys)

    $today = (Get-Date).Date
    $todayString = $today.ToString('yyyy-MM-dd')

    # Build the SOAP request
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
        <beginDate>$($today.AddDays(-$historicalDays).ToString("yyyy-MM-ddTHH:mm:ss"))</beginDate>
        <endDate>$($today.AddDays($futureDays).ToString("yyyy-MM-ddTHH:mm:ss"))</endDate>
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

    # Extract employees from the response
    $actionMessage = "extracting employees from employee data"

    # @() plus the null filter keep an empty <employees/> element from
    # producing one all-null object further down the pipeline.
    $employees = @($response.XML.employees.employee) | Where-Object { $null -ne $_ } | ForEach-Object {
        [PSCustomObject]@{
            RseId        = $_.rse_id
            EmpNum       = $_.empNum
            EmpCon       = $_.empCon
            EmpSurname   = $_.empSurname
            EmpFirstname = $_.empFirstname
            EmpPrefix    = $_.empPrefix
            PosEmpName   = $_.empPositions.empPosition.posEmpName
            PosEmpCode   = $_.empPositions.empPosition.posEmpCode
            PosEmpId     = $_.empPositions.empPosition.posEmpId
        }
    }

    Write-Information "Retrieved [$($employees.Count)] persons"

    $groupedEmployees = $employees | Group-Object -Property EmpNum | Sort-Object -Property Name

    # Extract shifts from the response
    $actionMessage = "extracting shifts from shift data"

    # A window without any shifts (quiet period, planning not published)
    # yields an empty <shifts/> element; filter it out so the shift index
    # is not fed a null entry.
    $shifts = @($response.XML.shifts.shift) | Where-Object { $null -ne $_ } | ForEach-Object {
        [PSCustomObject]@{
            RseId       = $_.rse_id
            DptId       = $_.dptId
            DptCode     = $_.dptCode
            DptName     = $_.dptName
            PrntDptId   = $_.parentDptId
            PrntDptCode = $_.parentDptCode
            DptCcrId    = $_.dptCcrId
            DptCcrCode  = $_.dptCcrCode
            DptCcrName  = $_.dptCcrName
            ShtFrom     = $_.shtFrom
            ShtUntil    = $_.shtUntil
        }
    }

    Write-Information "Retrieved [$($shifts.Count)] shifts"

    # Index shifts by RseId to avoid an O(n*m) Where-Object per employee
    $actionMessage = "indexing shifts by employment record"

    $shiftsByRseId = @{}
    foreach ($shift in $shifts) {
        if (-not $shiftsByRseId.ContainsKey($shift.RseId)) {
            $shiftsByRseId[$shift.RseId] = [System.Collections.Generic.List[object]]::new()
        }
        $shiftsByRseId[$shift.RseId].Add($shift)
    }

    # Load contract state (the stability cache)
    $actionMessage = "loading contract state"

    $state = if ($useCache) { Get-ContractState -Path $statePath } else { @{} }

    # Baseline for the shrink guard, taken before this import touches
    # lastSeen.
    $previousImport = Get-PreviousImport -State $state

    # Enhance and export person object to HelloID
    $actionMessage = "aggregating contracts and building person objects"

    # Person objects are collected first: the shrink guard below has to
    # be able to abort before anything reaches the HelloID snapshot.
    $personObjects = [System.Collections.Generic.List[object]]::new()
    $exportedContracts = 0
    $skippedWithoutFunction = 0

    # Contract groups of this import window per employee number, and the
    # name fields to build the person object with.
    $groupsByPerson = @{}
    $personDetails = @{}
    $fieldSeparator = [string][char]0x1F

    foreach ($employee in $groupedEmployees) {
        $person = $employee.Group | Select-Object -First 1

        $personDetails[[string]$person.EmpNum] = @{
            firstName = $person.EmpFirstname
            lastName  = $person.EmpSurname
            prefix    = $person.EmpPrefix
        }

        # Aggregate shifts into groups per employee and ContractKeyFields
        # (default department and function). A group collects the shift
        # days, the employment records, and per attribute family the
        # values it was seen with.
        $contractGroups = @{}

        foreach ($item in $employee.Group) {
            $actionMessage = "aggregating shifts for employee $($item.EmpNum) with $($item.EmpCon) with RSE ID: $($item.RseId)"

            if (-not $shiftsByRseId.ContainsKey($item.RseId)) { continue }

            # PosEmp* fields are a string for one position, an array for
            # multiple; normalize to arrays so one code path handles both.
            $positionIds   = @($item.PosEmpId)
            $positionCodes = @($item.PosEmpCode)
            $positionNames = @($item.PosEmpName)

            # An employee without a function has a single empty position.
            if ($config.ExcludeShiftsWithoutFunction -eq $true -and $positionIds.Count -eq 1 -and [string]::IsNullOrEmpty($positionIds[0])) {
                $skippedWithoutFunction += $shiftsByRseId[$item.RseId].Count
                continue
            }

            foreach ($shift in $shiftsByRseId[$item.RseId]) {
                # Converted once per shift instead of once per position.
                $shiftDays = Get-ShiftDay -From $shift.ShtFrom -Until $shift.ShtUntil

                for ($i = 0; $i -lt $positionIds.Count; $i++) {
                    $values = @{
                        dptId        = $shift.DptId
                        dptCode      = $shift.DptCode
                        dptName      = $shift.DptName
                        prntDptId    = $shift.PrntDptId
                        prntDptCode  = $shift.PrntDptCode
                        dptCcrId     = $shift.DptCcrId
                        dptCcrCode   = $shift.DptCcrCode
                        dptCcrName   = $shift.DptCcrName
                        functionId   = $positionIds[$i]
                        functionCode = $positionCodes[$i]
                        functionName = $positionNames[$i]
                    }
                    $groupKey = (@([string]$item.EmpNum) + @($contractKeyFields | ForEach-Object { [string]$values[$_] })) -join '|'

                    if (-not $contractGroups.ContainsKey($groupKey)) {
                        $families = @{}
                        foreach ($family in $keyFamilies.Keys) { $families[$family] = @{} }
                        $contractGroups[$groupKey] = @{
                            families    = $families
                            employments = [System.Collections.Generic.List[string]]::new()
                            days        = [System.Collections.Generic.List[string]]::new()
                        }
                    }

                    $group = $contractGroups[$groupKey]
                    foreach ($family in $keyFamilies.Keys) {
                        $composite = ($keyFamilies[$family] | ForEach-Object { [string]$values[$_] }) -join $fieldSeparator
                        if (-not $group.families[$family].ContainsKey($composite)) {
                            $familyValues = @{}
                            foreach ($field in $keyFamilies[$family]) { $familyValues[$field] = $values[$field] }
                            $group.families[$family][$composite] = $familyValues
                        }
                    }
                    if ($item.EmpCon -and -not $group.employments.Contains([string]$item.EmpCon)) {
                        $group.employments.Add([string]$item.EmpCon)
                    }
                    foreach ($day in $shiftDays) {
                        if (-not $group.days.Contains($day)) { $group.days.Add($day) }
                    }
                }
            }
        }

        # Descriptor fields: a family outside the key is filled when the
        # group saw exactly one value for it. A key family is always
        # filled: one code can have several ids or names, and then the
        # first in a fixed order is used.
        foreach ($group in $contractGroups.Values) {
            $descriptor = [ordered]@{}
            foreach ($family in $keyFamilies.Keys) {
                $seen = @($group.families[$family].Values)
                if ($seen.Count -gt 1 -and $contractKeyFields -contains $family) {
                    $firstKey = @($group.families[$family].Keys | Sort-Object)[0]
                    $seen = @($group.families[$family][$firstKey])
                }
                foreach ($field in $keyFamilies[$family]) {
                    $descriptor[$field] = if ($seen.Count -eq 1) { $seen[0][$field] } else { $null }
                }
            }
            $group.descriptor = $descriptor
        }

        $groupsByPerson[[string]$person.EmpNum] = $contractGroups
    }

    # Fold this import window into the state and decide per group whether
    # it is emitted, and from which date (see Resolve-ContractTimeline).
    # The state carries the last worked day and the start of its period.
    # Without the cache it starts empty and is not saved.
    $actionMessage = "merging the import window into the contract state"

    $announcedContracts = 0

    # Without state the real start of a running contract is unknown: a
    # fixed date keeps the contract unchanged while the window slides.
    $unknownStart = '2000-01-01'

    foreach ($empNum in @($groupsByPerson.Keys)) {
        foreach ($groupKey in @($groupsByPerson[$empNum].Keys)) {
            $group = $groupsByPerson[$empNum][$groupKey]

            if (-not $state.ContainsKey($groupKey)) {
                $state[$groupKey] = @{}
            }
            $entry = $state[$groupKey]

            $timeline = Resolve-ContractTimeline -Days @($group.days) -LastWorked $entry.lastWorked -PeriodStart $entry.periodStart -Today $todayString -MaxGapDays $maxGapDays

            $entry.lastWorked  = $timeline.LastWorked
            $entry.periodStart = $timeline.PeriodStart
            $entry.lastSeen    = $todayString

            if ($timeline.Emit) {
                $group.startAt = if (-not $useCache -and $timeline.StartAt -le $todayString) { $unknownStart } else { $timeline.StartAt }
                if ($timeline.StartAt -gt $todayString) { $announcedContracts++ }
            }
            else {
                $groupsByPerson[$empNum].Remove($groupKey)
            }
        }
    }

    # Employment records age out on the same gap: a record that produced
    # no shift for longer than MaxGapDays leaves the contract.
    $employmentCutoff = $today.AddDays(-$maxGapDays).ToString('yyyy-MM-dd')

    # Fold the employment records of this window into the union kept per
    # group (see Update-EmploymentUnion). Runs over the whole state, not
    # just this window, so members of a quiet group age out as well.
    $actionMessage = "merging employment records into the contract state"

    foreach ($groupKey in @($state.Keys)) {
        $empNum = ($groupKey -split '\|')[0]

        $group = $null
        if ($groupsByPerson.ContainsKey($empNum)) {
            $group = $groupsByPerson[$empNum][$groupKey]
        }

        $employments = if ($null -eq $group) { @() } else { @($group.employments) }

        Update-EmploymentUnion -Entry $state[$groupKey] -Employments $employments -Today $todayString -Cutoff $employmentCutoff
    }

    $actionMessage = "building person objects"

    foreach ($empNum in ($groupsByPerson.Keys | Sort-Object)) {
        $contracts = [System.Collections.Generic.List[object]]::new()

        foreach ($groupKey in ($groupsByPerson[$empNum].Keys | Sort-Object)) {
            $group = $groupsByPerson[$empNum][$groupKey]
            $entry = $state[$groupKey]

            $contract = [ordered]@{ externalId = "ORTEC-$groupKey" }
            foreach ($field in $group.descriptor.Keys) {
                $contract[$field] = $group.descriptor[$field]
            }
            # From the state, not from the window: the union of the
            # employment records seen within MaxGapDays.
            $contract.employment = $entry.employment
            $contract.startAt = $group.startAt
            # endAt stays empty: HelloID treats a contract without an end
            # date as active from startAt on, which is exactly the desired
            # semantics. A concrete date here would slide with the window
            # and cause churn.
            $contract.endAt = $null

            $contracts.Add([PSCustomObject]$contract)
        }

        # Only output the person object if there are contracts
        if ($contracts.Count -gt 0) {
            $details = $personDetails[$empNum]

            # Minimal person object: HR is the master source, this source
            # only adds contracts on top of the aggregated HR person.
            $personObj = [PSCustomObject]@{
                ExternalId  = $empNum
                DisplayName = "$($details.firstName) $($details.lastName) ($empNum)".Trim()
                FirstName   = $details.firstName
                LastName    = $details.lastName
                Prefix      = $details.prefix
                Contracts   = $contracts
            }

            $personObjects.Add($personObj)
            $exportedContracts += $contracts.Count
        }
    }

    # Guard against publishing a partial roster. A valid but incomplete
    # OrtecWS response would otherwise silently close contracts and
    # remove persons across the whole HelloID snapshot.
    $actionMessage = "verifying the export against the previous import"

    if ($maxShrinkPercentage -gt 0 -and $previousImport.PersonCount -gt 0) {
        $minimumPersons = [math]::Floor($previousImport.PersonCount * (1 - ($maxShrinkPercentage / 100)))
        if ($personObjects.Count -lt $minimumPersons) {
            throw "The export contains [$($personObjects.Count)] persons while the previous import on [$($previousImport.ImportDate)] contained [$($previousImport.PersonCount)]. That is a drop of more than [$maxShrinkPercentage]%, so the import is aborted instead of shrinking the HelloID snapshot. Set 'MaxShrinkPercentage' higher (or to 0) for one import when the drop is expected."
        }
    }

    # A Preview ($dryRun) reads the state but changes nothing on disk: a
    # Preview with other settings would otherwise move the start dates of
    # the next real import.
    $writeFiles = $useCache -and $dryRun -ne $true

    # departments.ps1 needs the same Ortec export: leave it the departments
    # instead of having it call Ortec again. Only after the shrink guard,
    # so an aborted import leaves nothing behind. Failures here must not
    # fail the import.
    $actionMessage = "saving department cache"

    if ($writeFiles) {
        try {
            $departmentsByCode = (Get-DepartmentCache -Path $departmentCachePath).Departments
            Update-DepartmentList -Departments $departmentsByCode -Shifts $shifts -Today $today -RetentionDays $retentionDays
            Save-CacheFile -Path $departmentCachePath -Content (ConvertTo-DepartmentCacheJson -Departments $departmentsByCode)
        }
        catch {
            Write-Warning "Could not write the department cache to [$departmentCachePath]: $($_.Exception.Message)"
        }
    }

    $actionMessage = "exporting person objects to HelloID"

    foreach ($personObject in $personObjects) {
        Write-Output ($personObject | ConvertTo-Json -Depth 20)
    }

    # Prune state entries: a shift longer ago than MaxGapDays no longer
    # matters for a contract.
    $actionMessage = "pruning contract state"

    $pruneBefore = $today.AddDays(-[math]::Max(14, $maxGapDays)).ToString('yyyy-MM-dd')
    foreach ($key in @($state.Keys)) {
        if ($state[$key].lastSeen -lt $pruneBefore) {
            $state.Remove($key)
        }
    }

    $actionMessage = "saving contract state"

    if ($writeFiles) {
        Save-ContractState -State $state -Path $statePath
    }
    elseif ($useCache) {
        Write-Information "Preview: the cache files are not saved"
    }

    if ($skippedWithoutFunction -gt 0) {
        Write-Information "Skipped [$skippedWithoutFunction] shifts of employees without a function"
    }
    Write-Information "Skipped [$($groupsByPerson.Count - $personObjects.Count)] persons without contracts"
    Write-Information "Exported [$($personObjects.Count)] unique persons with [$exportedContracts] contracts ([$announcedContracts] starting at a later shift)"
}
catch {
    $ex = $PSItem

    if ( $($ex.Exception.GetType().FullName -eq 'Microsoft.PowerShell.Commands.HttpResponseException') -or
        $($ex.Exception.GetType().FullName -eq 'System.Net.WebException')) {
        $errorObj = Resolve-OrtecWSError -ErrorObject $ex

        $auditMessage = "Failed to import persons while $($actionMessage). Error: $($errorObj.FriendlyMessage)"
        $warningMessage = "Error at Line [$($ex.InvocationInfo.ScriptLineNumber)]: $($ex.InvocationInfo.Line). Error: $($errorObj.ErrorDetails)"
    }
    else {
        $auditMessage = "Failed to import persons while $($actionMessage). Error: $($ex.Exception.Message)"
        $warningMessage = "Error at Line [$($ex.InvocationInfo.ScriptLineNumber)]: $($ex.InvocationInfo.Line). Error: $($ex.Exception.Message)"
    }

    Write-Warning $warningMessage

    throw $auditMessage
}
