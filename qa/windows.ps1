#requires -Version 7.4
# Disposable GitHub-hosted runner only. Does not reconfigure Windows security.
# Launches the receiver using the Run command. Does not reboot the runner.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Setup,
    [Parameter(Mandatory,ParameterSetName='Executable')][string]$App,
    [Parameter(Mandatory,ParameterSetName='Hash')][ValidatePattern('^[0-9a-fA-F]{64}$')][string]$AppHash,
    [string]$OldSetup,
    [string]$Legacy,
    [string]$Manifest,
    [switch]$LiveFeed,
    [string]$Version = '0.35.0'
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if (!$IsWindows -or $env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted') {
    throw 'Requires a disposable GitHub-hosted Windows runner'
}
$started = Get-Date
$Setup = (Resolve-Path -LiteralPath $Setup).Path
if ($App) { $AppHash = (Get-FileHash -LiteralPath $App).Hash }
if ($Manifest -and !$OldSetup) { throw 'Manifest test requires OldSetup' }
$initial = if ($OldSetup) { (Resolve-Path -LiteralPath $OldSetup).Path } else { $Setup }
$install = Join-Path $env:LOCALAPPDATA 'Programs\SPOT Connect'
$exe = Join-Path $install 'SPOTConnect.exe'
$receiverPath = $exe
$config = Join-Path $env:LOCALAPPDATA 'SPOT-Gallery-Connect'
$backup = Join-Path $env:USERPROFILE 'SPOT Gallery'
$uninstallKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\SPOTConnect'
$runKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$runName = 'SPOT Gallery Connect'
$login = '"' + $exe + '" --login'
$base = 'http://127.0.0.1:39246'
$shortcuts = @('Programs','DesktopDirectory') | ForEach-Object {
    Join-Path ([Environment]::GetFolderPath($_, 'Create')) 'SPOT Connect.lnk'
}

function Assert-Spot([bool]$ok, [string]$label) {
    if (!$ok) { throw "SPOT validation failed: $label" }
}
function Get-SpotLogin {
    if (Test-Path -LiteralPath $runKey) { (Get-Item -LiteralPath $runKey).GetValue($runName) }
}
function Invoke-SpotProgram([string]$file, [string]$arguments, [int]$expected = 0) {
    $process = Start-Process -FilePath $file -ArgumentList $arguments -PassThru
    if (!$process.WaitForExit(60000)) { throw "Timeout: $file $arguments" }
    Assert-Spot ($process.ExitCode -eq $expected) "$file $arguments returned $($process.ExitCode), expected $expected"
}
function Wait-Spot([scriptblock]$predicate, [string]$label, [int]$seconds = 30) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        if (& $predicate) { return }
        Start-Sleep -Milliseconds 300
    } until ($timer.Elapsed.TotalSeconds -gt $seconds)
    throw "Timeout: $label"
}
function Get-SpotProcess {
    $name = [IO.Path]::GetFileNameWithoutExtension($receiverPath)
    Get-Process -Name $name -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $receiverPath }
}
function Get-SpotHash([byte[]]$bytes) {
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
}
function Invoke-SpotPanel([string]$action) {
    $headers = @{ 'X-Panel' = [IO.File]::ReadAllText((Join-Path $config 'panel.key')); Origin = $base }
    $method = if ($action -eq 'status') { 'GET' } else { 'POST' }
    $response = Invoke-WebRequest -Uri "$base/$action" -Method $method -Headers $headers -NoProxy -TimeoutSec 6 -MaximumRedirection 0
    if ($method -eq 'GET') {
        Assert-Spot ($response.StatusCode -eq 200) 'panel status HTTP 200'
        return ($response.Content | ConvertFrom-Json)
    }
    Assert-Spot ($response.StatusCode -eq 204) "panel $action HTTP 204"
}
function Wait-SpotPanel([bool]$requireCurrent = $true, [int]$seconds = 30) {
    Wait-Spot {
        try {
            $response = Invoke-WebRequest "$base/instance" -NoProxy -TimeoutSec 2 -MaximumRedirection 0
            if ($response.StatusCode -ne 200) { return $false }
            if ($requireCurrent -and ($response.Headers['X-Spot-Version'] -join '') -ne $Version) { return $false }
            $s = Invoke-SpotPanel 'status'
            return ($s.registered -and $s.running)
        } catch { return $false }
    } 'authenticated panel + receiver' $seconds
    Assert-Spot (@(Get-SpotProcess).Count -eq 1) 'single receiver'
}
function Stop-SpotReceiver {
    $p = Get-SpotProcess
    [void]$p.Handle
    Invoke-SpotPanel 'exit'
    Assert-Spot ($p.WaitForExit(15000) -and $p.ExitCode -eq 0) 'graceful shutdown'
}
function Remove-SpotInstall {
    $u = (Get-ItemPropertyValue -LiteralPath $uninstallKey -Name UninstallString).Trim('"')
    Assert-Spot ($u -eq (Join-Path $install 'Uninstall.exe')) 'registered uninstall command'
    Invoke-SpotProgram $u '/S'
    Wait-Spot {
        !(Test-Path -LiteralPath $exe) -and !(Test-Path -LiteralPath $uninstallKey) -and !(Test-Path -LiteralPath $u)
    } 'uninstaller worker'
    Assert-Spot (!(Get-SpotLogin)) 'startup registration removed'
    foreach ($link in $shortcuts) { Assert-Spot (!(Test-Path -LiteralPath $link)) 'shortcut removed' }
}
function Test-SpotState {
    foreach ($path in $snapshot.Keys) {
        Assert-Spot ((Get-FileHash -LiteralPath $path).Hash -eq $snapshot[$path]) "preserved $(Split-Path $path -Leaf)"
    }
    Assert-Spot (@(Get-ChildItem -LiteralPath $backup -File -Filter '*.png' -Recurse).Count -eq 1) 'single backup'
}
function Show-SpotEvents {
    foreach ($log in @('Microsoft-Windows-Windows Defender/Operational','Microsoft-Windows-CodeIntegrity/Operational',
        'Microsoft-Windows-AppLocker/EXE and DLL','Microsoft-Windows-SmartScreen/Debug','Application')) {
        try {
            $info = Get-WinEvent -ListLog $log -ErrorAction Stop
            if (!$info.IsEnabled) { Write-Host "$log disabled"; continue }
            $events = Get-WinEvent -FilterHashtable @{ LogName=$log; StartTime=$started } -ErrorAction Stop
            $ids = @($events | Where-Object { $_.Message -match 'SPOT[ -]?Connect' } | Select-Object -ExpandProperty Id)
            Write-Host "$log product events: $($ids.Count) IDs $($ids -join ',')"
        } catch {
            if ($_.FullyQualifiedErrorId -like 'NoMatchingEventsFound*') { Write-Host "$log no events in test interval" }
            else { Write-Host "$log unavailable" }
        }
    }
    Write-Host 'SmartScreen user prompts, browser downloads and actual reboot NOT evaluated by this non-interactive test.'
}

# Reject any nonempty profile. No cleanup of user files, existing installs or network rules.
foreach ($path in @($install, $config, $backup, $uninstallKey) + $shortcuts) {
    Assert-Spot (!(Test-Path -LiteralPath $path)) 'fresh profile'
}
Assert-Spot (!(Get-SpotLogin)) 'fresh startup state'
$signature = (Get-AuthenticodeSignature -LiteralPath $Setup).Status
$hash = (Get-FileHash -LiteralPath $Setup).Hash
Write-Host "Setup Authenticode $signature SHA256 $hash"

# Pin the receiver's generated TLS certificate for the local phone fixture only.
Add-Type -TypeDefinition @'
using System;
using System.Net.Http;
using System.Security.Cryptography.X509Certificates;
public static class SpotTestPhone {
    public static HttpClient Open(string pemFile) {
        using var pin = X509Certificate2.CreateFromPem(System.IO.File.ReadAllText(pemFile));
        byte[] raw = pin.RawData;
        var h = new HttpClientHandler { UseProxy = false, AllowAutoRedirect = false };
        h.ServerCertificateCustomValidationCallback = (request, cert, chain, errors) =>
            cert != null && cert.RawData.AsSpan().SequenceEqual(raw);
        return new HttpClient(h) {
            BaseAddress = new Uri("https://127.0.0.1:39247/"),
            Timeout = TimeSpan.FromSeconds(10)
        };
    }
}
'@
try {
    Invoke-SpotProgram $initial '/S'
    Assert-Spot ((Test-Path -LiteralPath $exe) -and !(Get-SpotLogin)) 'per-user installation, startup off'
    $shell = New-Object -ComObject WScript.Shell
    foreach ($link in $shortcuts) {
        Assert-Spot ((Test-Path -LiteralPath $link) -and $shell.CreateShortcut($link).TargetPath -eq $exe) 'working shortcut'
    }
    $fromVersion = Get-ItemPropertyValue -LiteralPath $uninstallKey -Name DisplayVersion
    Write-Host "PASS first silent install $fromVersion, Start menu and desktop shortcuts"
    if ($OldSetup) { Assert-Spot ([version]$fromVersion -lt [version]$Version) 'old installer version' }
    if ($Legacy) {
        $receiverPath = (Resolve-Path -LiteralPath $Legacy).Path
        Assert-Spot ((Get-FileHash -LiteralPath $receiverPath).Hash -eq 'bed8a904e00208d49ee850c89d1da3dbf55073529ecad340e629f8627713a040') 'original 0.33.0 executable'
        Remove-SpotInstall
    }

    # Emulate an already linked phone without displaying QR credentials in CI.
    [void][IO.Directory]::CreateDirectory($config)
    $token = [Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(24)).ToLowerInvariant()
    $tokenFile = Join-Path $config 'phone.sha256'
    [IO.File]::WriteAllText($tokenFile, (Get-SpotHash ([Text.Encoding]::ASCII.GetBytes($token))))
    Start-Process -FilePath $receiverPath -ArgumentList '--login'
    Wait-SpotPanel $false
    $phone = [SpotTestPhone]::Open((Join-Path $config 'pc.pem'))
    if ((Invoke-SpotPanel 'status').online) {
        Invoke-SpotPanel 'new'
        $code = (Invoke-SpotPanel 'status').code.Split('|')
        Assert-Spot ($code.Count -eq 4 -and $code[0] -in @('SPOT31','SPOT35')) 'QR ticket generated'
        $phone.DefaultRequestHeaders.Add('X-Spot', $code[3])
        $paired = $phone.PostAsync('pair', [Net.Http.StringContent]::new('')).GetAwaiter().GetResult()
        [void]$paired.EnsureSuccessStatusCode()
        $token = $paired.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        [void]$phone.DefaultRequestHeaders.Remove('X-Spot')
        Write-Host 'PASS QR ticket pairing via pinned HTTPS'
    } else {
        Write-Host 'No private IPv4 for QR issuance; testing pre-linked fixture'
    }
    $phone.DefaultRequestHeaders.Add('X-Spot', $token)
    $available = $phone.GetStringAsync('storage').GetAwaiter().GetResult() | ConvertFrom-Json
    $choice = @($available.roots | Where-Object { $_.path -eq $backup })
    Assert-Spot ($choice.Count -eq 1) 'default storage choice'
    $request = @{ root=$choice[0].id; sub=''; expected=''; needed=128 } | ConvertTo-Json -Compress
    $result = $phone.PostAsync('storage', [Net.Http.StringContent]::new($request)).GetAwaiter().GetResult()
    [void]$result.EnsureSuccessStatusCode()
    $target = $result.Content.ReadAsStringAsync().GetAwaiter().GetResult() | ConvertFrom-Json
    Assert-Spot ($target.available -and $target.path -eq $backup) 'select storage'
    $photo = [Convert]::FromBase64String('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=')
    $digest = Get-SpotHash $photo
    $relative = "2026/12/사진/20261228_070000_$digest.png"
    $query = '?p=' + [Uri]::EscapeDataString($relative)
    $phone.DefaultRequestHeaders.Add('X-Storage', [string]$target.current)
    $phone.DefaultRequestHeaders.Add('X-Size', [string]$photo.Length)
    $phone.DefaultRequestHeaders.Add('X-Hash', $digest)
    $phone.DefaultRequestHeaders.Add('X-Offset', '0')
    $phone.DefaultRequestHeaders.Add('X-Chunk', $digest)
    $response = $phone.PostAsync(('chunk' + $query), [Net.Http.ByteArrayContent]::new($photo)).GetAwaiter().GetResult()
    [void]$response.EnsureSuccessStatusCode()
    Assert-Spot ((Get-FileHash -LiteralPath (Join-Path $backup $relative)).Hash -eq $digest) 'transferred PNG'
    Invoke-SpotPanel 'startup'
    Assert-Spot ((Get-SpotLogin) -eq ('"' + $receiverPath + '" --login')) 'initial user startup switch'
    Stop-SpotReceiver
    $snapshot = @{}
    foreach ($name in @('pc.pem','key.pem','phone.sha256','storage.json','activity.json')) {
        $path = Join-Path $config $name
        $snapshot[$path] = (Get-FileHash -LiteralPath $path).Hash
    }
    foreach ($name in @('.spot-gallery-storage', $relative)) {
        $path = Join-Path $backup $name
        $snapshot[$path] = (Get-FileHash -LiteralPath $path).Hash
    }
    Write-Host 'PASS pinned HTTPS storage selection and phone upload'

    if ($Legacy) {
        Invoke-SpotProgram $initial '/S'
        $receiverPath = $exe
        Assert-Spot ((Get-SpotLogin) -eq $login) '0.33.0 startup migrated'
        Test-SpotState
        Write-Host 'PASS original 0.33.0 portable migration'
    }
    if ($Manifest) {
        $queue = Join-Path $config 'updates'
        [void][IO.Directory]::CreateDirectory($queue)
        if ($LiveFeed) {
            Start-Process -FilePath $exe -ArgumentList '--login'
            Wait-SpotPanel $false
            $before = (Invoke-SpotPanel 'status')
            Assert-Spot ($before.version -eq $fromVersion -and $before.update.auto) 'automatic check enabled for previous build'
            $watch = [Diagnostics.Stopwatch]::StartNew()
            do {
                $s = Invoke-SpotPanel 'status'
                if ((Test-Path -LiteralPath (Join-Path $queue 'release.json')) -and !$s.update.checking) { break }
                if ($watch.Elapsed.TotalSeconds -gt 130) { throw "Website update did not arrive: $($s.update.message)" }
                Start-Sleep -Milliseconds 650
            } while ($true)
            Assert-Spot ($s.running -and $s.version -eq $fromVersion) 'no interruption or forced restart'
            Assert-Spot ((Get-FileHash -LiteralPath $Setup).Hash -eq (Get-FileHash -LiteralPath (Join-Path $queue 'SPOT-Connect-Setup.exe')).Hash) 'live installer hash'
            Assert-Spot ((Get-FileHash -LiteralPath $Manifest).Hash -eq (Get-FileHash -LiteralPath (Join-Path $queue 'release.json')).Hash) 'live signed feed bytes'
            Assert-Spot ($phone.GetStringAsync('ready').GetAwaiter().GetResult() -eq 'ok') 'phone still connected during auto download'
            Test-SpotState
            Stop-SpotReceiver
            Write-Host 'PASS previous build automatically checked the public website, verified and staged the exact live setup, while phone remained connected'
        } else {
            Copy-Item -LiteralPath $Setup -Destination (Join-Path $queue 'SPOT-Connect-Setup.exe')
            Copy-Item -LiteralPath $Manifest -Destination (Join-Path $queue 'release.json')
        }
        Assert-Spot ((Get-FileHash -LiteralPath $exe).Hash -ne $AppHash) 'initial binary differs'
        Start-Process -FilePath $exe -ArgumentList '--login'
        Wait-SpotPanel $true 120
        Write-Host "PASS receiver applied staged signed update $fromVersion -> $Version without manual install"
    } else {
        Invoke-SpotProgram $Setup '/S /BACKGROUND'
        Wait-SpotPanel
    }
    Assert-Spot ((Get-FileHash -LiteralPath $exe).Hash -eq $AppHash) 'installed application bytes'
    $signature = (Get-AuthenticodeSignature -LiteralPath $exe).Status
    Write-Host "App Authenticode $signature SHA256 $AppHash"
    Assert-Spot ((Get-ItemPropertyValue -LiteralPath $uninstallKey -Name DisplayVersion) -eq $Version) 'installed version'
    Assert-Spot ((Get-SpotLogin) -eq $login) 'startup migrated'
    $s = Invoke-SpotPanel 'status'
    Assert-Spot ($s.available -and $s.startup -and $s.files -eq 1) 'receiver restored'
    Test-SpotState
    $offset = $phone.GetStringAsync(('offset' + $query)).GetAwaiter().GetResult()
    Assert-Spot ($offset -eq [string]$photo.Length) 'same phone credentials and existing backup acknowledged'
    Write-Host "PASS background installation $fromVersion -> $Version and pairing, startup, certificate and backup preservation"
    if ($s.online) {
        Invoke-SpotPanel 'refresh-qr'
        $refresh = Invoke-SpotPanel 'status'
        $parts = $refresh.code.Split('|')
        Assert-Spot ($refresh.refresh -and $parts.Count -eq 4 -and $parts[0] -eq 'SPOT35R') 'refresh QR available'
        $phone.DefaultRequestHeaders.Add('X-Spot-Ticket', $parts[3])
        $renew = $phone.PostAsync('refresh', [Net.Http.StringContent]::new('')).GetAwaiter().GetResult()
        [void]$renew.EnsureSuccessStatusCode()
        [void]$phone.DefaultRequestHeaders.Remove('X-Spot-Ticket')
        Assert-Spot (!((Invoke-SpotPanel 'status').code)) 'refresh code consumed'
        Assert-Spot ($phone.GetStringAsync('ready').GetAwaiter().GetResult() -eq 'ok') 'phone still registered'
        Test-SpotState
        Write-Host 'PASS existing phone QR refresh without changing backup or credentials'
    }
    Invoke-SpotProgram $exe '--setup-check' 10
    Invoke-SpotProgram $exe '--login'
    Wait-SpotPanel
    Stop-SpotReceiver
    Invoke-SpotProgram $exe '--setup-check'
    if ($OldSetup) { Invoke-SpotProgram $initial '/S' 11 }
    Write-Host 'PASS running receiver detection, duplicate invocation and graceful shutdown'

    Assert-Spot ((Get-SpotLogin) -eq $login) 'verified login command'
    Start-Process -FilePath $exe -ArgumentList '--login'
    Wait-SpotPanel
    Test-SpotState
    Invoke-SpotPanel 'manual'
    Assert-Spot (!(Get-SpotLogin)) 'startup disabled'
    Invoke-SpotPanel 'startup'
    Assert-Spot ((Get-SpotLogin) -eq $login) 'startup enabled'
    Stop-SpotReceiver
    Write-Host 'PASS simulated Windows login and user startup toggles'
    Remove-SpotInstall
    Test-SpotState
    Invoke-SpotProgram $Setup '/S'
    Assert-Spot (!(Get-SpotLogin)) 'reinstallation default startup off'
    Start-Process -FilePath $exe -ArgumentList '--login'
    Wait-SpotPanel
    Assert-Spot ($phone.GetStringAsync('ready').GetAwaiter().GetResult() -eq 'ok') 'reinstall with original phone'
    Stop-SpotReceiver
    $phone.Dispose()
    Test-SpotState
    Remove-SpotInstall
    Test-SpotState
    Write-Host 'PASS uninstall, reinstall and preserved photo and connection'
} finally {
    Show-SpotEvents
}
