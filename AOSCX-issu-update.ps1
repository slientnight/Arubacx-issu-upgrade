param(
    [switch]$Worker,
    [switch]$NoRelaunch,

    [string]$SwitchListPath = "",
    [string]$SwitchIP = "",
    [string]$SwitchName = "",

    [string]$Username = "",
    [string]$Password = "",

    [string]$RestApiVersion = "v10.16",

    [ValidateRange(1, 32)]
    [int]$ThrottleLimit = 4,

    [ValidateRange(5, 300)]
    [int]$PollSeconds = 20,

    [ValidateRange(1, 1440)]
    [int]$MaxMinutes = 120,

    [ValidateRange(30, 1440)]
    [int]$RollbackTimerMinutes = 30,

    [switch]$AutoConfirm
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$script:IssuStageNames = @(
    'Initiate ISSU',
    'Validate System Readiness',
    'Upgrade Standby and Member Modules',
    'Upgrade Line Module Services',
    'Prepare for Switchover',
    'Finalize Upgrade',
    'ISSU Complete'
)

function Restart-UnderPwshIfAvailable {
    if ($NoRelaunch) { return }

    if ($PSVersionTable.PSEdition -eq 'Core' -and $PSVersionTable.PSVersion.Major -ge 7) {
        return
    }

    $pwsh = Get-Command pwsh -ErrorAction SilentlyContinue
    if (-not $pwsh) {
        Write-Host "pwsh was not found in PATH; continuing in Windows PowerShell 5.1." -ForegroundColor Yellow
        return
    }

    if (-not $PSCommandPath) {
        throw "Save this script to a .ps1 file so it can relaunch in PowerShell 7."
    }

    Write-Host "Relaunching in PowerShell 7..." -ForegroundColor Yellow

    $argsList = @(
        '-NoProfile'
        '-ExecutionPolicy', 'Bypass'
        '-File', $PSCommandPath
    )

    if ($Worker) { $argsList += '-Worker' }
    if ($NoRelaunch) { $argsList += '-NoRelaunch' }
    if ($SwitchListPath) { $argsList += @('-SwitchListPath', $SwitchListPath) }
    if ($SwitchIP) { $argsList += @('-SwitchIP', $SwitchIP) }
    if ($SwitchName) { $argsList += @('-SwitchName', $SwitchName) }
    if ($Username) { $argsList += @('-Username', $Username) }
    if ($Password) { $argsList += @('-Password', $Password) }
    if ($RestApiVersion) { $argsList += @('-RestApiVersion', $RestApiVersion) }
    if ($ThrottleLimit) { $argsList += @('-ThrottleLimit', $ThrottleLimit) }
    if ($PollSeconds) { $argsList += @('-PollSeconds', $PollSeconds) }
    if ($MaxMinutes) { $argsList += @('-MaxMinutes', $MaxMinutes) }
    if ($RollbackTimerMinutes) { $argsList += @('-RollbackTimerMinutes', $RollbackTimerMinutes) }
    if ($AutoConfirm) { $argsList += '-AutoConfirm' }

    & $pwsh.Source @argsList
    $code = $LASTEXITCODE
    if ($code -ne 0) {
        throw "pwsh exited with code $code"
    }

    exit
}

Restart-UnderPwshIfAvailable

if ([string]::IsNullOrWhiteSpace($SwitchName)) {
    $SwitchName = $SwitchIP
}

function Get-ResponseBody {
    param([System.Exception]$Exception)

    try {
        $respProp = $Exception.PSObject.Properties['Response']
        if ($null -ne $respProp -and $null -ne $respProp.Value) {
            $resp = $respProp.Value
            $stream = $resp.GetResponseStream()
            if ($null -ne $stream) {
                $reader = [System.IO.StreamReader]::new($stream)
                try {
                    return $reader.ReadToEnd()
                }
                finally {
                    $reader.Dispose()
                }
            }
        }
    }
    catch {
    }

    return $null
}

function Get-FirstPropertyValue {
    param(
        [Parameter(Mandatory = $true)]$Object,
        [Parameter(Mandatory = $true)][string[]]$Names
    )

    if ($null -eq $Object) { return $null }

    foreach ($name in $Names) {
        $prop = $Object.PSObject.Properties[$name]
        if ($null -ne $prop) {
            $val = $prop.Value
            if ($null -ne $val -and "$val".Length -gt 0) {
                return $val
            }
        }
    }

    return $null
}

function Format-ErrorSummary {
    param([Parameter(Mandatory = $true)]$ErrorObject)

    if ($null -eq $ErrorObject) { return $null }
    if ($ErrorObject -is [string]) { return $ErrorObject }

    $parts = New-Object System.Collections.Generic.List[string]
    foreach ($name in @('condition', 'reason', 'message', 'detail', 'code')) {
        $prop = $ErrorObject.PSObject.Properties[$name]
        if ($null -ne $prop -and $null -ne $prop.Value -and "$($prop.Value)".Length -gt 0) {
            $parts.Add("$name=$($prop.Value)")
        }
    }

    if ($parts.Count -gt 0) {
        return ($parts -join '; ')
    }

    try {
        return ($ErrorObject | ConvertTo-Json -Depth 6 -Compress)
    }
    catch {
        return "$ErrorObject"
    }
}

function Invoke-ArubaRequest {
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('Get', 'Post', 'Put', 'Delete', 'Patch')]
        [string]$Method,

        [Parameter(Mandatory = $true)]
        [string]$Uri,

        [Parameter(Mandatory = $true)]
        [Microsoft.PowerShell.Commands.WebRequestSession]$Session,

        [string]$Body,

        [string]$ContentType
    )

    $params = @{
        Method      = $Method
        Uri         = $Uri
        WebSession  = $Session
        ErrorAction = 'Stop'
    }

    if ($PSBoundParameters.ContainsKey('Body')) {
        $params.Body = $Body
    }

    if ($ContentType) {
        $params.ContentType = $ContentType
    }

    $webCmd = Get-Command Invoke-WebRequest
    if ($webCmd.Parameters.ContainsKey('SkipHttpErrorCheck')) {
        $params.SkipHttpErrorCheck = $true
    }
    if ($webCmd.Parameters.ContainsKey('SkipCertificateCheck')) {
        $params.SkipCertificateCheck = $true
    }

    try {
        $resp = Invoke-WebRequest @params
        return [pscustomobject]@{
            StatusCode = [int]$resp.StatusCode
            Body       = $resp.Content
        }
    }
    catch {
        $ex = $_.Exception
        $detail = Get-ResponseBody -Exception $ex

        $respProp = $ex.PSObject.Properties['Response']
        if ($null -ne $respProp -and $null -ne $respProp.Value) {
            try {
                $code = [int]$respProp.Value.StatusCode
            }
            catch {
                $code = 0
            }

            return [pscustomobject]@{
                StatusCode = $code
                Body       = $detail
            }
        }

        throw
    }
}

function New-ArubaSession {
    [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
    [System.Net.ServicePointManager]::ServerCertificateValidationCallback = {
        param($sender, $certificate, $chain, $sslPolicyErrors)
        $true
    }

    return New-Object Microsoft.PowerShell.Commands.WebRequestSession
}

function Test-ArubaSuccessStatus {
    param([int]$StatusCode)

    return ($StatusCode -ge 200 -and $StatusCode -lt 300)
}

function Assert-ArubaSuccess {
    param(
        [Parameter(Mandatory = $true)][string]$Action,
        [Parameter(Mandatory = $true)]$Response
    )

    if (Test-ArubaSuccessStatus -StatusCode $Response.StatusCode) {
        return
    }

    if ($Response.Body) {
        throw "$Action failed: HTTP $($Response.StatusCode)`n$($Response.Body)"
    }

    throw "$Action failed: HTTP $($Response.StatusCode)"
}

function Invoke-ArubaLogin {
    param(
        [Parameter(Mandatory = $true)][string]$BaseUrl,
        [Parameter(Mandatory = $true)][Microsoft.PowerShell.Commands.WebRequestSession]$Session,
        [Parameter(Mandatory = $true)][string]$Username,
        [Parameter(Mandatory = $true)][string]$Password
    )

    $loginUri = "$BaseUrl/login"
    $body = "username=$([uri]::EscapeDataString($Username))&password=$([uri]::EscapeDataString($Password))"

    $resp = Invoke-ArubaRequest -Method Post -Uri $loginUri -Session $Session -Body $body -ContentType "application/x-www-form-urlencoded"
    Assert-ArubaSuccess -Action 'Login' -Response $resp
}

function Invoke-ArubaLogout {
    param(
        [Parameter(Mandatory = $true)][string]$BaseUrl,
        [Parameter(Mandatory = $true)][Microsoft.PowerShell.Commands.WebRequestSession]$Session
    )

    try {
        $null = Invoke-ArubaRequest -Method Post -Uri "$BaseUrl/logout" -Session $Session
    }
    catch {
    }
}

function Reconnect-ArubaSession {
    param(
        [Parameter(Mandatory = $true)][string]$BaseUrl,
        [Parameter(Mandatory = $true)][string]$Username,
        [Parameter(Mandatory = $true)][string]$Password
    )

    $newSession = New-ArubaSession
    Invoke-ArubaLogin -BaseUrl $BaseUrl -Session $newSession -Username $Username -Password $Password
    return $newSession
}

function Reset-ArubaRecoveryState {
    param(
        [Parameter(Mandatory = $true)][string]$BaseUrl,
        [Parameter(Mandatory = $true)][string]$Username,
        [Parameter(Mandatory = $true)][string]$Password
    )

    return [pscustomobject]@{
        Session             = (Reconnect-ArubaSession -BaseUrl $BaseUrl -Username $Username -Password $Password)
        ConsecutiveFailures = 0
        BackoffSeconds      = 5
    }
}

function Step-ArubaBackoff {
    param(
        [Parameter(Mandatory = $true)][int]$BackoffSeconds,
        [Parameter(Mandatory = $true)][int]$MaxBackoffSeconds
    )

    Start-Sleep -Seconds $BackoffSeconds
    return [Math]::Min($BackoffSeconds * 2, $MaxBackoffSeconds)
}

function Invoke-ArubaCliCommand {
    param(
        [Parameter(Mandatory = $true)][string]$BaseUrl,
        [Parameter(Mandatory = $true)][Microsoft.PowerShell.Commands.WebRequestSession]$Session,
        [Parameter(Mandatory = $true)][string]$Command
    )

    $json = @{ cmd = $Command } | ConvertTo-Json -Compress
    $resp = Invoke-ArubaRequest -Method Post -Uri "$BaseUrl/cli" -Session $Session -Body $json -ContentType "application/json"

    Assert-ArubaSuccess -Action 'CLI command' -Response $resp

    return [string]$resp.Body
}

function Get-SwitchTopology {
    param(
        [Parameter(Mandatory = $true)][string]$BaseUrl,
        [Parameter(Mandatory = $true)][Microsoft.PowerShell.Commands.WebRequestSession]$Session
    )

    try {
        $vsf = Invoke-ArubaCliCommand -BaseUrl $BaseUrl -Session $Session -Command 'show vsf detail'
        if ($vsf -match '(?i)\bTopology\s*:\s*(Ring|Chain|Mesh)\b' -or
            $vsf -match '(?i)\bConductor\b' -or
            $vsf -match '(?i)\bStandby\b' -or
            $vsf -match '(?i)\bMember\b') {
            return 'VSF'
        }
        if ($vsf -match '(?i)\bstandalone\b') {
            return 'Standalone'
        }
    }
    catch {
    }

    try {
        $vsx = Invoke-ArubaCliCommand -BaseUrl $BaseUrl -Session $Session -Command 'show vsx status'
        if ($vsx -match '(?i)\bVSX\b' -or
            $vsx -match '(?i)\binter-switch link\b' -or
            $vsx -match '(?i)\bkeepalive\b' -or
            $vsx -match '(?i)\bpeer\b') {
            return 'VSX'
        }
    }
    catch {
    }

    return 'Standalone'
}

function Get-IssuStatusRaw {
    param(
        [Parameter(Mandatory = $true)][string]$BaseUrl,
        [Parameter(Mandatory = $true)][Microsoft.PowerShell.Commands.WebRequestSession]$Session
    )

    return Invoke-ArubaRequest -Method Get -Uri "$BaseUrl/system/issu" -Session $Session
}

function Try-Parse-IssuStatus {
    param([string]$Body)

    if ([string]::IsNullOrWhiteSpace($Body)) {
        return $null
    }

    try {
        return $Body | ConvertFrom-Json
    }
    catch {
        return $null
    }
}

function Get-IssuProgressItems {
    param([Parameter(Mandatory = $true)]$Status)

    $items = @()
    if ($null -eq $Status -or $null -eq $Status.software_update_progress) {
        return $items
    }

    $progress = $Status.software_update_progress

    if ($progress -is [System.Collections.IDictionary]) {
        $rawItems = @($progress.Values)
    }
    elseif (($progress -is [System.Array]) -or ($progress -is [System.Collections.IEnumerable] -and -not ($progress -is [string]))) {
        $rawItems = @($progress)
    }
    else {
        $rawItems = @()
        foreach ($p in $progress.PSObject.Properties) {
            $rawItems += $p.Value
        }
    }

    foreach ($item in $rawItems) {
        if ($null -eq $item) { continue }

        $name = Get-FirstPropertyValue -Object $item -Names @('operation_name', 'name', 'stage', 'step')
        $statusText = Get-FirstPropertyValue -Object $item -Names @('operation_status', 'status', 'state')

        $items += [pscustomobject]@{
            OperationName   = [string]$name
            OperationStatus = [string]$statusText
            Raw             = $item
        }
    }

    return @($items)
}

function Get-ProgressItemStatusByName {
    param(
        [Parameter(Mandatory = $true)]$Items,
        [Parameter(Mandatory = $true)][string]$StageName
    )

    $exact = $Items |
        Where-Object { $_.OperationName -and $_.OperationName.Equals($StageName, [System.StringComparison]::OrdinalIgnoreCase) } |
        Select-Object -First 1

    if ($exact) {
        return [string]$exact.OperationStatus
    }

    $partial = $Items |
        Where-Object { $_.OperationName -and $_.OperationName -like "*$StageName*" } |
        Select-Object -First 1

    if ($partial) {
        return [string]$partial.OperationStatus
    }

    return $null
}

function Get-SwitchoverStageSeen {
    param([Parameter(Mandatory = $true)]$Status)

    $items = @(Get-IssuProgressItems -Status $Status)
    foreach ($item in $items) {
        if (-not $item.OperationName) { continue }

        if ($item.OperationName -match '(?i)switchover') {
            $statusText = [string]$item.OperationStatus
            if ($statusText -notmatch '^(|Pending|Not Started|Undetermined)$') {
                return $true
            }
        }
    }

    $state = [string]$Status.software_update_state
    if ($state -match '(?i)switchover|finaliz|steady_state|complete|completed|success') {
        return $true
    }

    return $false
}

function Test-IssuComplete {
    param([Parameter(Mandatory = $true)]$Status)

    $state = [string]$Status.software_update_state
    if ($state -match '(?i)steady_state|completed|complete|success') {
        return $true
    }

    $err = $Status.error
    if ($null -ne $err) {
        $summary = Format-ErrorSummary -ErrorObject $err
        if ($summary -match '(?i)completed|complete|success' -or $summary -match '(?i)condition=completed') {
            return $true
        }
    }

    return $false
}

function Get-IssuProgressSummary {
    param([Parameter(Mandatory = $true)]$Status)

    $stages = $script:IssuStageNames
    $items = @(Get-IssuProgressItems -Status $Status)
    $currentStep = 1
    $stepName = $stages[0]
    $state = 'Running'

    if (Test-IssuComplete -Status $Status) {
        return [pscustomobject]@{
            CurrentStep = $stages.Count
            TotalSteps  = $stages.Count
            StepName    = 'ISSU Complete'
            State       = 'Complete'
        }
    }

    for ($i = 0; $i -lt $stages.Count; $i++) {
        $name = $stages[$i]
        $statusText = Get-ProgressItemStatusByName -Items $items -StageName $name

        if ($statusText -match '^(?i)Complete$') {
            $currentStep = [math]::Min($i + 2, $stages.Count)
            if ($i -lt ($stages.Count - 1)) {
                $stepName = $stages[$i + 1]
            }
            else {
                $stepName = $name
            }
            continue
        }

        if ($statusText -match '^(?i)In Progress$') {
            $currentStep = $i + 1
            $stepName = $name
            break
        }

        if ($statusText -match '^(?i)Failed$|^(?i)Error$') {
            $currentStep = $i + 1
            $stepName = $name
            $state = 'Failed'
            break
        }

        $currentStep = $i + 1
        $stepName = $name
        break
    }

    $overallState = [string]$Status.software_update_state
    if ($overallState -match '(?i)failed|error|aborted') {
        $state = 'Failed'
    }

    return [pscustomobject]@{
        CurrentStep = $currentStep
        TotalSteps  = $stages.Count
        StepName    = $stepName
        State       = $state
    }
}

function Is-AuthRejected {
    param(
        [int]$StatusCode,
        [string]$Body,
        [string]$Message
    )

    if ($StatusCode -in 401, 403) {
        return $true
    }

    $text = @($Body, $Message) -join ' '
    if ($text -match '(?i)Unauthorized|Forbidden|auth rejected|authentication|permission denied|401|403') {
        return $true
    }

    return $false
}

function Invoke-IssuStart {
    param(
        [Parameter(Mandatory = $true)][string]$BaseUrl,
        [Parameter(Mandatory = $true)][Microsoft.PowerShell.Commands.WebRequestSession]$Session,
        [Parameter(Mandatory = $true)][int]$RollbackTimerMinutes,
        [switch]$AutoConfirm
    )

    $payload = @{
        num_software_update_validate_requested = 0
        software_update_confirmed              = [bool]$AutoConfirm
        software_update_rollback_timer         = $RollbackTimerMinutes
        software_update_rollback_timer_enabled = $true
        software_update_start                  = $true
    }

    $json = $payload | ConvertTo-Json -Depth 6 -Compress
    $resp = Invoke-ArubaRequest -Method Put -Uri "$BaseUrl/system/issu" -Session $Session -Body $json -ContentType "application/json"

    Assert-ArubaSuccess -Action 'ISSU start' -Response $resp
}

function Confirm-Issu {
    param(
        [Parameter(Mandatory = $true)][string]$BaseUrl,
        [Parameter(Mandatory = $true)][Microsoft.PowerShell.Commands.WebRequestSession]$Session
    )

    $payload = @{
        software_update_confirmed = $true
    }

    $json = $payload | ConvertTo-Json -Depth 4 -Compress
    $resp = Invoke-ArubaRequest -Method Put -Uri "$BaseUrl/system/issu" -Session $Session -Body $json -ContentType "application/json"

    Assert-ArubaSuccess -Action 'ISSU confirm' -Response $resp
}

function Wait-For-IssuConfirm {
    param(
        [Parameter(Mandatory = $true)][string]$BaseUrl,
        [Parameter(Mandatory = $true)][Microsoft.PowerShell.Commands.WebRequestSession]$Session,
        [int]$Attempts = 5,
        [int]$DelaySeconds = 3
    )

    for ($i = 1; $i -le $Attempts; $i++) {
        try {
            $check = Get-IssuStatusRaw -BaseUrl $BaseUrl -Session $Session
            if ($check.StatusCode -eq 200) {
                $status = Try-Parse-IssuStatus -Body $check.Body
                if ($null -ne $status) {
                    if ([string]$status.software_update_confirmed -eq 'True') {
                        return $true
                    }
                }
            }
        }
        catch {
        }

        Start-Sleep -Seconds $DelaySeconds
    }

    return $false
}

function Ensure-IssuConfirmed {
    param(
        [Parameter(Mandatory = $true)][string]$BaseUrl,
        [Parameter(Mandatory = $true)][Microsoft.PowerShell.Commands.WebRequestSession]$Session,
        [int]$Retries = 5
    )

    for ($i = 1; $i -le $Retries; $i++) {
        try {
            Confirm-Issu -BaseUrl $BaseUrl -Session $Session
            if (Wait-For-IssuConfirm -BaseUrl $BaseUrl -Session $Session -Attempts 5 -DelaySeconds 2) {
                return $true
            }
        }
        catch {
        }

        Start-Sleep -Seconds 3
    }

    return $false
}

function New-SwitchEvent {
    param(
        [string]$Type,
        [string]$SwitchIP,
        [string]$SwitchName,
        [string]$Topology,
        [string]$Outcome,
        [int]$CurrentStep,
        [int]$TotalSteps,
        [string]$StepName,
        [string]$State,
        [bool]$Confirmed,
        [string]$Message
    )

    [pscustomobject]@{
        Type        = $Type
        SwitchIP    = $SwitchIP
        SwitchName  = $SwitchName
        Topology    = $Topology
        Outcome     = $Outcome
        CurrentStep = $CurrentStep
        TotalSteps  = $TotalSteps
        StepName    = $StepName
        State       = $State
        Confirmed   = $Confirmed
        Message     = $Message
        Timestamp   = Get-Date
        Key         = "$SwitchName|$SwitchIP"
    }
}

function Read-SwitchList {
    param($Path)

    if (-not $Path) {
        throw "Switch list path is empty."
    }

    $Path = [string]$Path
    $Path = $Path.Trim().Trim('"').Trim("'")

    if (-not [System.IO.Path]::IsPathRooted($Path)) {
        $Path = Join-Path (Get-Location).Path $Path
    }

    if (-not (Test-Path -LiteralPath $Path)) {
        throw "Switch list file not found: $Path"
    }

    $items = @()

    foreach ($line in Get-Content -LiteralPath $Path) {
        $trim = $line.Trim()
        if (-not $trim) { continue }
        if ($trim.StartsWith('#')) { continue }

        $ip = $null
        $name = $null

        if ($trim -match ',') {
            $parts = $trim.Split(',', 2)
            $ip = $parts[0].Trim()
            $name = $parts[1].Trim()
        }
        else {
            $parts = $trim -split '\s+', 2
            $ip = $parts[0].Trim()
            if ($parts.Count -gt 1) {
                $name = $parts[1].Trim()
            }
        }

        if (-not $ip) { continue }
        if (-not $name) { $name = $ip }

        $items += [pscustomobject]@{
            SwitchIP   = $ip
            SwitchName = $name
            Key        = "$name|$ip"
        }
    }

    return @($items)
}

function Clear-LiveScreen {
    try {
        Clear-Host
    }
    catch {
    }
}

function Get-DisplayLineForSnapshot {
    param([Parameter(Mandatory = $true)]$Snap)

    if ($null -eq $Snap) {
        return ""
    }

    $top = if ($Snap.Topology) { $Snap.Topology } else { 'Unknown' }

    switch ($Snap.Outcome) {
        'Queued' {
            return ("{0,-22} [{1}] queued" -f $Snap.SwitchName, $top)
        }
        'Skipped' {
            return ("{0,-22} [{1}] skipped" -f $Snap.SwitchName, $top)
        }
        'Completed' {
            return ("{0,-22} [{1}] {2}/{3} {4}" -f $Snap.SwitchName, $top, $Snap.CurrentStep, $Snap.TotalSteps, $Snap.StepName)
        }
        'Failed' {
            if ($Snap.CurrentStep -gt 0) {
                return ("{0,-22} [{1}] {2}/{3} {4}" -f $Snap.SwitchName, $top, $Snap.CurrentStep, $Snap.TotalSteps, $Snap.StepName)
            }
            return ("{0,-22} [{1}] failed" -f $Snap.SwitchName, $top)
        }
        'TimedOut' {
            return ("{0,-22} [{1}] timed out" -f $Snap.SwitchName, $top)
        }
        default {
            if ($Snap.CurrentStep -gt 0) {
                return ("{0,-22} [{1}] {2}/{3} {4}" -f $Snap.SwitchName, $top, $Snap.CurrentStep, $Snap.TotalSteps, $Snap.StepName)
            }
            return ("{0,-22} [{1}] waiting" -f $Snap.SwitchName, $top)
        }
    }
}

function Render-LiveDashboard {
    param(
        [Parameter(Mandatory = $true)][object[]]$Switches,
        [Parameter(Mandatory = $true)][hashtable]$Latest,
        [Parameter(Mandatory = $true)][datetime]$StartedAt
    )

    Clear-LiveScreen

    $now = Get-Date
    $completed = 0
    $skipped = 0
    $failed = 0
    $running = 0

    foreach ($sw in $Switches) {
        $snap = $Latest[$sw.Key]
        if ($null -eq $snap) {
            $running++
            continue
        }

        switch ($snap.Outcome) {
            'Completed' { $completed++ }
            'Skipped'   { $skipped++ }
            'Failed'    { $failed++ }
            'TimedOut'  { $failed++ }
            default     { $running++ }
        }
    }

    Write-Host ("AOS-CX ISSU Batch  {0}" -f $now.ToString('yyyy-MM-dd HH:mm:ss'))
    Write-Host ("Started: {0}   Running: {1}   Completed: {2}   Skipped: {3}   Failed: {4}" -f $StartedAt.ToString('HH:mm:ss'), $running, $completed, $skipped, $failed)
    Write-Host ""

    foreach ($sw in $Switches) {
        $snap = $Latest[$sw.Key]
        if ($null -eq $snap) {
            Write-Host ("{0,-22} waiting" -f $sw.SwitchName)
            continue
        }

        Write-Host (Get-DisplayLineForSnapshot -Snap $snap)
    }
}

function Invoke-SingleSwitchWorkflow {
    param(
        [Parameter(Mandatory = $true)][string]$SwitchIP,
        [Parameter(Mandatory = $true)][string]$SwitchName,
        [Parameter(Mandatory = $true)][string]$Username,
        [Parameter(Mandatory = $true)][string]$Password,
        [Parameter(Mandatory = $true)][string]$RestApiVersion,
        [Parameter(Mandatory = $true)][int]$PollSeconds,
        [Parameter(Mandatory = $true)][int]$MaxMinutes,
        [Parameter(Mandatory = $true)][int]$RollbackTimerMinutes,
        [switch]$AutoConfirm
    )

    $baseUrl = "https://$SwitchIP/rest/$RestApiVersion"
    $session = New-ArubaSession
    $deadline = (Get-Date).AddMinutes($MaxMinutes)
    $backoffSeconds = 5
    $maxBackoffSeconds = 30
    $switchoverSeen = $false
    $consecutiveFailures = 0
    $maxFailuresBeforeReconnect = 3
    $topology = 'Unknown'
    $confirmed = $false

    try {
        Invoke-ArubaLogin -BaseUrl $baseUrl -Session $session -Username $Username -Password $Password

        $topology = Get-SwitchTopology -BaseUrl $baseUrl -Session $session
        Write-Output (New-SwitchEvent -Type 'Status' -SwitchIP $SwitchIP -SwitchName $SwitchName -Topology $topology -Outcome 'Running' -CurrentStep 0 -TotalSteps 7 -StepName 'Detecting topology' -State 'Running' -Confirmed $false -Message $null)

        if ($topology -ne 'VSF') {
            Write-Output (New-SwitchEvent -Type 'Result' -SwitchIP $SwitchIP -SwitchName $SwitchName -Topology $topology -Outcome 'Skipped' -CurrentStep 0 -TotalSteps 0 -StepName 'Skipped' -State 'Skipped' -Confirmed $false -Message "Topology is $topology, ISSU is only run for VSF here.")
            return
        }

        Invoke-IssuStart -BaseUrl $baseUrl -Session $session -RollbackTimerMinutes $RollbackTimerMinutes -AutoConfirm:$AutoConfirm
        Write-Output (New-SwitchEvent -Type 'Progress' -SwitchIP $SwitchIP -SwitchName $SwitchName -Topology $topology -Outcome 'Running' -CurrentStep 1 -TotalSteps 7 -StepName 'Initiate ISSU' -State 'Running' -Confirmed $false -Message $null)

        while ((Get-Date) -lt $deadline) {
            Start-Sleep -Seconds $PollSeconds

            try {
                $raw = Get-IssuStatusRaw -BaseUrl $baseUrl -Session $session

                if ($raw.StatusCode -eq 200) {
                    $status = Try-Parse-IssuStatus -Body $raw.Body
                    if ($null -eq $status) {
                        continue
                    }

                    if (-not $switchoverSeen -and (Get-SwitchoverStageSeen -Status $status)) {
                        $switchoverSeen = $true
                    }

                    $summary = Get-IssuProgressSummary -Status $status
                    $currentOutcome = if ($summary.State -eq 'Failed') { 'Failed' } else { 'Running' }

                    Write-Output (New-SwitchEvent -Type 'Progress' -SwitchIP $SwitchIP -SwitchName $SwitchName -Topology $topology -Outcome $currentOutcome -CurrentStep $summary.CurrentStep -TotalSteps $summary.TotalSteps -StepName $summary.StepName -State $summary.State -Confirmed ([bool]$status.software_update_confirmed) -Message $null)

                    if (Test-IssuComplete -Status $status) {
                        if (-not $confirmed) {
                            $confirmed = Ensure-IssuConfirmed -BaseUrl $baseUrl -Session $session -Retries 5
                        }

                        $finalMessage = if ($confirmed) { 'Confirmed' } else { 'Confirm sent but not yet verified' }

                        Write-Output (New-SwitchEvent -Type 'Result' -SwitchIP $SwitchIP -SwitchName $SwitchName -Topology $topology -Outcome 'Completed' -CurrentStep 7 -TotalSteps 7 -StepName 'ISSU Complete' -State 'Complete' -Confirmed $confirmed -Message $finalMessage)
                        return
                    }

                    $state = [string]$status.software_update_state
                    if ($state -match '(?i)failed|error|aborted') {
                        $errSummary = $null
                        if ($null -ne $status.error) {
                            $errSummary = Format-ErrorSummary -ErrorObject $status.error
                        }
                        if (-not $errSummary) {
                            $errSummary = "ISSU ended in a failure state: $state"
                        }

                        Write-Output (New-SwitchEvent -Type 'Result' -SwitchIP $SwitchIP -SwitchName $SwitchName -Topology $topology -Outcome 'Failed' -CurrentStep $summary.CurrentStep -TotalSteps $summary.TotalSteps -StepName $summary.StepName -State $summary.State -Confirmed $confirmed -Message $errSummary)
                        return
                    }

                    $consecutiveFailures = 0
                    $backoffSeconds = 5
                    continue
                }

                if (Is-AuthRejected -StatusCode $raw.StatusCode -Body $raw.Body -Message $null) {
                    $backoffSeconds = Step-ArubaBackoff -BackoffSeconds $backoffSeconds -MaxBackoffSeconds $maxBackoffSeconds
                    $recovery = Reset-ArubaRecoveryState -BaseUrl $baseUrl -Username $Username -Password $Password
                    $session = $recovery.Session
                    $consecutiveFailures = $recovery.ConsecutiveFailures
                    $backoffSeconds = $recovery.BackoffSeconds
                    continue
                }

                if ($raw.StatusCode -ge 500 -and $raw.StatusCode -lt 600 -and -not $switchoverSeen) {
                    continue
                }

                $consecutiveFailures++
                if ($consecutiveFailures -ge $maxFailuresBeforeReconnect) {
                    $recovery = Reset-ArubaRecoveryState -BaseUrl $baseUrl -Username $Username -Password $Password
                    $session = $recovery.Session
                    $consecutiveFailures = $recovery.ConsecutiveFailures
                    $backoffSeconds = $recovery.BackoffSeconds
                }
                continue
            }
            catch {
                $msg = $_.Exception.Message
                if (Is-AuthRejected -StatusCode 0 -Body $null -Message $msg) {
                    $backoffSeconds = Step-ArubaBackoff -BackoffSeconds $backoffSeconds -MaxBackoffSeconds $maxBackoffSeconds
                    $recovery = Reset-ArubaRecoveryState -BaseUrl $baseUrl -Username $Username -Password $Password
                    $session = $recovery.Session
                    $consecutiveFailures = $recovery.ConsecutiveFailures
                    $backoffSeconds = $recovery.BackoffSeconds
                    continue
                }

                if (-not $switchoverSeen) {
                    continue
                }

                $consecutiveFailures++
                if ($consecutiveFailures -ge $maxFailuresBeforeReconnect) {
                    $recovery = Reset-ArubaRecoveryState -BaseUrl $baseUrl -Username $Username -Password $Password
                    $session = $recovery.Session
                    $consecutiveFailures = $recovery.ConsecutiveFailures
                    $backoffSeconds = $recovery.BackoffSeconds
                }
                else {
                    $backoffSeconds = Step-ArubaBackoff -BackoffSeconds $backoffSeconds -MaxBackoffSeconds $maxBackoffSeconds
                }
                continue
            }
        }

        Write-Output (New-SwitchEvent -Type 'Result' -SwitchIP $SwitchIP -SwitchName $SwitchName -Topology $topology -Outcome 'TimedOut' -CurrentStep 0 -TotalSteps 0 -StepName 'Timed out' -State 'TimedOut' -Confirmed $confirmed -Message 'Timed out waiting for ISSU completion.')
    }
    catch {
        Write-Output (New-SwitchEvent -Type 'Result' -SwitchIP $SwitchIP -SwitchName $SwitchName -Topology $topology -Outcome 'Failed' -CurrentStep 0 -TotalSteps 0 -StepName 'Failed' -State 'Failed' -Confirmed $confirmed -Message $_.Exception.Message)
    }
    finally {
        try { Invoke-ArubaLogout -BaseUrl $baseUrl -Session $session } catch {}
    }
}

function Invoke-BatchWorkflow {
    param(
        [Parameter(Mandatory = $true)][string]$SwitchListPath,
        [Parameter(Mandatory = $true)][string]$RestApiVersion,
        [Parameter(Mandatory = $true)][int]$ThrottleLimit,
        [Parameter(Mandatory = $true)][int]$PollSeconds,
        [Parameter(Mandatory = $true)][int]$MaxMinutes,
        [Parameter(Mandatory = $true)][int]$RollbackTimerMinutes,
        [switch]$AutoConfirm,
        [Parameter(Mandatory = $true)][string]$Username,
        [Parameter(Mandatory = $true)][string]$Password
    )

    $switches = @(Read-SwitchList -Path $SwitchListPath)
    if ($switches.Count -eq 0) {
        throw "No switches found in $SwitchListPath"
    }

    if (-not $PSCommandPath) {
        throw "Unable to determine script path. Save the script to a .ps1 file before running batch mode."
    }

    $jobs = New-Object System.Collections.ArrayList
    $latest = @{}
    $scriptPath = $PSCommandPath
    $startedAt = Get-Date

    foreach ($sw in $switches) {
        $latest[$sw.Key] = New-SwitchEvent -Type 'Status' -SwitchIP $sw.SwitchIP -SwitchName $sw.SwitchName -Topology 'Unknown' -Outcome 'Queued' -CurrentStep 0 -TotalSteps 7 -StepName 'Queued' -State 'Queued' -Confirmed $false -Message $null
    }

    function Drain-JobOutput {
        param(
            [Parameter(Mandatory = $true)]$Job
        )

        try {
            $out = Receive-Job -Job $Job -ErrorAction SilentlyContinue
            foreach ($item in @($out)) {
                if ($null -eq $item) { continue }
                if (-not $item.PSObject.Properties['Key']) { continue }
                $latest[$item.Key] = $item
            }
        }
        catch {
        }
    }

    $pending = New-Object System.Collections.Queue
    foreach ($sw in $switches) {
        $pending.Enqueue($sw)
    }

    while ($pending.Count -gt 0 -or $jobs.Count -gt 0) {
        while ($pending.Count -gt 0 -and $jobs.Count -lt [int]$ThrottleLimit) {
            $sw = $pending.Dequeue()

            $job = Start-Job -Name $sw.SwitchName -ScriptBlock {
                param(
                    [string]$ScriptPath,
                    [string]$SwitchIP,
                    [string]$SwitchName,
                    [string]$Username,
                    [string]$Password,
                    [string]$RestApiVersion,
                    [int]$PollSeconds,
                    [int]$MaxMinutes,
                    [int]$RollbackTimerMinutes,
                    [bool]$AutoConfirm
                )

                $params = @{
                    NoRelaunch           = $true
                    Worker               = $true
                    SwitchIP             = $SwitchIP
                    SwitchName           = $SwitchName
                    Username             = $Username
                    Password             = $Password
                    RestApiVersion       = $RestApiVersion
                    PollSeconds          = $PollSeconds
                    MaxMinutes           = $MaxMinutes
                    RollbackTimerMinutes = $RollbackTimerMinutes
                }

                if ($AutoConfirm) {
                    $params.AutoConfirm = $true
                }

                & $ScriptPath @params
            } -ArgumentList @(
                $scriptPath,
                $sw.SwitchIP,
                $sw.SwitchName,
                $Username,
                $Password,
                $RestApiVersion,
                $PollSeconds,
                $MaxMinutes,
                $RollbackTimerMinutes,
                [bool]$AutoConfirm
            )

            [void]$jobs.Add($job)
        }

        $jobSnapshot = @($jobs.ToArray())
        foreach ($job in $jobSnapshot) {
            Drain-JobOutput -Job $job
        }

        Render-LiveDashboard -Switches $switches -Latest $latest -StartedAt $startedAt
        Start-Sleep -Seconds 1

        $jobSnapshot = @($jobs.ToArray())
        foreach ($job in $jobSnapshot) {
            if ($job.State -in 'Completed', 'Failed', 'Stopped') {
                Drain-JobOutput -Job $job
                try { Remove-Job -Job $job -Force | Out-Null } catch {}
                [void]$jobs.Remove($job)
            }
        }
    }

    Clear-LiveScreen
    Write-Host "Summary:"
    $summary = foreach ($sw in $switches) {
        $snap = $latest[$sw.Key]
        if ($null -eq $snap) {
            [pscustomobject]@{
                SwitchName = $sw.SwitchName
                SwitchIP   = $sw.SwitchIP
                Topology   = 'Unknown'
                Outcome    = 'Unknown'
                Confirmed  = $false
                Message    = $null
            }
        }
        else {
            [pscustomobject]@{
                SwitchName = $sw.SwitchName
                SwitchIP   = $sw.SwitchIP
                Topology   = $snap.Topology
                Outcome    = $snap.Outcome
                Confirmed  = [bool]$snap.Confirmed
                Message    = $snap.Message
            }
        }
    }

    $summary | Sort-Object SwitchName | Format-Table -AutoSize
}

if ($Worker) {
    if ([string]::IsNullOrWhiteSpace($Username) -or [string]::IsNullOrWhiteSpace($Password)) {
        throw "Worker mode requires -Username and -Password."
    }

    if ([string]::IsNullOrWhiteSpace($SwitchName)) {
        $SwitchName = $SwitchIP
    }

    Invoke-SingleSwitchWorkflow `
        -SwitchIP $SwitchIP `
        -SwitchName $SwitchName `
        -Username $Username `
        -Password $Password `
        -RestApiVersion $RestApiVersion `
        -PollSeconds $PollSeconds `
        -MaxMinutes $MaxMinutes `
        -RollbackTimerMinutes $RollbackTimerMinutes `
        -AutoConfirm:$AutoConfirm

    return
}

if ([string]::IsNullOrWhiteSpace($SwitchListPath)) {
    $defaultPath = if ($PSScriptRoot) {
        Join-Path $PSScriptRoot 'switches.txt'
    }
    else {
        Join-Path (Get-Location).Path 'switches.txt'
    }
    $SwitchListPath = $defaultPath
}

if ([string]::IsNullOrWhiteSpace($Username) -or [string]::IsNullOrWhiteSpace($Password)) {
    $cred = Get-Credential -Message "Enter Aruba CX credentials"
    $Username = $cred.UserName
    $Password = $cred.GetNetworkCredential().Password
}

$batchArgs = @{
    SwitchListPath       = [string]$SwitchListPath
    RestApiVersion       = [string]$RestApiVersion
    ThrottleLimit        = [int]$ThrottleLimit
    PollSeconds          = [int]$PollSeconds
    MaxMinutes           = [int]$MaxMinutes
    RollbackTimerMinutes = [int]$RollbackTimerMinutes
    Username             = [string]$Username
    Password             = [string]$Password
}

if ($AutoConfirm) {
    $batchArgs.AutoConfirm = $true
}

Invoke-BatchWorkflow @batchArgs
