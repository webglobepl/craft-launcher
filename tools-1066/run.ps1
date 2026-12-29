param([string]$Scenario)
$ErrorActionPreference = 'Stop'
$root = 'C:\m1066'
$old = "$root\old.msi"; $new = "$root\new.msi"
$pol = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Installer'
New-Item $pol -Force | Out-Null
Write-Host "EnableLUA:" (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System').EnableLUA
$p = Start-Process msiexec -ArgumentList "/i `"$old`" /qn /norestart ALLUSERS=1 /l*v $root\old.log" -Wait -PassThru
if ($p.ExitCode -ne 0) { Get-Content "$root\old.log" -Tail 40; throw "old install: $($p.ExitCode)" }
function Shared { @(Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall' | Get-ItemProperty | Where-Object { $_.DisplayName -like 'GridCraft*' }) }
$shared = Shared
if ($shared.Count -ne 1) { throw "expected one shared copy" }
$sharedDir = 'C:\Program Files\ArtCraft\GridCraft'
$sharedExe = Get-ChildItem $sharedDir -Filter *.exe -Recurse | Select-Object -First 1
Write-Host "shared copy: $($shared[0].DisplayVersion) $($sharedExe.FullName)"

$password = 'Aa1!' + [guid]::NewGuid().ToString('N').Substring(0, 16)
$secure = ConvertTo-SecureString $password -AsPlainText -Force
New-LocalUser std1066 -Password $secure | Out-Null
Add-LocalGroupMember -SID S-1-5-32-545 -Member std1066
if (Get-LocalGroupMember -SID S-1-5-32-544 | Where-Object Name -like '*std1066') { throw 'test account is an administrator' }
$cred = [pscredential]::new("$env:COMPUTERNAME\std1066", $secure)

if ($Scenario -in 'success', 'removal-restart', 'removal-failure', 'install-restart') {
    Set-ItemProperty $pol AlwaysInstallElevated 1 -Type DWord
}
if ($Scenario -eq 'policy-block') { Set-ItemProperty $pol DisableUserInstalls 1 -Type DWord; Set-ItemProperty $pol DisableMSI 2 -Type DWord }
if ($Scenario -eq 'refusal') { Set-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' ConsentPromptBehaviorUser 0 -Type DWord }
if ($Scenario -eq 'install-restart') {
    $wi = New-Object -ComObject WindowsInstaller.Installer
    $db = $wi.OpenDatabase($new, 1)
    $v = $db.OpenView("INSERT INTO ``InstallExecuteSequence`` (``Action``, ``Sequence``) VALUES ('ScheduleReboot', 6590)")
    $v.Execute(); $v.Close(); $db.Commit()
    [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($v)
    [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($db)
    [GC]::Collect(); [GC]::WaitForPendingFinalizers()
}
if ($Scenario -eq 'removal-failure') {
    Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Installer\UserData\S-1-5-18\Products' | ForEach-Object {
        $i = Get-ItemProperty "$($_.PSPath)\InstallProperties" -ErrorAction SilentlyContinue
        if ($i.DisplayName -like 'GridCraft*') { Remove-Item $i.LocalPackage -Force; Write-Host "removed cached package" }
    }
    Remove-Item $old -Force
}
$lock = $null
if ($Scenario -eq 'removal-restart') { $lock = [IO.File]::Open($sharedExe.FullName, 'Open', 'Read', 'Read') }

@"
@echo off
set USERPROFILE=C:\Users\std1066
set HOMEPATH=\Users\std1066
set USERNAME=std1066
set APPDATA=C:\Users\std1066\AppData\Roaming
set LOCALAPPDATA=C:\Users\std1066\AppData\Local
set TEMP=C:\Users\std1066\AppData\Local\Temp
set TMP=C:\Users\std1066\AppData\Local\Temp
:wait
if not exist $root\go.flag (ping -n 2 127.0.0.1 >nul & goto wait)
set M_NEW=$new
set M_SHA=$((Get-FileHash $new).Hash)
set M_VERSION=0.20.0
set M_PREVIOUS=0.19.1
whoami /groups | findstr /c:"S-1-5-32-544" && echo ADMIN-MEMBER
whoami
echo LOCALAPPDATA=%LOCALAPPDATA%
$root\t.exe --ignored --exact install::msi_migration::tests::real_windows_migration --nocapture
"@ | Set-Content "$root\go.cmd" -Encoding ascii
$p = Start-Process cmd.exe -ArgumentList "/c $root\go.cmd > $root\out\out.txt 2>&1" -Credential $cred -LoadUserProfile -WorkingDirectory $root -PassThru
$sid = (Get-LocalUser std1066).SID.Value
for ($i = 0; $i -lt 60 -and -not (Test-Path "Registry::HKEY_USERS\$sid\Software"); $i++) { Start-Sleep 1 }
if ($Scenario -in 'success', 'removal-restart', 'removal-failure', 'install-restart') {
    reg add "HKU\$sid\Software\Policies\Microsoft\Windows\Installer" /v AlwaysInstallElevated /t REG_DWORD /d 1 /f
}
New-Item "$root\go.flag" -ItemType File | Out-Null
if (-not $p.WaitForExit(240000)) { Get-Content "$root\out\out.txt"; Get-Process msiexec, consent -ErrorAction SilentlyContinue | Format-Table; throw 'timed out' }
$out = Get-Content "$root\out\out.txt" -Raw
Write-Host $out
if ($lock) { $lock.Dispose() }
$userExe = Test-Path 'C:\Users\std1066\AppData\Local\Programs\ArtCraft\GridCraft\*.exe'
$sharedLeft = (Shared).Count
$sharedFile = Test-Path $sharedExe.FullName
Write-Host "INDEPENDENT: user exe=$userExe, shared registrations=$sharedLeft, shared exe=$sharedFile"
$want = @{
    'success'         = @('RESULT: Ok\(\(\)\)', $true, 0)
    'refusal'         = @('RESULT: Err.*Both copies are installed now', $true, 1)
    'policy-block'    = @('RESULT: Err.*nothing was removed', $false, 1)
    'removal-failure' = @('RESULT: Err.*Both copies are installed now', $true, 1)
    'removal-restart' = @('RESULT: Err.*3010.*not yet verified', $true, $null)
    'install-restart' = @('RESULT: Err.*3010.*did not request removal', $true, 1)
}[$Scenario]
if ($out -match 'ADMIN-MEMBER') { throw 'ran as an administrator' }
if ($out -notmatch $want[0]) { throw "unexpected result for $Scenario" }
if ($userExe -ne $want[1]) { throw "user copy: $userExe" }
if ($null -ne $want[2] -and $sharedLeft -ne $want[2]) { throw "shared copies: $sharedLeft" }
if ($want[2] -eq 1 -and -not $sharedFile) { throw 'the shared program is gone' }
Write-Host "PASS $Scenario"
