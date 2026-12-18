<#
.SYNOPSIS
  지점 출입기록 폴더를 Tailscale로 연결한 본사 NAS에 10분마다 복사한다. Windows 10 이상, PowerShell 5.1 필요.
.DESCRIPTION
  인트라넷 전송 프로그램과 별개로 동작하는 백업 경로다. 전송 프로그램이 멈춰도 원본 파일이 NAS에 남는다.
  설치: site_backup_install.bat를 더블클릭한다. Tailscale 설치·연결, NAS 접속 시험, 예약 작업 등록을 한 번에 한다.
  실행: 예약 작업이 SYSTEM으로 매개변수 없이 실행한다. 지점 폴더의 파일을 NAS 폴더로 복사하며 NAS에서 지우지 않는다.
  제거: site_backup_uninstall.bat. 예약 작업과 설치 폴더(NAS 비밀번호 포함)를 지운다.
  저장소가 공개이므로 NAS 주소·계정·Tailscale 키는 코드에 두지 않고 설치할 때 받는다. 인증 키는 저장하지 않는다.
  -ConfigDir은 시험 전용이다. PS1은 UTF-8 BOM을 유지한다.
#>
[CmdletBinding()]
param(
    [switch]$Install,
    [switch]$Uninstall,
    [string]$ConfigDir = ""
)

$ErrorActionPreference = "Stop"
$taskName = "EMAXSOL 지점 백업 복사"
$installDir = [IO.Path]::Combine($env:ProgramFiles, "EMAXSOL\site_backup")
$agentConfig = [IO.Path]::Combine($env:ProgramFiles, "EMAXSOL\site_attendance\site_attendance_agent.config")
$tailscaleExe = [IO.Path]::Combine($env:ProgramFiles, "Tailscale\tailscale.exe")
$utf8 = New-Object Text.UTF8Encoding($true)
# 백업 비밀번호를 이 프로그램 밖의 DPAPI 데이터와 구분한다.
$entropy = [Text.Encoding]::UTF8.GetBytes("EMAXSOL site_backup")

function Write-BackupLog([string]$message) {
    $line = "{0:yyyy-MM-dd HH:mm:ss} {1}" -f (Get-Date), $message
    Write-Host $line
    if (-not $script:logPath) { return }
    try {
        $length = 0
        if ([IO.File]::Exists($script:logPath)) { $length = (New-Object IO.FileInfo($script:logPath)).Length }
        if ($length -gt 1MB) {
            [IO.File]::Delete($script:logPath + ".1")
            [IO.File]::Move($script:logPath, $script:logPath + ".1")
        }
        [IO.File]::AppendAllText($script:logPath, $line + "`r`n", $utf8)
    } catch { Write-Warning "로그를 쓸 수 없습니다: $($script:logPath)" }
}
function Protect-Secret([string]$value) {
    Add-Type -AssemblyName System.Security
    $bytes = [Security.Cryptography.ProtectedData]::Protect([Text.Encoding]::UTF8.GetBytes($value), $entropy,
        [Security.Cryptography.DataProtectionScope]::LocalMachine)
    return [Convert]::ToBase64String($bytes)
}
function Unprotect-Secret([string]$value) {
    Add-Type -AssemblyName System.Security
    $bytes = [Security.Cryptography.ProtectedData]::Unprotect([Convert]::FromBase64String($value), $entropy,
        [Security.Cryptography.DataProtectionScope]::LocalMachine)
    return [Text.Encoding]::UTF8.GetString($bytes)
}
# 설치 폴더는 SYSTEM과 관리자만 읽게 한다. 비밀번호는 이 PC에서만 풀리게 암호화하지만 파일 접근도 막는다.
function Protect-Folder([string]$path) {
    $acl = New-Object Security.AccessControl.DirectorySecurity
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($sidText in @("S-1-5-18", "S-1-5-32-544")) {
        $sid = New-Object Security.Principal.SecurityIdentifier($sidText)
        $rule = New-Object Security.AccessControl.FileSystemAccessRule($sid, "FullControl", "ContainerInherit,ObjectInherit", "None", "Allow")
        [void]$acl.AddAccessRule($rule)
    }
    [IO.Directory]::SetAccessControl($path, $acl)
}
# \\서버\공유\하위폴더에서 접속 단위인 \\서버\공유를 꺼낸다.
function Get-ShareRoot([string]$unc) {
    if ($unc -notmatch '^\\\\([^\\/]+)\\([^\\/]+)') { throw "NAS 폴더는 \\서버\공유\폴더 형식이어야 합니다: $unc" }
    return "\\" + $Matches[1] + "\" + $Matches[2]
}
function Add-NetType {
    if ("EmaxsolBackupNet" -as [type]) { return }
    Add-Type @"
using System;
using System.Runtime.InteropServices;
public static class EmaxsolBackupNet {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public class NetResource {
        public int Scope; public int Type; public int DisplayType; public int Usage;
        public string LocalName; public string RemoteName; public string Comment; public string Provider;
    }
    [DllImport("mpr.dll", CharSet = CharSet.Unicode)]
    public static extern int WNetAddConnection2(NetResource resource, string password, string user, int flags);
    [DllImport("mpr.dll", CharSet = CharSet.Unicode)]
    public static extern int WNetCancelConnection2(string name, int flags, bool force);
}
"@
}
# net use 명령은 비밀번호가 명령줄에 남으므로 Windows API로 직접 연결한다.
function Connect-Share([string]$root, [string]$user, [string]$password) {
    Add-NetType
    $resource = New-Object EmaxsolBackupNet+NetResource
    $resource.Type = 1
    $resource.RemoteName = $root
    $code = [EmaxsolBackupNet]::WNetAddConnection2($resource, $password, $user, 0)
    if ($code -eq 1219) {
        # 같은 NAS에 다른 계정으로 연결돼 있으면 끊고 다시 연결한다.
        [void][EmaxsolBackupNet]::WNetCancelConnection2($root, 0, $true)
        $code = [EmaxsolBackupNet]::WNetAddConnection2($resource, $password, $user, 0)
    }
    if ($code -eq 0) { return }
    $reason = (New-Object ComponentModel.Win32Exception($code)).Message
    if ($code -in @(53, 67, 1231, 1232)) {
        throw "NAS에 연결할 수 없습니다($($code): $reason). Tailscale 연결과 본사 통로 PC가 켜져 있는지 확인하세요."
    }
    if ($code -in @(86, 1326)) { throw "NAS 계정 또는 비밀번호가 틀렸습니다($code)." }
    throw "NAS 연결 실패($($code): $reason)"
}
function Disconnect-Share([string]$root) {
    Add-NetType
    [void][EmaxsolBackupNet]::WNetCancelConnection2($root, 0, $true)
}
function Get-ClipboardText {
    try {
        Add-Type -AssemblyName System.Windows.Forms
        return [Windows.Forms.Clipboard]::GetText()
    } catch { return "" }
}
# 전송 프로그램의 Read-Token과 같은 방식이다. Read-Host -AsSecureString은 Ctrl+V를 글자 1개로 받는다.
function Read-Secret([string]$label, [int]$minLength, [switch]$KeepSpaces) {
    Write-Host "[$label] 입력 후 Enter를 누르세요(붙여 넣기: Ctrl+V 또는 마우스 오른쪽 클릭). 글자 수만큼 *가 표시됩니다."
    try { [void][Console]::KeyAvailable }
    catch {
        $secure = Read-Host $label -AsSecureString
        $pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
        try { $value = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer) }
        finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer) }
        if (-not $KeepSpaces) { $value = $value.Trim() }
        if ($value.Length -lt $minLength) { throw "[$label] 너무 짧습니다. 설치를 중단합니다." }
        return $value
    }
    $drop = '[\s\p{C}]'
    if ($KeepSpaces) { $drop = '[\r\n\p{C}]' }
    while ($true) {
        $value = ""
        while ($true) {
            $key = [Console]::ReadKey($true)
            if ($key.Key -eq [ConsoleKey]::Enter) { break }
            if ($key.Key -eq [ConsoleKey]::Backspace) {
                if ($value.Length) {
                    $value = $value.Substring(0, $value.Length - 1)
                    [Console]::Write("`b `b")
                }
                continue
            }
            $text = [string]$key.KeyChar
            if ([int]$key.KeyChar -eq 22) { $text = [string](Get-ClipboardText) }
            $text = $text -replace $drop, ''
            $value += $text
            [Console]::Write("*" * $text.Length)
        }
        [Console]::WriteLine()
        if ($value.Length -ge $minLength) {
            Write-Host "$($value.Length)글자를 입력했습니다."
            return $value
        }
        Write-Host "너무 짧습니다($($value.Length)글자). 다시 입력하세요. 취소하려면 Ctrl+C를 누르세요."
    }
}
function Get-TailscaleState {
    if (-not [IO.File]::Exists($tailscaleExe)) { return "" }
    $json = & $tailscaleExe status --json 2>$null | Out-String
    try { return [string](ConvertFrom-Json $json).BackendState } catch { return "" }
}
function Install-Tailscale {
    $arch = @{ "AMD64" = "amd64"; "ARM64" = "arm64"; "x86" = "x86" }[$env:PROCESSOR_ARCHITECTURE]
    if (-not $arch) { throw "지원하지 않는 CPU입니다: $env:PROCESSOR_ARCHITECTURE" }
    $msi = [IO.Path]::Combine([IO.Path]::GetTempPath(), "tailscale-setup-" + [guid]::NewGuid().ToString("N") + ".msi")
    try {
        Write-Host "Tailscale을 내려받는 중입니다..."
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        (New-Object Net.WebClient).DownloadFile("https://pkgs.tailscale.com/stable/tailscale-setup-latest-$arch.msi", $msi)
        # 받은 설치 파일이 Tailscale의 서명을 가진 경우에만 실행한다.
        $signature = Get-AuthenticodeSignature $msi
        if ($signature.Status -ne "Valid" -or $signature.SignerCertificate.Subject -notmatch 'O="?Tailscale Inc') {
            throw "Tailscale 설치 파일의 서명을 확인하지 못했습니다. 설치를 중단합니다."
        }
        Write-Host "Tailscale을 설치하는 중입니다..."
        $process = Start-Process msiexec.exe -ArgumentList @("/i", "`"$msi`"", "/qn", "/norestart") -Wait -PassThru
        if ($process.ExitCode -notin @(0, 3010)) { throw "Tailscale 설치 실패(msiexec $($process.ExitCode))" }
    } finally { [IO.File]::Delete($msi) }
    for ($i = 0; $i -lt 30; $i++) {
        $service = Get-Service Tailscale -ErrorAction SilentlyContinue
        if ($service -and $service.Status -eq "Running") { return }
        Start-Sleep -Seconds 2
    }
    throw "Tailscale 서비스가 시작되지 않았습니다. PC를 다시 시작한 뒤 설치하세요."
}
function Connect-Tailscale {
    if (-not [IO.File]::Exists($tailscaleExe)) { Install-Tailscale }
    if ((Get-TailscaleState) -eq "Running") {
        Write-Host "이미 Tailscale에 연결되어 있습니다."
    } else {
        Write-Host "관리자가 발급한 Tailscale 인증 키가 필요합니다(tskey-auth-로 시작)."
        $key = Read-Secret "Tailscale 인증 키" 20
        if (-not $key.StartsWith("tskey-")) { Write-Warning "tskey-로 시작하지 않습니다. 잘못 복사했다면 Ctrl+C로 중단하세요." }
        # --unattended: 아무도 로그인하지 않아도 연결을 유지한다. 키는 화면·로그·파일에 남기지 않는다.
        & $tailscaleExe up "--auth-key=$key" --unattended --accept-routes --reset --timeout=90s 2>&1 |
            ForEach-Object { if ("$_" -notmatch 'tskey-') { Write-Host $_ } }
        $key = $null
        if ($LASTEXITCODE -ne 0) { throw "Tailscale 연결 실패. 인증 키가 만료되었거나 이미 사용되었는지 관리자에게 확인하세요." }
    }
    # 이미 연결돼 있던 PC도 백업에 필요한 설정은 맞춘다.
    & $tailscaleExe set --accept-routes=true --unattended=true
    if ($LASTEXITCODE -ne 0) { Write-Warning "Tailscale 설정(경로 받기, 무인 실행)을 확인하지 못했습니다." }
}
function Register-BackupTask([string]$scriptPath) {
    $exe = [IO.Path]::Combine($PSHOME, "powershell.exe")
    $arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $scriptPath + '"'
    $action = New-ScheduledTaskAction -Execute $exe -Argument $arguments
    $trigger = New-ScheduledTaskTrigger -Once -At ((Get-Date).AddMinutes(10)) -RepetitionInterval (New-TimeSpan -Minutes 10)
    $settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Hours 1)
    [void](Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Settings $settings -User "SYSTEM" -RunLevel Highest -Force)
}
function Read-AgentWatchDir {
    # 전송 프로그램을 설치한 PC면 같은 출입기록 폴더를 기본값으로 보여 준다.
    try {
        foreach ($line in [IO.File]::ReadAllLines($agentConfig, $utf8)) {
            $parts = $line.Split([char]9)
            if ($parts.Length -eq 2 -and [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($parts[0])) -eq "WatchDir") {
                return [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($parts[1]))
            }
        }
    } catch { }
    return ""
}
function Test-SourceFolder([string]$path) {
    if (-not $path -or -not [IO.Path]::IsPathRooted($path)) { throw "출입기록 폴더는 전체 경로로 입력하세요: $path" }
    $full = [IO.Path]::GetFullPath($path).TrimEnd("\")
    if ($full.Length -le 2) { throw "드라이브 전체(예: C:\)는 백업할 수 없습니다. 출입기록 폴더를 지정하세요." }
    if (-not [IO.Directory]::Exists($full)) { throw "출입기록 폴더가 없습니다: $full" }
    return $full
}
function Invoke-Backup($config) {
    $source = Test-SourceFolder $config.Source
    $destination = $config.Destination.TrimEnd("\")
    $root = $null
    if ($config.User) {
        $root = Get-ShareRoot $destination
        Connect-Share $root $config.User (Unprotect-Secret $config.Password)
    }
    try {
        [void][IO.Directory]::CreateDirectory($destination)
        # /E 하위 폴더 포함, /COPY:DT 내용·시간만(NAS에 Windows 권한을 옮기지 않음), /FFT NAS의 2초 단위 시간 허용.
        # /MIR·/PURGE를 쓰지 않으므로 지점에서 지운 파일도 NAS에는 남는다.
        $log = [IO.Path]::Combine($script:dataDir, "site_backup_robocopy.log")
        & robocopy.exe $source $destination /E /COPY:DT /DCOPY:T /FFT /XJ /R:2 /W:10 /NP "/UNILOG:$log" | Out-Null
        $code = $LASTEXITCODE
    } finally {
        if ($root) { Disconnect-Share $root }
    }
    # robocopy는 0~7이 성공(1: 복사함, 2·3: 추가 파일 있음), 8 이상이 실패다.
    if ($code -ge 8) { throw "복사 실패(robocopy $code). 자세한 내용: site_backup_robocopy.log" }
    return $code
}

# 지점 폴더는 NAS에 미리 만들어 둔 것 중에서만 고른다. 경로를 직접 입력하면 오타로 다른 지점과 섞일 수 있다.
function Get-BranchFolders([string]$base) {
    if (-not [IO.Directory]::Exists($base)) { throw "NAS에서 지점별 폴더 위치를 찾을 수 없습니다: $base" }
    $names = @([IO.Directory]::GetDirectories($base) | ForEach-Object { New-Object IO.DirectoryInfo($_) } |
        Where-Object { -not ($_.Attributes -band [IO.FileAttributes]::Hidden) -and -not $_.Name.StartsWith(".") } |
        ForEach-Object { $_.Name } | Sort-Object)
    if (-not $names.Count) { throw "지점 폴더가 없습니다. NAS에 지점 폴더를 먼저 만드세요: $base" }
    return ,$names
}
function Select-Branch([string[]]$names, [scriptblock]$ask) {
    if (-not $ask) { $ask = { param($text) Read-Host $text } }
    $menu = for ($i = 0; $i -lt $names.Count; $i++) { "$($i + 1)) $($names[$i])" }
    Write-Host ($menu -join "  ")
    while ($true) {
        $answer = ([string](& $ask "이 PC의 지점 번호를 선택하세요")).Trim()
        $number = 0
        if ([int]::TryParse($answer, [ref]$number) -and $number -ge 1 -and $number -le $names.Count) {
            $name = $names[$number - 1]
            $confirm = ([string](& $ask "[$name] 폴더로 백업합니다. 맞습니까? (y/N)")).Trim()
            if ($confirm -eq "y" -or $confirm -eq "Y") { return $name }
            Write-Host "다시 선택하세요."
        } else { Write-Host "목록에 있는 번호를 입력하세요." }
    }
}

# 시험에서 함수만 불러 쓸 때(. .\site_backup.ps1)는 여기서 멈춘다.
if ($MyInvocation.InvocationName -eq ".") { return }

try {
    if ($PSVersionTable.PSVersion.Major -lt 5 -or [Environment]::OSVersion.Version.Major -lt 10) {
        throw "Windows 10 이상과 PowerShell 5.1이 필요합니다(Tailscale 요구 사항)."
    }
    $script:dataDir = $installDir
    if ($ConfigDir) { $script:dataDir = [IO.Path]::GetFullPath($ConfigDir) }
    $configPath = [IO.Path]::Combine($script:dataDir, "site_backup.config.json")
    $script:logPath = $null
    if ($Install -and $Uninstall) { throw "설치와 제거는 동시에 지정할 수 없습니다." }

    if ($Install -or $Uninstall) {
        $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
        if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw "관리자 권한으로 실행하세요." }
    }
    if ($Uninstall) {
        if (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) {
            Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
        }
        # NAS 비밀번호가 들어 있으므로 설치 폴더째 지운다. NAS에 복사된 파일은 그대로 둔다.
        if ([IO.Directory]::Exists($script:dataDir)) { [IO.Directory]::Delete($script:dataDir, $true) }
        Write-Host "백업 예약 작업과 설치 폴더를 지웠습니다. NAS에 복사된 파일은 남아 있습니다."
        if ([IO.File]::Exists($tailscaleExe)) {
            $answer = (Read-Host "이 PC의 Tailscale 연결도 끊을까요? 다른 용도로 쓰지 않으면 y (y/N)").Trim()
            if ($answer -eq "y" -or $answer -eq "Y") {
                & $tailscaleExe logout
                Write-Host "연결을 끊었습니다. Tailscale 프로그램은 [설정 → 앱]에서 제거하고, 관리 화면의 Machines에서도 이 PC를 지우세요."
            }
        }
        exit 0
    }

    if ($Install) {
        $here = Split-Path -Parent $MyInvocation.MyCommand.Path
        $default = Read-AgentWatchDir
        $prompt = "출입기록 폴더의 전체 경로를 입력하세요"
        if ($default) { $prompt += "(그대로 쓰려면 Enter) [$default]" }
        $answer = (Read-Host $prompt).Trim().Trim('"')
        if (-not $answer) { $answer = $default }
        $source = Test-SourceFolder $answer

        Connect-Tailscale

        # 회사 내부 주소라 코드에 두지 않는다. 다시 설치하면 이전 값을, 처음이면 배포 폴더의 site_backup_nas.txt를 기본값으로 쓴다.
        $defaultBase = ""
        if ([IO.File]::Exists($configPath)) {
            try { $defaultBase = [IO.Path]::GetDirectoryName((ConvertFrom-Json ([IO.File]::ReadAllText($configPath, $utf8))).Destination) } catch { }
        }
        $baseFile = [IO.Path]::Combine($here, "site_backup_nas.txt")
        if (-not $defaultBase -and [IO.File]::Exists($baseFile)) {
            $defaultBase = @([IO.File]::ReadAllLines($baseFile, $utf8) | Where-Object { $_.Trim() })[0]
            if ($defaultBase) { $defaultBase = $defaultBase.Trim() }
        }
        $prompt = "NAS에서 지점 폴더들이 들어 있는 위치를 입력하세요(예: \\192.168.0.10\출입기록백업)"
        if ($defaultBase) { $prompt += "(그대로 쓰려면 Enter) [$defaultBase]" }
        $base = (Read-Host $prompt).Trim().Trim('"').TrimEnd("\")
        if (-not $base) { $base = $defaultBase.TrimEnd("\") }
        $root = Get-ShareRoot $base
        # 계정 없이 들어가는 공유 폴더도 있으므로 빈 값을 허용한다. 그때는 PC 자신의 권한으로 접속한다.
        $user = (Read-Host "이 지점의 NAS 계정 이름(계정 없이 들어가는 폴더면 Enter)").Trim()
        $password = ""
        if ($user) { $password = Read-Secret "NAS 비밀번호" 1 -KeepSpaces }

        Write-Host "NAS에 연결합니다..."
        if ($user) { Connect-Share $root $user $password }
        try {
            $branch = Select-Branch (Get-BranchFolders $base)
            $destination = [IO.Path]::Combine($base, $branch)
            $probe = [IO.Path]::Combine($destination, ".site_backup_probe_" + [guid]::NewGuid().ToString("N"))
            try { [IO.File]::WriteAllText($probe, "") ; [IO.File]::Delete($probe) }
            catch { throw "NAS 폴더에 쓸 수 없습니다. 이 계정에 쓰기 권한이 있는지 확인하세요: $destination" }
        } finally { if ($user) { Disconnect-Share $root } }
        Write-Host "NAS에 쓰기를 확인했습니다."

        [void][IO.Directory]::CreateDirectory($script:dataDir)
        Protect-Folder $script:dataDir
        $target = [IO.Path]::Combine($script:dataDir, "site_backup.ps1")
        $self = [IO.Path]::GetFullPath($MyInvocation.MyCommand.Path)
        if ($self -ne $target) { [IO.File]::Copy($self, $target, $true) }
        $config = [ordered]@{ Source = $source; Destination = $destination; User = $user; Password = "" }
        if ($user) { $config.Password = Protect-Secret $password }
        $password = $null
        [IO.File]::WriteAllText($configPath, (ConvertTo-Json $config), $utf8)
        Register-BackupTask $target
        $script:logPath = [IO.Path]::Combine($script:dataDir, "site_backup.log")
        Write-BackupLog "설치 완료. 예약 작업(SYSTEM)으로 지금 한 번 복사하여 결과를 확인합니다."
        # 설치한 관리자 계정이 아니라 실제로 매번 실행될 SYSTEM 권한으로 NAS에 써지는지 확인한다.
        $before = (Get-ScheduledTaskInfo -TaskName $taskName).LastRunTime
        Start-ScheduledTask -TaskName $taskName
        $deadline = (Get-Date).AddMinutes(10)
        do {
            Start-Sleep -Seconds 2
            $info = Get-ScheduledTaskInfo -TaskName $taskName
            $running = (Get-ScheduledTask -TaskName $taskName).State -eq "Running"
        } while (($running -or $info.LastRunTime -eq $before) -and (Get-Date) -lt $deadline)
        if ($running -or $info.LastRunTime -eq $before) {
            Write-Warning "복사가 아직 끝나지 않았습니다. 잠시 후 site_backup.log를 확인하세요."
            exit 0
        }
        $last = ""
        if ([IO.File]::Exists($script:logPath)) { $last = @([IO.File]::ReadAllLines($script:logPath, $utf8))[-1] }
        if ($info.LastTaskResult -ne 0) {
            $hint = ""
            if (-not $user) { $hint = " 계정 없이 접속하는 폴더는 SYSTEM 권한에서 막힐 수 있습니다. NAS 계정을 만들어 다시 설치하세요." }
            throw "예약 작업(SYSTEM)에서 복사하지 못했습니다. 마지막 기록: $last$hint"
        }
        Write-Host "예약 작업(SYSTEM) 복사를 확인했습니다: $last"
        exit 0
    }

    $script:logPath = [IO.Path]::Combine($script:dataDir, "site_backup.log")
    if (-not [IO.File]::Exists($configPath)) { throw "설정 파일이 없습니다. 다시 설치하세요: $configPath" }
    $config = ConvertFrom-Json ([IO.File]::ReadAllText($configPath, $utf8))
    $code = Invoke-Backup $config
    $result = "바뀐 파일 없음"
    if ($code -band 1) { $result = "새 파일 또는 바뀐 파일 복사함" }
    Write-BackupLog "완료: $result (robocopy $code) / $($config.Source) → $($config.Destination)"
    exit 0
} catch {
    Write-BackupLog "중단: $($_.Exception.Message)"
    exit 2
}
