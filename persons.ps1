########################################################################
# HelloID-Conn-Prov-Source-OrtecWS-Persons
#
# Version: 2.0.0 (stable-contract rework)
#
# Rework goals:
# - Ortec is an ADDITIVE source on top of an HR master system. The person
#   object is kept minimal (correlation + name only); contact/function
#   fields are owned by HR and are not exported here.
# - Contracts are aggregated per employee and ContractKeyFields (default
#   department and function) instead of one contract per shift. Business
#   rules evaluate department and function, not individual shifts.
# - A local state file (disk cache) gives the output hysteresis: emitted
#   values only change when the schedule materially changes, never
#   because the rolling import window slid one day. This keeps the
#   HelloID snapshot stable and avoids 100% person mutations per import.
#
# State model per contract group:
#   lastWorked   = last shift day on or before an import
#   periodStart  = first shift day of the period lastWorked belongs to;
#                  a period is a run of shift days with gaps of at most
#                  MaxGapDays
#   lastShiftEnd = max shift end seen so far (informational)
#   lastSeen     = last import date the group had shifts in the window
#
# Emission rules (endAt is always empty: HelloID reads a contract without
# an end date as active from startAt on):
#   shift today, or a gap <= MaxGapDays to the next planned shift
#     -> emit, startAt = start of the current period
#   no shift today, gap too long, next shift in the window
#     -> emit, startAt = that next shift: inactive until then, and only a
#        startAt change for HelloID instead of a departure and a return
#   no shift in the window -> contract omitted (single real change)
#
# Extra config fields (add to connector configuration):
#   CachePath             - folder on the on-prem agent for the state file.
#                           Empty: no state and no response cache. Shifts
#                           are still aggregated per ContractKeyFields, but
#                           startAt/endAt are the first/last shift day in
#                           the window, so they slide with it, and the
#                           shrink guard is off. HistoricalDays is then at
#                           least 1.
#   RetentionDays         - days to keep state for groups without shifts
#                           (default 90; the departments import reads it)
#   MaxGapDays            - days without a shift that still count as one
#                           period (default 7, at most FutureDays: only a
#                           gap whose next shift is in the window can be
#                           bridged)
#   ContractKeyFields     - attributes that make shifts one contract:
#                           dptCode, functionCode, dptCcrCode, prntDptCode
#                           (default dptCode,functionCode). Other fields
#                           are filled only when unambiguous. Changing it
#                           replaces every contract once.
#   RequestTimeoutSeconds - timeout for the OrtecWS call (default 300)
#   MaxRetries            - retries on a transient OrtecWS failure
#                           (default 2)
#   MaxShrinkPercentage   - abort the import when the number of exported
#                           persons drops more than this percentage
#                           compared to the previous successful import
#                           (default 50, 0 disables the guard). The
#                           baseline is derived from the state file, so
#                           it needs no storage of its own.
#
# Fail-safe behaviour:
#   An unusable OrtecWS response (SOAP fault, empty employee list) must
#   never be published as an empty snapshot: HelloID would read that as
#   everybody having left. Such a response throws, and so does an export
#   that shrinks beyond MaxShrinkPercentage. In both cases the state file
#   and the response cache are left untouched, so the next successful
#   import continues where the last one stopped. A Preview ($dryRun)
#   reads the state but writes neither file.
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

            $response = [xml]$responseXml.content
            $result = $response.Envelope.Body.SendMessageResponse.SendMessageResult

            # Anything other than a populated employee list is treated as
            # a failure. Returning nothing here would let the caller
            # publish an empty snapshot to HelloID.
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
                throw "The OrtecWS response did not contain any employees. Publishing this as an empty snapshot would remove every person from HelloID. Response: [$preview]"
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
                # Every field is copied as-is: besides the dates, an entry
                # carries the contract's descriptor fields so it can be
                # emitted while the group has no shifts in the window. A
                # state file written by an older version simply has fewer
                # fields.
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
    # Writes the state file atomically (temp file + rename) so a crashed
    # run never leaves a half-written state behind. Losing the state file
    # would re-freeze every start date on the next import, so the replace
    # is retried and the previous version is kept as a .bak.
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
            foreach ($field in ($State[$key].Keys | Sort-Object)) {
                $entry[$field] = $State[$key][$field]
            }
            $ordered[$key] = $entry
        }
        $tempPath = "$Path.tmp"
        ($ordered | ConvertTo-Json -Depth 5) | Set-Content -Path $tempPath -Encoding UTF8

        if (Test-Path -Path $Path) {
            Copy-Item -Path $Path -Destination "$Path.bak" -Force -ErrorAction SilentlyContinue
        }

        # The departments import reads from the same folder, so a replace
        # can hit a sharing violation on Windows.
        $maxAttempts = 3
        for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
            try {
                Move-Item -Path $tempPath -Destination $Path -Force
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
        elseif (-not [string]::IsNullOrWhiteSpace($Entry.employment)) {
            # State written before this version only has the joined
            # string. Seeding it from the entry's own last-seen date
            # keeps the exported value identical across the upgrade.
            $seeded = if ([string]::IsNullOrWhiteSpace($Entry.lastSeen)) { $Today } else { [string]$Entry.lastSeen }
            foreach ($member in ($Entry.employment -split ',')) {
                if (-not [string]::IsNullOrWhiteSpace($member)) {
                    $seen[$member.Trim()] = $seeded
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

function ConvertTo-DateOnlyString {
    # Normalizes an Ortec timestamp to a date-only value. Shift times are
    # irrelevant for department/function membership and only add churn.
    [CmdletBinding()]
    param (
        [Parameter()]
        [string]
        $Value
    )
    process {
        if ([string]::IsNullOrWhiteSpace($Value)) {
            Write-Output $null
        }
        else {
            # Invariant culture: the agent's regional settings must not
            # change how an Ortec timestamp is read.
            $parsed = [datetime]::Parse($Value, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind)
            Write-Output ($parsed.ToString('yyyy-MM-dd'))
        }
    }
}
#endregion

try {
    # Resolve cache configuration
    $actionMessage = "resolving cache configuration"

    # Without a CachePath the import runs stateless: contracts are still
    # aggregated, but their dates follow the import window.
    $useCache = -not [string]::IsNullOrWhiteSpace($config.CachePath)

    if ($useCache) {
        if (-not (Test-Path -Path $config.CachePath)) {
            $null = New-Item -Path $config.CachePath -ItemType Directory -Force
        }
        $statePath = Join-Path -Path $config.CachePath -ChildPath 'ortec-contract-state.json'
        # The raw response is cached as XML next to a small metadata file:
        # keeping the payload out of a JSON envelope avoids escaping the
        # whole document on every import.
        $responseCachePath = Join-Path -Path $config.CachePath -ChildPath 'ortec-last-response.xml'
        $responseMetaPath = Join-Path -Path $config.CachePath -ChildPath 'ortec-last-response.meta.json'
    }
    else {
        Write-Information "No 'CachePath' configured: contracts are aggregated without state, startAt and endAt follow the first and last shift in the import window"
    }

    $retentionDays = [int](Get-ConfigNumber -Value $config.RetentionDays -Name 'RetentionDays' -Default 90)
    $historicalDays = [int](Get-ConfigNumber -Value $config.HistoricalDays -Name 'HistoricalDays' -Default 0)
    $futureDays = [int](Get-ConfigNumber -Value $config.FutureDays -Name 'FutureDays' -Default 7)
    $requestTimeoutSeconds = [int](Get-ConfigNumber -Value $config.RequestTimeoutSeconds -Name 'RequestTimeoutSeconds' -Default 300)
    $maxRetries = [int](Get-ConfigNumber -Value $config.MaxRetries -Name 'MaxRetries' -Default 2)
    $maxShrinkPercentage = [double](Get-ConfigNumber -Value $config.MaxShrinkPercentage -Name 'MaxShrinkPercentage' -Default 50)
    $maxGapDays = [int](Get-ConfigNumber -Value $config.MaxGapDays -Name 'MaxGapDays' -Default 7)

    if (-not $useCache -and $historicalDays -lt 1) {
        # Without state the window is all there is: yesterday's shifts keep
        # a contract that ran through the night or paused for a day.
        Write-Warning "'HistoricalDays' must be at least 1 without a 'CachePath', but is [$historicalDays]. Using 1."
        $historicalDays = 1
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
    if (-not [string]::IsNullOrWhiteSpace([string]$config.GracePeriodDays) -and [string]$config.GracePeriodDays -ne '0') {
        Write-Warning "'GracePeriodDays' is no longer used and is ignored; 'MaxGapDays' ($maxGapDays) decides how long a gap between two shifts may be."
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
    [xml]$response = $rawResponse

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
    $actionMessage = "loading contract state from [$statePath]"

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

            foreach ($shift in $shiftsByRseId[$item.RseId]) {
                # Converted once per shift instead of once per position.
                $shiftDay   = ConvertTo-DateOnlyString -Value $shift.ShtFrom
                $shiftUntil = ConvertTo-DateOnlyString -Value $shift.ShtUntil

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
                            maxShiftEnd = $shiftUntil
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
                    if ($shiftDay -and -not $group.days.Contains($shiftDay)) {
                        $group.days.Add($shiftDay)
                    }
                    if ($shiftUntil -and ($null -eq $group.maxShiftEnd -or $shiftUntil -gt $group.maxShiftEnd)) {
                        $group.maxShiftEnd = $shiftUntil
                    }
                }
            }
        }

        # Descriptor fields: a family is filled when the group saw exactly
        # one value for it, which is always true for the key families.
        foreach ($group in $contractGroups.Values) {
            $descriptor = [ordered]@{}
            foreach ($family in $keyFamilies.Keys) {
                $seen = @($group.families[$family].Values)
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
    # The state carries the last worked day and the start of its period;
    # the descriptor fields are kept for the departments import.
    $actionMessage = "merging the import window into the contract state"

    $announcedContracts = 0

    foreach ($empNum in @($groupsByPerson.Keys)) {
        foreach ($groupKey in @($groupsByPerson[$empNum].Keys)) {
            $group = $groupsByPerson[$empNum][$groupKey]

            if (-not $useCache) {
                # Stateless: the window alone decides. Shift days are
                # yyyy-MM-dd strings, so a string sort is a date sort.
                $group.startAt = @($group.days | Sort-Object)[0]
                $group.endAt = $group.maxShiftEnd
                $group.employment = (@($group.employments) | Sort-Object) -join ','
                continue
            }

            if (-not $state.ContainsKey($groupKey)) {
                $state[$groupKey] = @{}
            }
            $entry = $state[$groupKey]

            # State written before periods existed has a frozen startAt
            # and the last import that saw the group. Read as the period
            # it belongs to, so the upgrade does not move start dates.
            if (-not $entry.ContainsKey('periodStart') -and -not [string]::IsNullOrWhiteSpace($entry.startAt)) {
                $seeded = @($entry.lastSeen, $entry.lastShiftEnd) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Sort-Object | Select-Object -First 1
                if ($null -ne $seeded -and $seeded -lt $todayString) {
                    $entry.lastWorked = [string]$seeded
                    $entry.periodStart = [string]$entry.startAt
                }
            }
            $entry.Remove('startAt')

            $timeline = Resolve-ContractTimeline -Days @($group.days) -LastWorked $entry.lastWorked -PeriodStart $entry.periodStart -Today $todayString -MaxGapDays $maxGapDays

            $entry.lastWorked  = $timeline.LastWorked
            $entry.periodStart = $timeline.PeriodStart
            $entry.lastSeen    = $todayString
            if ([string]::IsNullOrWhiteSpace($entry.lastShiftEnd) -or $group.maxShiftEnd -gt $entry.lastShiftEnd) {
                $entry.lastShiftEnd = $group.maxShiftEnd
            }
            foreach ($field in $group.descriptor.Keys) {
                $entry[$field] = $group.descriptor[$field]
            }
            $entry.firstName = $personDetails[$empNum].firstName
            $entry.lastName  = $personDetails[$empNum].lastName
            $entry.prefix    = $personDetails[$empNum].prefix

            if ($timeline.Emit) {
                $group.startAt = $timeline.StartAt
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
            # employment records seen within MaxGapDays. Stateless: the
            # records of this window.
            $contract.employment = if ($useCache) { $entry.employment } else { $group.employment }
            $contract.startAt = $group.startAt
            # endAt stays empty while the group is emitted with state:
            # HelloID treats a contract without an end date as active from
            # startAt on, which is exactly the desired semantics. A concrete
            # date here would slide with the window and cause churn.
            # Stateless it is the last shift day in the window.
            $contract.endAt = $group.endAt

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

    # Cache the raw response so departments.ps1 (which needs the same
    # HelloIDShiftExport payload) can reuse it instead of calling Ortec
    # again. Only after the shrink guard, so an aborted import leaves no
    # response behind for the departments import. Written atomically;
    # failures here must not fail the import.
    $actionMessage = "caching raw OrtecWS response"

    if ($writeFiles) {
        try {
            # Payload first, metadata second: the metadata file is what
            # marks the cache as usable, so it must never point at a
            # payload that has not been written yet.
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

    $actionMessage = "exporting person objects to HelloID"

    foreach ($personObject in $personObjects) {
        Write-Output ($personObject | ConvertTo-Json -Depth 20)
    }

    # Prune state entries that have not been seen within the retention
    # window. The departments import reads the entries kept until then.
    $actionMessage = "pruning contract state"

    $pruneBefore = $today.AddDays(-$retentionDays).ToString('yyyy-MM-dd')
    foreach ($key in @($state.Keys)) {
        if ($state[$key].lastSeen -lt $pruneBefore) {
            $state.Remove($key)
        }
    }

    $actionMessage = "saving contract state to [$statePath]"

    if ($writeFiles) {
        Save-ContractState -State $state -Path $statePath
    }
    elseif ($useCache) {
        Write-Information "Preview: the contract state and the response cache are not saved"
    }

    Write-Information "Exported [$($personObjects.Count)] unique persons with [$exportedContracts] contracts ([$announcedContracts] starting at a later shift)"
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
