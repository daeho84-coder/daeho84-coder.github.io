#requires -Version 7.4
# Exercise the actual NSIS pages on a disposable hosted Windows runner.
# No clicks are sent to any window outside this one exact setup process.
param(
    [Parameter(Mandatory)][string]$Setup,
    [Parameter(Mandatory)][ValidatePattern('^[0-9a-fA-F]{64}$')][string]$SetupHash,
    [switch]$InternetOrigin,
    [ValidatePattern('^https://daeho84-coder\.github\.io/gallery/[A-Za-z0-9._/-]+\.exe$')]
    [string]$DownloadUrl = 'https://daeho84-coder.github.io/gallery/SPOT-Connect-Setup.exe'
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if (!$IsWindows -or $env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted') {
    throw 'Requires a disposable GitHub-hosted Windows runner'
}
$Setup = (Resolve-Path -LiteralPath $Setup).Path
if ((Get-FileHash -LiteralPath $Setup).Hash -ne $SetupHash) { throw 'Unexpected installer' }
$install = Join-Path $env:LOCALAPPDATA 'Programs\SPOT Connect'
$uninstallKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\SPOTConnect'
if ((Test-Path -LiteralPath $install) -or (Test-Path -LiteralPath $uninstallKey)) {
    throw 'Needs a clean installation directory'
}
if ($InternetOrigin) {
    $probe = Join-Path $env:RUNNER_TEMP ("spot-qa-" + [Guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($probe)
    $copy = Join-Path $probe ([IO.Path]::GetFileName($DownloadUrl))
    Copy-Item -LiteralPath $Setup -Destination $copy
    $stream = $copy + ':Zone.Identifier'
    $zone = @('[ZoneTransfer]', 'ZoneId=3', 'ReferrerUrl=https://daeho84-coder.github.io/gallery/', ('HostUrl=' + $DownloadUrl), '') -join [Environment]::NewLine
    [IO.File]::WriteAllText($stream, $zone, [Text.Encoding]::ASCII)
    if ([IO.File]::ReadAllText($stream) -ne $zone -or (Get-FileHash -LiteralPath $copy).Hash -ne $SetupHash) {
        throw 'Could not verify Internet-zone fixture'
    }
    $Setup = $copy
    Write-Host "Testing staged copy with Internet-zone marker and origin $DownloadUrl"
}

Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
public static class SpotSetupWindow {
    delegate bool Visit(IntPtr h, IntPtr arg);
    [DllImport("user32.dll")] static extern bool EnumWindows(Visit visitor, IntPtr arg);
    [DllImport("user32.dll")] static extern bool EnumChildWindows(IntPtr parent, Visit visitor, IntPtr arg);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] static extern bool IsWindowEnabled(IntPtr h);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint id);
    [DllImport("user32.dll")] static extern IntPtr GetDlgItem(IntPtr h, int id);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern int GetClassName(IntPtr h, StringBuilder name, int n);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern int GetWindowText(IntPtr h, StringBuilder name, int n);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern IntPtr SendMessageTimeout(IntPtr h, uint m, IntPtr w, StringBuilder l, uint flags, uint timeout, out IntPtr value);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern bool PostMessage(IntPtr h, uint m, IntPtr w, IntPtr l);
    static bool Own(IntPtr h, int pid) {
        GetWindowThreadProcessId(h, out var id);
        return id == pid && IsWindowVisible(h);
    }
    static string Class(IntPtr h) {
        var b = new StringBuilder(80);
        GetClassName(h,b,b.Capacity);
        return b.ToString();
    }
    static string Text(IntPtr h) {
        var b = new StringBuilder(512);
        SendMessageTimeout(h, 13, (IntPtr)b.Capacity, b, 2, 300, out _);
        return b.ToString();
    }
    public static readonly HashSet<string> VisibleSecurityProcesses = new HashSet<string>();
    public static Task<Process> Launch(string file) {
        var task = new TaskCompletionSource<Process>();
        var thread = new Thread(() => {
            try {
                var process = Process.Start(new ProcessStartInfo(file) { UseShellExecute = true, Verb = "open" });
                if (process == null) throw new InvalidOperationException("No installer process returned by Windows");
                task.SetResult(process);
            } catch (Exception ex) { task.SetException(ex); }
        });
        thread.SetApartmentState(ApartmentState.STA);
        thread.IsBackground = true;
        thread.Start();
        return task.Task;
    }
    public static IntPtr Find(int pid) {
        IntPtr result = IntPtr.Zero;
        EnumWindows((h,unused) => {
            if (!IsWindowVisible(h)) return true;
            GetWindowThreadProcessId(h, out var owner);
            if (owner == pid) {
                if (Class(h) == "#32770" && Text(h).Contains("SPOT Connect 설치") && GetDlgItem(h,1) != IntPtr.Zero)
                    result = h;
            } else {
                try {
                    using var p = Process.GetProcessById((int)owner);
                    var n = p.ProcessName.ToLowerInvariant();
                    var caption = new StringBuilder(130);
                    GetWindowText(h, caption, caption.Capacity);
                    var title = caption.ToString();
                    if (n=="smartscreen" || n=="consent" || n=="securityhealthhost" || n=="firewallcontrolpanel" ||
                        title.Contains("SmartScreen") || title.Contains("Security Warning") || title.Contains("Windows protected") ||
                        title.Contains("보안 경고") || title.Contains("Windows의 PC 보호")) {
                        title=System.Text.RegularExpressions.Regex.Replace(title,@"[^\w .()-]"," ");
                        VisibleSecurityProcesses.Add(n+" ("+title+")");
                    }
                } catch { }
            }
            return true;
        },IntPtr.Zero);
        return result;
    }
    public static IntPtr Child(IntPtr page, int pid, string label) {
        IntPtr result = IntPtr.Zero;
        EnumChildWindows(page,(h,unused) => {
            if (Own(h,pid) && Text(h).Contains(label)) result=h;
            return result==IntPtr.Zero;
        },IntPtr.Zero);
        return result;
    }
    public static IntPtr Next(IntPtr page) { return GetDlgItem(page,1); }
    public static int State(IntPtr checkbox) {
        if (SendMessageTimeout(checkbox,0xF0,IntPtr.Zero,null,2,300,out var state)==IntPtr.Zero)
            return -1;
        return state.ToInt32();
    }
    public static string Click(IntPtr button, int pid) {
        if (!Own(button,pid) || !IsWindowEnabled(button) || Class(button)!="Button")
            throw new InvalidOperationException("Expected setup button unavailable");
        string text = Text(button);
        if (!PostMessage(button,0xF5,IntPtr.Zero,IntPtr.Zero)) throw new InvalidOperationException("Cannot use setup button");
        return text;
    }
}
'@

$pending = [SpotSetupWindow]::Launch($Setup)
$setupProcess = $null
$step = 'ShellExecute'
$timer = [Diagnostics.Stopwatch]::StartNew()
try {
    while ($timer.Elapsed.TotalSeconds -lt 60) {
        Start-Sleep -Milliseconds 250
        if ($null -eq $setupProcess) {
            [void][SpotSetupWindow]::Find(-1)
            if ($InternetOrigin -and !$pending.IsCompleted -and [SpotSetupWindow]::VisibleSecurityProcesses.Count -gt 0) {
                Write-Host "::warning::Observed a security prompt before first install. Installation paused. No security prompt was accepted."
                $step='Security prompt observed before installation'
                return
            }
            if (!$pending.IsCompleted) { continue }
            $setupProcess = $pending.GetAwaiter().GetResult()
            $id = $setupProcess.Id
            $step = 'Welcome'
            Write-Host "PASS ShellExecute started installer PID $id"
        }
        if ($setupProcess.HasExited) { break }
        $dialog = [SpotSetupWindow]::Find($id)
        if ($dialog -eq [IntPtr]::Zero) { continue }
        if ($step -eq 'Welcome' -and [SpotSetupWindow]::Child($dialog, $id, '기존 연결, 저장 위치') -ne [IntPtr]::Zero) {
            $button = [SpotSetupWindow]::Click([SpotSetupWindow]::Next($dialog), $id)
            Write-Host "PASS Korean setup welcome page and action $button"
            $step = 'Install'
        } elseif ($step -eq 'Install') {
            $box = [SpotSetupWindow]::Child($dialog, $id, 'SPOT Connect 열기')
            if ($box -eq [IntPtr]::Zero) { continue }
            if ([SpotSetupWindow]::State($box) -ne 1) { throw 'Launch checkbox not selected by default' }
            # Leave opening the browser off so this test can precede the receiver tests.
            [void][SpotSetupWindow]::Click($box, $id)
            $step = 'Finish'
        } elseif ($step -eq 'Finish' -and [SpotSetupWindow]::State($box) -eq 0) {
            $button = [SpotSetupWindow]::Click([SpotSetupWindow]::Next($dialog), $id)
            Write-Host "PASS Korean setup finish, default launch option and action $button"
            $step = 'Done'
        }
    }
    if ($step -ne 'Done' -or !$setupProcess.HasExited -or $setupProcess.ExitCode -ne 0) {
        throw "Installer UI test could not complete at $step. Session interactive: $([Environment]::UserInteractive)"
    }
    if (!(Test-Path -LiteralPath (Join-Path $install 'SPOTConnect.exe'))) { throw 'Application missing' }
    Write-Host "PASS GUI installation using the staged installer. Simulated Internet origin: $InternetOrigin"
} finally {
    $observed = [SpotSetupWindow]::VisibleSecurityProcesses
    Write-Host "Step $step, visible security windows in current session: $($observed.Count) $($observed -join ', ')"
    Write-Host 'No security dialogs were clicked. Browser download, secure desktop, reboot and consumer SmartScreen behavior remain unverified.'
}
# Repeated launches from the real shortcuts. Observe, never acknowledge, security dialogs.
function Watch-UI([int]$ticks) {
    for ($j=0; $j -lt $ticks; $j++) {
        [void][SpotSetupWindow]::Find(-1)
        Start-Sleep -Milliseconds 150
    }
}
$profilePath = Join-Path $env:LOCALAPPDATA 'SPOT-Gallery-Connect'
$api = 'http://127.0.0.1:39246'
function Wait-Receiver {
    $deadline = [datetime]::UtcNow.AddSeconds(25)
    do {
        Watch-UI 1
        try {
            $script:auth = @{'X-Panel'=[IO.File]::ReadAllText((Join-Path $profilePath 'panel.key'));Origin=$api}
            $s = Invoke-RestMethod -Uri "$api/status" -Headers $script:auth -NoProxy -TimeoutSec 2
            if ($s.version -eq '0.34.0') { return $s }
        } catch {}
    } while ([datetime]::UtcNow -lt $deadline)
    throw "Receiver failed. Observed security prompts: $([SpotSetupWindow]::VisibleSecurityProcesses -join ',')"
}
function Post-Panel([string]$action) {
    Invoke-WebRequest -Uri "$api/$action" -Method POST -Headers $script:auth -NoProxy -TimeoutSec 4 | Out-Null
}
function Close-Panel {
    Post-Panel 'exit'
    Watch-UI 12
    if (Get-Process SPOTConnect -ErrorAction SilentlyContinue) {throw 'process still running'}
}
if (!$InternetOrigin) {
    $exe = Join-Path $install 'SPOTConnect.exe'
    [SpotSetupWindow]::VisibleSecurityProcesses.Clear()
    Start-Process -FilePath $exe -ArgumentList '--welcome'
    $s=Wait-Receiver
    Watch-UI 15
    if (!$s.update.auto -or $s.startup -or $s.registered) {throw "Incorrect defaults"}
    if ($s.online -and (!$s.code -or !$s.running)){throw "First run QR missing"}
    Write-Host "PASS first welcome, QR generated=$([bool]$s.code), visible security prompts=$([SpotSetupWindow]::VisibleSecurityProcesses.Count)"
    Post-Panel 'update-off'
    Close-Panel
    foreach ($shortcut in @('DesktopDirectory','Programs')) {
        [SpotSetupWindow]::VisibleSecurityProcesses.Clear()
        $lnk = Join-Path ([Environment]::GetFolderPath($shortcut)) 'SPOT Connect.lnk'
        $p=[SpotSetupWindow]::Launch($lnk)
        $s=Wait-Receiver
        Watch-UI 12
        if ($s.update.auto) {throw 'Update opt-out lost'}
        Write-Host "PASS shortcut $shortcut, visible security prompts=$([SpotSetupWindow]::VisibleSecurityProcesses.Count) $([SpotSetupWindow]::VisibleSecurityProcesses -join ', ')"
        if ($shortcut -eq 'Programs') {Post-Panel 'startup'}
        Close-Panel
    }
    # Disposable stand-in for an already paired phone. No user data is loaded.
    $keypath=Join-Path $profilePath 'phone.sha256'
    [IO.File]::WriteAllText($keypath,[Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(32)).ToLowerInvariant())
    $run=(Get-Item 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run').GetValue('SPOT Gallery Connect')
    if ($run -ne ('"'+$exe+'" --login')) {throw 'wrong login registration'}
    [SpotSetupWindow]::VisibleSecurityProcesses.Clear()
    Start-Process -FilePath $exe -ArgumentList '--login'
    $s=Wait-Receiver
    Watch-UI 15
    if (!$s.startup -or !$s.running -or !$s.registered) {throw 'Login failed'}
    Write-Host "PASS simulated sign-in, visible security prompts=$([SpotSetupWindow]::VisibleSecurityProcesses.Count) $([SpotSetupWindow]::VisibleSecurityProcesses -join ', ')"
    Close-Panel
}

$u = (Get-ItemPropertyValue -LiteralPath $uninstallKey -Name UninstallString).Trim('"')
if ($u -ne (Join-Path $install 'Uninstall.exe')) { throw 'Unexpected uninstall entry' }
$p = Start-Process -FilePath $u -ArgumentList '/S' -PassThru
if (!$p.WaitForExit(30000) -or $p.ExitCode -ne 0) { throw 'Uninstaller did not finish' }
for ($i=0; $i -lt 120; $i++) {
    if (!(Test-Path -LiteralPath $install) -and !(Test-Path -LiteralPath $uninstallKey)) { break }
    Start-Sleep -Milliseconds 250
}
if ((Test-Path -LiteralPath $install) -or (Test-Path -LiteralPath $uninstallKey)) { throw 'Setup cleanup incomplete' }
