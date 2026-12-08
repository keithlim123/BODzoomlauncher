[CmdletBinding()]
param(
    [ValidateSet('DryRun','PrivacyCheck','JoinNow','Scheduled','Install','Uninstall','Status','SelfTest')]
    [string]$Mode = 'DryRun',
    [switch]$Wake
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$TaskName = 'Nightly Zoom Joiner'
$LogDir = Join-Path $PSScriptRoot 'logs'
$StatePath = Join-Path $LogDir 'last-dispatch.json'

function Convert-MeetingLink([string]$Link) {
    $uri = $null
    if (-not [Uri]::TryCreate($Link, [UriKind]::Absolute, [ref]$uri) -or
        $uri.Scheme -ne 'https' -or
        ($uri.Host -ne 'zoom.us' -and -not $uri.Host.EndsWith('.zoom.us')) -or
        $uri.UserInfo -or -not $uri.IsDefaultPort) {
        throw 'Enter a valid HTTPS Zoom meeting invite link.'
    }
    $pathMatch = [regex]::Match($uri.AbsolutePath, '^/j/([0-9]{9,11})/?$')
    if (-not $pathMatch.Success) { throw 'Enter a valid HTTPS Zoom meeting invite link.' }
    $meetingId = $pathMatch.Groups[1].Value
    if ($uri.Query -and $uri.Query -notmatch '^\?pwd=[a-zA-Z0-9_%+.-]+$') {
        throw 'Only one optional Zoom invite passcode token is supported.'
    }
    $query = $uri.Query -replace '^\?', '&'
    [pscustomobject]@{
        Host = $uri.Host
        Native = ('zoommtg://{0}/join?action=join&confno={1}{2}' -f $uri.Host, $meetingId, $query)
    }
}

function Get-TaipeiNow {
    $zone = [TimeZoneInfo]::FindSystemTimeZoneById('Taipei Standard Time')
    [TimeZoneInfo]::ConvertTime([DateTimeOffset]::UtcNow, $zone)
}

function Test-TimeWindow([DateTimeOffset]$Now, [int]$WindowMinutes) {
    $Now.TimeOfDay -lt [TimeSpan]::FromMinutes($WindowMinutes + 1)
}

function Write-Log([string]$Message) {
    if (-not (Test-Path -LiteralPath $LogDir)) {
        New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
    }
    $line = '{0:yyyy-MM-dd HH:mm:ss zzz} {1}' -f (Get-TaipeiNow), $Message
    Add-Content -LiteralPath (Join-Path $LogDir 'autozoom.log') -Value $line -Encoding UTF8
    Write-Host $line
}

function Find-Zoom {
    $key = [Microsoft.Win32.Registry]::ClassesRoot.OpenSubKey('zoommtg\shell\open\command')
    if ($null -eq $key) { throw 'Install Zoom Workplace and let it register the zoommtg protocol.' }
    try { $command = [string]$key.GetValue('') }
    finally { $key.Dispose() }
    $handler = [regex]::Match($command, '^\s*"?(?<exe>[^"]+?\.exe)(?:"|\s|$)', 'IgnoreCase')
    if (-not $handler.Success) {
        throw 'Could not identify the Zoom protocol handler.'
    }
    $exe = [Environment]::ExpandEnvironmentVariables($handler.Groups['exe'].Value)
    if ([IO.Path]::GetFileName($exe) -ne 'Zoom.exe' -or -not (Test-Path -LiteralPath $exe -PathType Leaf)) {
        throw 'The zoommtg handler does not point to Zoom.exe.'
    }
    $certificate = Get-AuthenticodeSignature -LiteralPath $exe
    if ($certificate.Status -ne 'Valid' -or $certificate.SignerCertificate.Subject -notmatch 'CN="?Zoom (?:Video )?Communications(?:,|"|\s|$)') {
        throw 'Windows could not verify the Zoom handler signature.'
    }
    $exe
}

function Get-ZoomWindows([string]$Executable) {
    $desktop = [System.Windows.Automation.AutomationElement]::RootElement
    foreach ($process in @(Get-Process -Name Zoom -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $Executable })) {
        $condition = New-Object System.Windows.Automation.PropertyCondition -ArgumentList (
            [System.Windows.Automation.AutomationElement]::ProcessIdProperty, [int]$process.Id
        )
        $desktop.FindAll([System.Windows.Automation.TreeScope]::Children, $condition)
    }
}

function Get-Controls($Window) {
    $elements = $Window.FindAll([System.Windows.Automation.TreeScope]::Descendants,
        [System.Windows.Automation.Condition]::TrueCondition)
    if ($elements.Count -gt 2500) { throw 'Zoom exposed too many controls to verify safely.' }
    $elements
}

function Get-IdleZoomHome([string]$Executable) {
    $windows = @(Get-ZoomWindows $Executable | Where-Object {
        $_.Current.ControlType -eq [System.Windows.Automation.ControlType]::Window
    })
    if ($windows.Count -ne 1) { return }
    $window = $windows[0]
    if ($window.Current.IsOffscreen -or $window.Current.Name -notmatch '^Zoom(?: Workplace)?$') { return }
    $names = @(Get-Controls $window | ForEach-Object { ([string]$_.Current.Name).Trim() })
    $hasJoin = $names -contains 'Join' -or $names -contains 'Join a Meeting' -or $names -contains 'Join Meeting'
    $hasHome = $names -contains 'New Meeting' -or $names -contains 'Schedule a Meeting'
    $blocked = $names -match '^(Leave Meeting|End Meeting|Waiting Room|Join Audio|Meeting Passcode|Stop (My )?Video)\b'
    if ($hasJoin -and $hasHome -and -not $blocked) { $window }
}

function Select-Navigation($Control) {
    $pattern = $null
    if ($Control.TryGetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern, [ref]$pattern)) {
        $pattern.Select()
        return $true
    }
    if ($Control.TryGetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern, [ref]$pattern)) {
        $pattern.Invoke()
        return $true
    }
    $false
}

function Read-PrivacyControls($Page, $Aliases, $Values) {
    foreach ($control in @(Get-Controls $Page)) {
        $label = ([string]$control.Current.Name).Trim()
        if (-not $Aliases.ContainsKey($label)) { continue }
        $pattern = $null
        if ($control.TryGetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern, [ref]$pattern)) {
            $key = $Aliases[$label]
            $Values[$key] = @($Values[$key]) + @([string]$pattern.Current.ToggleState)
        }
    }
}

function Confirm-ZoomPrivacy([string]$Executable) {
    $home = Get-IdleZoomHome $Executable
    if ($null -eq $home) { throw 'Cannot verify idle Zoom Home. Return to Home and close any meeting or dialog.' }
    $buttons = @(Get-Controls $home | Where-Object {
        $_.Current.ControlType -eq [System.Windows.Automation.ControlType]::Button -and
        ([string]$_.Current.Name).Trim() -in @('Settings', 'Open Settings', 'Zoom Settings')
    })
    if ($buttons.Count -ne 1 -or -not (Select-Navigation $buttons[0])) {
        throw 'Zoom did not expose one Settings button on Home.'
    }
    $settings = $null
    for ($attempt = 0; $attempt -lt 20; $attempt++) {
        $windows = @(Get-ZoomWindows $Executable | Where-Object { $_.Current.Name -in @('Settings', 'Zoom Settings') })
        if ($windows.Count -eq 1) { $settings = $windows[0]; break }
        Start-Sleep -Milliseconds 250
    }
    if ($null -eq $settings) { throw 'Could not identify the Zoom Settings window.' }
    $aliases = @{
        'Keep my camera off' = 'camera'; 'Turn off my video' = 'camera'; 'Stop my video when joining' = 'camera'
        'Keep my microphone muted' = 'mic'; 'Mute my microphone' = 'mic'
        'Show video preview first' = 'preview'; 'Show video preview' = 'preview'
        'Always show video preview dialog when joining' = 'preview'
        'Automatically connect to computer audio' = 'computer-audio'; 'Automatically connect audio' = 'computer-audio'
        'Automatically join audio by computer when joining a meeting' = 'computer-audio'; 'Auto connect audio' = 'computer-audio'
        'Automatically join computer audio' = 'computer-audio'
    }
    $values = @{}
    try {
        Read-PrivacyControls $settings $aliases $values
        foreach ($category in @('^(Meetings & Webinars|Meetings and Webinars|Meetings)$', '^Audio$', '^(Video & Effects|Video)$')) {
            $tabs = @(Get-Controls $settings | Where-Object {
                ([string]$_.Current.Name).Trim() -match $category -and
                $_.Current.ControlType.ProgrammaticName -in @('ControlType.TabItem','ControlType.ListItem','ControlType.TreeItem','ControlType.Button')
            })
            if ($tabs.Count -eq 1 -and (Select-Navigation $tabs[0])) {
                Start-Sleep -Milliseconds 700
                Read-PrivacyControls $settings $aliases $values
            }
        }
    } finally {
        $windowPattern = $null
        if ($settings.TryGetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern, [ref]$windowPattern)) {
            $windowPattern.Close()
        }
    }
    $expected = @{ camera = 'On'; mic = 'On'; preview = 'Off'; 'computer-audio' = 'On' }
    $missing = @()
    foreach ($name in $expected.Keys) {
        $observed = @($values[$name] | Where-Object { $_ } | Sort-Object -Unique)
        if ($observed.Count -ne 1 -or $observed[0] -ne $expected[$name]) { $missing += $name }
    }
    if ($missing.Count) { throw ('Zoom settings missing, ambiguous or incorrect: ' + ($missing -join ', ')) }
    Write-Log 'Verified camera off, microphone muted, preview off, and automatic computer audio.'
    for ($attempt = 0; $attempt -lt 16; $attempt++) {
        if ($null -ne (Get-IdleZoomHome $Executable)) { return }
        Start-Sleep -Milliseconds 250
    }
    throw 'Zoom did not return to idle Home.'
}

function Get-MeetingState([string]$Executable) {
    foreach ($window in @(Get-ZoomWindows $Executable)) {
        $names = @(Get-Controls $window | ForEach-Object { $_.Current.Name })
        if ($names -match 'waiting room|host will (?:let you in|admit)') { return 'waiting-room' }
        if ($names -match 'waiting for the host|meeting (?:has not|hasn.t) started') { return 'host-not-started' }
        if ($names -match 'meeting passcode') { return 'passcode-required' }
        if ($names -match 'sign in to join|authentication required') { return 'authentication-required' }
        if ($names -match 'unable to connect|check your network connection') { return 'connection-error' }
        if (($names -match '^(Leave|End)(?: Meeting)?$') -and
            ($names -match '^Unmute\b') -and ($names -match '^Start (?:My )?Video\b') -and
            -not ($names -match '^Mute\b|^Stop (?:My )?Video\b')) { return 'in-meeting-private' }
    }
    'unknown'
}

if ($Mode -eq 'SelfTest') {
    $example = Convert-MeetingLink 'https://zoom.us/j/12345678901?pwd=a%2Bb#success'
    if ($example.Native -ne 'zoommtg://zoom.us/join?action=join&confno=12345678901&pwd=a%2Bb') { throw 'Native URL test failed.' }
    $rejected = $false
    try { Convert-MeetingLink 'https://zoom.us.invalid/j/12345678901' | Out-Null } catch { $rejected = $true }
    if (-not $rejected) { throw 'Invalid host was accepted.' }
    if (-not (Test-TimeWindow ([DateTimeOffset]'2026-12-08T00:10:59+08:00') 10) -or
        (Test-TimeWindow ([DateTimeOffset]'2026-12-08T00:11:00+08:00') 10)) { throw 'Window boundary test failed.' }
    'Self-test passed.'
    return
}

if ($Mode -eq 'Uninstall') {
    if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    }
    Write-Host 'Nightly Zoom task removed. Local logs were kept.'
    return
}
if ($Mode -eq 'Status') {
    Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue | Select-Object TaskName, State
    if (Test-Path -LiteralPath $StatePath) { Get-Content -LiteralPath $StatePath }
    return
}

$lock = $null
try {
    if ($PSVersionTable.PSEdition -ne 'Desktop') { throw 'Run this in Windows PowerShell 5.1 (powershell.exe).' }
    $configPath = Join-Path $PSScriptRoot 'config.json'
    $config = Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json
    $link = Convert-MeetingLink $config.meeting_url
    if ($config.meeting_url -eq 'https://zoom.us/j/12345678901') { throw 'Set your meeting link in config.json.' }
    if ($config.timezone -ne 'Asia/Taipei' -or $config.hour -ne 0 -or $config.minute -ne 0 -or
        $config.window_minutes -notin (1..30) -or $config.transport -ne 'native') {
        throw 'Expected Taipei midnight, a 1-30 minute window, and native transport.'
    }
    if ([TimeZoneInfo]::Local.Id -ne 'Taipei Standard Time') { throw 'Task Scheduler needs the Taipei Windows time zone.' }
    $now = Get-TaipeiNow
    if ($Mode -eq 'Scheduled' -and -not (Test-TimeWindow $now $config.window_minutes)) {
        Write-Log 'Skipped outside the Taipei join window.'
        return
    }
    $zoom = Find-Zoom
    if ($Mode -eq 'DryRun') { Write-Host "Configuration valid. Zoom: $zoom. Time zone: Taipei."; return }
    Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
    if ($Mode -in @('PrivacyCheck','Install')) {
        if (-not @(Get-Process -Name Zoom -ErrorAction SilentlyContinue).Count) { Start-Process -FilePath $zoom }
        Start-Sleep -Seconds 3
        Confirm-ZoomPrivacy $zoom
        if ($Mode -eq 'PrivacyCheck') { return }
        if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
            throw 'The task already exists. Uninstall before reinstalling.'
        }
        $user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
        $arguments = '-NoProfile -File "{0}" -Mode Scheduled' -f $PSCommandPath
        $action = New-ScheduledTaskAction -Execute (Join-Path $PSHOME 'powershell.exe') -Argument $arguments -WorkingDirectory $PSScriptRoot
        $trigger = New-ScheduledTaskTrigger -Daily -At ([DateTime]::Today)
        $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -WakeToRun:$Wake -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 3)
        Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings | Out-Null
        Write-Log 'Nightly task registered at 00:00 Taipei.'
        return
    }

    New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
    try { $lock = [IO.File]::Open((Join-Path $LogDir 'join.lock'), 'OpenOrCreate', 'ReadWrite', 'None') }
    catch [IO.IOException] { Write-Log 'Skipped concurrent run.'; return }
    $today = $now.ToString('yyyy-MM-dd')
    if (Test-Path -LiteralPath $StatePath) {
        $last = Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json
        if ($last.date -eq $today) { Write-Log 'Skipped duplicate dispatch.'; return }
    }
    $reachable = $false
    foreach ($delay in @(0, 5, 15)) {
        if ($delay) { Start-Sleep -Seconds $delay }
        $tcp = New-Object Net.Sockets.TcpClient
        try {
            if ($tcp.ConnectAsync($link.Host, 443).Wait(5000) -and $tcp.Connected) { $reachable = $true; break }
        } catch {
            # Retry transient name resolution or connection failures before dispatch.
        } finally { $tcp.Dispose() }
        Write-Log 'Zoom network check failed.'
    }
    if (-not $reachable) { throw 'Could not reach the Zoom server.' }
    if (-not @(Get-Process -Name Zoom -ErrorAction SilentlyContinue).Count) { Start-Process -FilePath $zoom }
    Start-Sleep -Seconds 3
    Confirm-ZoomPrivacy $zoom
    $dispatch = Get-TaipeiNow
    if ($dispatch.ToString('yyyy-MM-dd') -ne $today -or
        ($Mode -eq 'Scheduled' -and -not (Test-TimeWindow $dispatch $config.window_minutes))) {
        Write-Log 'Skipped because the join window expired.'
        return
    }
    @{ date = $today; time = $dispatch.ToString('o') } | ConvertTo-Json -Compress |
        Set-Content -LiteralPath "$StatePath.tmp" -Encoding UTF8
    Move-Item -LiteralPath "$StatePath.tmp" -Destination $StatePath -Force
    try { Start-Process -FilePath $link.Native }
    catch { throw 'Windows rejected the Zoom handoff. The daily dispatch remains reserved.' }
    Write-Log 'Join link handed to Zoom. Attendance unconfirmed.'
    $deadline = [DateTime]::UtcNow.AddSeconds(55)
    $previous = 'unknown'
    while ([DateTime]::UtcNow -lt $deadline) {
        $state = Get-MeetingState $zoom
        if ($state -ne 'unknown' -and $state -ne $previous) { Write-Log "Zoom reported $state."; $previous = $state }
        if ($state -in @('in-meeting-private','passcode-required','authentication-required','connection-error')) { break }
        Start-Sleep -Seconds 3
    }
    if ($previous -ne 'in-meeting-private') { Write-Log 'Attendance or in-meeting privacy remains unverified.' }
} catch {
    Write-Log $_.Exception.Message
    exit 1
} finally {
    if ($null -ne $lock) { $lock.Dispose() }
}
