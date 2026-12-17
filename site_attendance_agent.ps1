<#
.SYNOPSIS
  지점 출입기록 자동 전송. Windows PowerShell 2.0 이상 + CLR 4 / .NET 4.5 이상 필요.
.DESCRIPTION
  설치: 저장소 파일을 한 폴더에 내려받아 설치 BAT를 더블클릭하고 출입기록 폴더, 서버 주소,
  지점 토큰을 입력한다. Program Files 아래로 복사한 뒤 10분마다 SYSTEM으로 실행한다.
  예약 작업은 site_attendance_updater.ps1을 실행하고, 그 파일이 main의 새 버전을 받아 이 파일을 실행한다.
  -SelfTest(종료 코드 77)와 -DataDir는 설치된 업데이트 담당 파일이 사용하므로 없애거나 바꾸지 않는다.
  현재 작업 폴더와 무관하다. 설정은 설치 시 저장하며 토큰은 명령줄에 넣지 않는다.
  제거는 site_attendance_uninstall.bat 또는 -Uninstall. 파일·토큰·기록은 보존한다.
  -Install -WhatIf는 등록·토큰 저장·전송 없이 예약 명령만 표시한다.
  오래된 PC는 README의 CLR 4 실행 설정을 확인한다. PS1은 UTF-8 BOM을 유지한다.
.EXAMPLE
  .\site_attendance_agent.ps1 -Install -WatchDir "\\fileserver\출입 기록" -Recurse
#>
[CmdletBinding()]
param(
    [string]$WatchDir = "",
    [string]$TokenFile = "",
    [string]$Pattern = "*.csv",
    [int]$Days = 3,
    [string]$ServerUrl = "",
    [string]$StateFile = "",
    [string]$LogFile = "",
    [switch]$Recurse,
    [switch]$Install,
    [switch]$Uninstall,
    [string]$Token = "",
    [string]$DataDir = "",
    [switch]$SelfTest,
    [switch]$WhatIf,
    [switch]$UseSchtasks
)

$ErrorActionPreference = "Stop"
$scriptPath = $MyInvocation.MyCommand.Path
$here = Split-Path -Parent $scriptPath
if (Get-Variable PSScriptRoot -ErrorAction SilentlyContinue) {
    if ($PSScriptRoot) { $here = $PSScriptRoot }
}
$here = [IO.Path]::GetFullPath($here)
$scriptPath = [IO.Path]::Combine($here, [IO.Path]::GetFileName($scriptPath))
$utf8 = New-Object Text.UTF8Encoding($true)
$taskName = "EMAXSOL 지점근태 전송"
# 서버도 이보다 짧은 토큰은 받지 않는다.
$minTokenLength = 20
$explicit = @{}
foreach ($key in $PSBoundParameters.Keys) { $explicit[$key] = $true }

function Full-Path([string]$path) {
    if (-not [IO.Path]::IsPathRooted($path)) { $path = [IO.Path]::Combine($here, $path) }
    return [IO.Path]::GetFullPath($path)
}
# 확장 경로는 .NET 파일 API에서만 사용한다. PowerShell 공급자의 와일드카드 해석을 피한다.
function Native-Path([string]$path) {
    if ($path.StartsWith("\\?\")) { return $path }
    if ($path.StartsWith("\\")) { return "\\?\UNC\" + $path.Substring(2) }
    return "\\?\" + $path
}
function Path-Hash([string]$value) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($value))).Replace("-", "") }
    finally { $sha.Dispose() }
}
function Writable-Folder([string]$folder) {
    $probe = [IO.Path]::Combine($folder, ".site_probe_" + [guid]::NewGuid().ToString("N"))
    try {
        [void][IO.Directory]::CreateDirectory((Native-Path $folder))
        [IO.File]::WriteAllText((Native-Path $probe), "")
        [IO.File]::Delete((Native-Path $probe))
        return $true
    } catch { return $false }
}
function Read-Pairs([string]$path) {
    $result = @{}
    if ([IO.File]::Exists((Native-Path $path))) {
        foreach ($line in [IO.File]::ReadAllLines((Native-Path $path), $utf8)) {
            $parts = $line.Split([char]9)
            if ($parts.Length -ne 2) { throw "설정/상태 파일 형식 오류: $path" }
            $result[[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($parts[0]))] =
                [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($parts[1]))
        }
    }
    return $result
}
function Write-Pairs([string]$path, [hashtable]$values) {
    $lines = @()
    foreach ($key in ($values.Keys | Sort-Object)) {
        $lines += [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes([string]$key)) + "`t" +
            [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes([string]$values[$key]))
    }
    $tmp = $path + ".tmp"
    [IO.File]::WriteAllLines((Native-Path $tmp), [string[]]$lines, $utf8)
    if ([IO.File]::Exists((Native-Path $path))) {
        [IO.File]::Replace((Native-Path $tmp), (Native-Path $path), (Native-Path ($path + ".bak")))
        [IO.File]::Delete((Native-Path ($path + ".bak")))
    } else { [IO.File]::Move((Native-Path $tmp), (Native-Path $path)) }
}
function Write-AgentLog([string]$message) {
    $line = "{0:yyyy-MM-dd HH:mm:ss} {1}" -f (Get-Date), $message
    Write-Host $line
    if (-not $LogFile) { return }
    try {
        $native = Native-Path $LogFile
        # 다음 한 줄까지 포함해 1MiB 이내로 유지한다.
        $length = 0
        if ([IO.File]::Exists($native)) { $length = (New-Object IO.FileInfo($native)).Length }
        if ($length + $utf8.GetByteCount($line + "`r`n") -gt 1MB) {
            [IO.File]::Delete($native + ".1")
            [IO.File]::Move($native, $native + ".1")
        }
        [IO.File]::AppendAllText($native, $line + "`r`n", $utf8)
    } catch { Write-Warning "로그를 쓸 수 없습니다: $LogFile" }
}
function Protect-Token([string]$path) {
    $acl = New-Object Security.AccessControl.FileSecurity
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($sidText in @("S-1-5-18", "S-1-5-32-544")) {
        $sid = New-Object Security.Principal.SecurityIdentifier($sidText)
        $rule = New-Object Security.AccessControl.FileSystemAccessRule($sid, "FullControl", "Allow")
        [void]$acl.AddAccessRule($rule)
    }
    # 저장 전에 빈 파일의 ACL부터 제한하여 평문 토큰 노출 구간을 만들지 않는다.
    [IO.File]::SetAccessControl((Native-Path $path), $acl)
}
function Get-ClipboardText {
    try {
        Add-Type -AssemblyName System.Windows.Forms
        return [Windows.Forms.Clipboard]::GetText()
    } catch { return "" }
}
# Read-Host -AsSecureString은 Ctrl+V를 붙여 넣기가 아닌 글자 1개로 받으므로 키를 직접 읽는다.
function Read-Token {
    Write-Host "지점 토큰을 붙여 넣고 Enter를 누르세요(Ctrl+V 또는 마우스 오른쪽 클릭). 글자 수만큼 *가 표시됩니다."
    try { [void][Console]::KeyAvailable }
    catch {
        # 콘솔 창이 아니면(입력 리디렉션, ISE) 키를 읽을 수 없다.
        $secure = Read-Host "지점 토큰" -AsSecureString
        $pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
        try { $value = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer).Trim() }
        finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer) }
        if ($value.Length -lt $minTokenLength) { throw "토큰이 너무 짧습니다($($value.Length)글자). 설치를 중단합니다." }
        return $value
    }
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
            # 토큰에는 공백이 없다. 함께 복사된 공백·줄바꿈과 방향키 같은 제어 문자는 버린다.
            $text = $text -replace '[\s\p{C}]', ''
            $value += $text
            [Console]::Write("*" * $text.Length)
        }
        [Console]::WriteLine()
        if ($value.Length -ge $minTokenLength) {
            Write-Host "토큰 $($value.Length)글자를 입력했습니다."
            return $value
        }
        Write-Host "토큰이 너무 짧습니다($($value.Length)글자). 전체를 복사해 다시 붙여 넣으세요. 취소하려면 Ctrl+C를 누르세요."
    }
}
function Task-Plan {
    $exe = [IO.Path]::Combine($PSHOME, "powershell.exe")
    $arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $updaterPath + '"'
    $command = '"' + $exe + '" ' + $arguments
    $modern = (-not $UseSchtasks) -and (Get-Command Register-ScheduledTask -ErrorAction SilentlyContinue)
    Write-Host "작업: $taskName / 10분마다 / SYSTEM / 중복 실행 금지 / 놓친 작업 재시작"
    Write-Host "실행 명령: $command"
    Write-Host "출입기록 폴더: $WatchDir"
    Write-Host "설정: $configPath"
    if (-not $modern -and $command.Length -gt 261) {
        throw "구형 schtasks 실행 명령이 261자를 초과합니다($($command.Length)자). 최신 Windows에서 설치하세요."
    }
    return @{ Exe = $exe; Arguments = $arguments; Command = $command; Modern = $modern }
}
function Register-AgentTask($plan) {
    if ($plan.Modern) {
        $action = New-ScheduledTaskAction -Execute $plan.Exe -Argument $plan.Arguments
        $trigger = New-ScheduledTaskTrigger -Once -At ((Get-Date).AddMinutes(10)) -RepetitionInterval (New-TimeSpan -Minutes 10)
        $settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
        [void](Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Settings $settings -User "SYSTEM" -RunLevel Highest -Force)
    } else {
        # COM으로 XML을 만들고 schtasks에 전달하면 중첩 인용 및 로캘 문제를 피한다.
        $service = New-Object -ComObject "Schedule.Service"
        $service.Connect()
        $definition = $service.NewTask(0)
        $definition.Principal.UserId = "SYSTEM"
        $definition.Principal.LogonType = 5
        $definition.Principal.RunLevel = 1
        $definition.Settings.MultipleInstances = 2
        $definition.Settings.StartWhenAvailable = $true
        $definition.Settings.DisallowStartIfOnBatteries = $false
        $definition.Settings.StopIfGoingOnBatteries = $false
        $trigger = $definition.Triggers.Create(1)
        $trigger.StartBoundary = (Get-Date).AddMinutes(10).ToString("yyyy-MM-ddTHH:mm:ss")
        $trigger.Repetition.Interval = "PT10M"
        $action = $definition.Actions.Create(0)
        $action.Path = $plan.Exe
        $action.Arguments = $plan.Arguments
        $xmlPath = [IO.Path]::GetTempFileName()
        try {
            [IO.File]::WriteAllText($xmlPath, $definition.XmlText, [Text.Encoding]::Unicode)
            & schtasks.exe /Create /TN $taskName /XML $xmlPath /F
            if ($LASTEXITCODE -ne 0) { throw "예약 작업 등록 실패: $LASTEXITCODE" }
        } finally { [IO.File]::Delete($xmlPath) }
    }
}
function Find-Records([string]$folder) {
    foreach ($path in [IO.Directory]::GetFiles((Native-Path $folder), $Pattern)) {
        $file = New-Object IO.FileInfo($path)
        if ($file.Extension -eq ".ps1" -or $file.Extension -eq ".bat") { continue }
        $plain = $path
        if ($plain.StartsWith("\\?\UNC\")) { $plain = "\\" + $plain.Substring(8) }
        elseif ($plain.StartsWith("\\?\")) { $plain = $plain.Substring(4) }
        if ($excluded.ContainsKey($plain.ToLowerInvariant()) -or $ownNames.ContainsKey($file.Name.ToLowerInvariant())) { continue }
        $file
    }
    if ($Recurse) {
        foreach ($child in [IO.Directory]::GetDirectories((Native-Path $folder))) {
            $info = New-Object IO.DirectoryInfo($child)
            # 순환 링크 및 감시 폴더 밖의 파일은 따라가지 않는다.
            if (($info.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) { Find-Records $child }
        }
    }
}
$mutex = $null
$owned = $false
try {
    if ($PSVersionTable.PSVersion.Major -lt 2 -or [Environment]::Version.Major -lt 4) {
        throw "PowerShell 2.0 이상 및 CLR 4 / .NET 4.5 이상이 필요합니다. README의 오래된 PC 항목을 확인하세요."
    }
    try { [Net.ServicePointManager]::SecurityProtocol = 3072 }
    catch { throw "TLS 1.2를 사용할 수 없습니다. .NET Framework 4.5 이상을 설치하세요." }
    # 새 버전을 교체하기 전에 시작 가능 여부만 확인한다. 빈 파일(0)이나 구문 오류(1)와 구분되는 값이다.
    if ($SelfTest) { exit 77 }

    # 시험 전용 루트: 운영 환경에서는 설정하지 않는다.
    $programRoot = $env:EMAXSOL_SITE_ATTENDANCE_DATA_ROOT
    if (-not $programRoot) { $programRoot = [IO.Path]::Combine($env:ProgramData, "EMAXSOL\site_attendance") }
    # 여러 설치 폴더가 같은 상태/설정을 덮어쓰지 않도록 경로별 하위 폴더를 쓴다.
    $installDir = [IO.Path]::Combine($env:ProgramFiles, "EMAXSOL\site_attendance")
    $updaterPath = [IO.Path]::Combine($installDir, "site_attendance_updater.ps1")
    if ($Install) { $DataDir = $installDir }
    $fallback = [IO.Path]::Combine($programRoot, (Path-Hash $here.ToLowerInvariant()).Substring(0, 16))
    $managed = [bool]$DataDir
    if (-not $managed) { $DataDir = $here }
    $DataDir = Full-Path $DataDir
    $localConfig = [IO.Path]::Combine($DataDir, "site_attendance_agent.config")
    $fallbackConfig = [IO.Path]::Combine($fallback, "site_attendance_agent.config")
    $configPath = $localConfig
    # 설치본은 관리자만 쓸 수 있는 폴더의 설정만 믿는다. 일반 사용자가 만들 수 있는 ProgramData 설정은 읽지 않는다.
    # 직접 실행할 때만, 이전 설정이 ProgramData에 있으면 계속 같은 위치를 쓴다.
    if ($managed) { }
    elseif ([IO.File]::Exists((Native-Path $fallbackConfig))) { $DataDir = $fallback; $configPath = $fallbackConfig }
    elseif (-not $WhatIf -and -not (Writable-Folder $here)) { $DataDir = $fallback; $configPath = $fallbackConfig }
    $config = Read-Pairs $configPath
    foreach ($key in @("WatchDir", "TokenFile", "Pattern", "Days", "ServerUrl", "StateFile", "LogFile", "Recurse")) {
        if (-not $explicit.ContainsKey($key) -and $config.ContainsKey($key)) {
            if ($key -eq "Recurse") { $Recurse = $config[$key] -eq "True" }
            elseif ($key -eq "Days") { $Days = [int]$config[$key] }
            else { Set-Variable -Name $key -Value $config[$key] }
        }
    }
    if (-not $WatchDir) { $WatchDir = $here }
    if ($Install -and -not $WhatIf -and -not $explicit.ContainsKey("WatchDir")) {
        $answer = (Read-Host "출입기록 CSV가 저장되는 폴더를 입력하세요(그대로 쓰려면 Enter) [$WatchDir]").Trim().Trim('"')
        if ($answer) { $WatchDir = $answer }
    }
    if (-not $TokenFile) {
        $tokenDir = $here
        if ($managed) { $tokenDir = $DataDir }
        $TokenFile = [IO.Path]::Combine($tokenDir, "site_token.txt")
    }
    if (-not $StateFile) { $StateFile = [IO.Path]::Combine($DataDir, "site_attendance_sent.state") }
    if (-not $LogFile) { $LogFile = [IO.Path]::Combine($DataDir, "site_attendance_agent.log") }
    $WatchDir = Full-Path $WatchDir
    if ($WatchDir.Length -gt [IO.Path]::GetPathRoot($WatchDir).Length) { $WatchDir = $WatchDir.TrimEnd("\") }
    $TokenFile = Full-Path $TokenFile
    $StateFile = Full-Path $StateFile
    $LogFile = Full-Path $LogFile
    if ($Install -and $Uninstall) { throw "설치와 제거는 동시에 지정할 수 없습니다." }
    if ($Uninstall) {
        if ($WhatIf) { Write-Host "제거 예정: $taskName (파일은 보존)"; exit 0 }
        & schtasks.exe /Delete /TN $taskName /F
        if ($LASTEXITCODE -ne 0) { throw "예약 작업 제거 실패: $LASTEXITCODE" }
        exit 0
    }
    if ($Days -lt 0) { throw "Days는 0 이상이어야 합니다." }
    if ($Pattern.Contains("\") -or $Pattern.Contains("/")) { throw "Pattern에는 파일 이름 패턴만 지정하세요." }
    # 저장소가 공개이므로 서버 주소는 코드에 두지 않고 설치할 때 받아 설정 파일에만 저장한다.
    if (-not $ServerUrl -and $Install -and -not $WhatIf) {
        $ServerUrl = (Read-Host "인트라넷 서버 주소를 입력하세요(예: https://intranet.example.com)").Trim()
        if ($ServerUrl -and -not $ServerUrl.Contains("://")) { $ServerUrl = "https://" + $ServerUrl }
    }
    if (-not $ServerUrl -and -not ($Install -and $WhatIf)) { throw "서버 주소가 없습니다. 다시 설치하거나 -ServerUrl로 지정하세요." }
    $server = $null
    if ($ServerUrl) { $server = New-Object Uri($ServerUrl) }
    if ($server -and $server.Scheme -ne "https" -and -not ($server.Scheme -eq "http" -and $server.IsLoopback)) {
        throw "서버 주소는 HTTPS여야 합니다(로컬 시험만 HTTP 허용)."
    }
    if ($WatchDir -match '^[A-Za-z]:') {
        $drive = New-Object IO.DriveInfo($WatchDir.Substring(0, 3))
        if ($drive.DriveType -eq [IO.DriveType]::Network) {
            Write-Warning "네트워크 드라이브는 SYSTEM에서 보이지 않을 수 있습니다. UNC 경로(\\서버\공유) 또는 로컬 폴더를 사용하세요. UNC도 PC 계정의 접근 권한이 필요합니다."
        }
    }
    if ($Install) {
        if (-not [IO.File]::Exists((Native-Path ([IO.Path]::Combine($here, "site_attendance_updater.ps1"))))) {
            throw "site_attendance_updater.ps1이 없습니다. 저장소 파일을 모두 한 폴더에 내려받은 뒤 설치하세요."
        }
        $plan = Task-Plan
        if ($WhatIf) { Write-Host "미리보기 완료: 등록·파일 저장·전송을 수행하지 않았습니다."; exit 0 }
    } elseif ($WhatIf) { throw "WhatIf는 Install 또는 Uninstall과 함께 사용하세요." }

    [void][IO.Directory]::CreateDirectory((Native-Path $DataDir))
    if ($Install) {
        $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
        $principal = New-Object Security.Principal.WindowsPrincipal($identity)
        if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw "관리자 권한으로 설치하세요." }
        if (-not [IO.Directory]::Exists((Native-Path $WatchDir))) { throw "출입기록 폴더가 없습니다: $WatchDir" }
        if (-not $Token) {
            $savedLength = 0
            if ([IO.File]::Exists((Native-Path $TokenFile))) { $savedLength = [IO.File]::ReadAllText((Native-Path $TokenFile), $utf8).Trim().Length }
            if ($savedLength -ge $minTokenLength) { Write-Host "저장된 지점 토큰을 그대로 사용합니다($($savedLength)글자)." }
            else { $Token = Read-Token }
        }
        if ($Token) {
            if (-not $explicit.ContainsKey("TokenFile") -and -not (Writable-Folder ([IO.Path]::GetDirectoryName($TokenFile)))) {
                $TokenFile = [IO.Path]::Combine($DataDir, "site_token.txt")
            }
            if (-not [IO.File]::Exists((Native-Path $TokenFile))) { [IO.File]::WriteAllText((Native-Path $TokenFile), "") }
            Protect-Token $TokenFile
            [IO.File]::WriteAllText((Native-Path $TokenFile), $Token.Trim(), $utf8)
        }
        if (-not [IO.File]::Exists((Native-Path $TokenFile))) { throw "토큰 파일이 없습니다. 설치를 중단합니다: $TokenFile" }
        Protect-Token $TokenFile
    }
    $tokenValue = [IO.File]::ReadAllText((Native-Path $TokenFile), $utf8).Trim()
    if (-not $tokenValue) { throw "토큰 파일이 비어 있습니다: $TokenFile" }
    if (-not [IO.Directory]::Exists((Native-Path $WatchDir))) { throw "출입기록 폴더가 없습니다: $WatchDir" }

    $mutexName = "Global\EMAXSOL_SiteAttendance_" + (Path-Hash $WatchDir.ToLowerInvariant())
    $mutex = New-Object Threading.Mutex($false, $mutexName)
    try { $owned = $mutex.WaitOne(0, $false) }
    catch [Threading.AbandonedMutexException] { $owned = $true }
    if (-not $owned -and $Install) { throw "지금 출입기록을 전송 중입니다. 잠시 후 다시 설치하세요." }
    if (-not $owned) { Write-AgentLog "이미 전송 중이므로 이번 실행을 건너뜁니다."; exit 0 }
    if ($Install) {
        $saved = @{ WatchDir=$WatchDir; TokenFile=$TokenFile; Pattern=$Pattern; Days=[string]$Days;
            ServerUrl=$ServerUrl; StateFile=$StateFile; LogFile=$LogFile; Recurse=[string][bool]$Recurse }
        foreach ($name in @("site_attendance_agent.ps1", "site_attendance_updater.ps1")) {
            $source = [IO.Path]::Combine($here, $name)
            $target = [IO.Path]::Combine($installDir, $name)
            if ($source -ne $target) { [IO.File]::Copy((Native-Path $source), (Native-Path $target), $true) }
        }
        Write-Pairs $configPath $saved
        Register-AgentTask $plan
        & $plan.Exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $updaterPath -CheckOnly
        if ($LASTEXITCODE -ne 0) { Write-Warning "GitHub에 접속하지 못해 자동 업데이트가 되지 않습니다. 방화벽에서 raw.githubusercontent.com을 허용하세요. 출입기록 전송은 계속됩니다." }
        Write-AgentLog "설치 완료. 지금 한 번 전송하여 결과를 확인합니다."
    }
    $excluded = @{}
    foreach ($path in @($scriptPath, $TokenFile, $StateFile, ($StateFile + ".tmp"), ($StateFile + ".bak"), $LogFile, ($LogFile + ".1"),
            $configPath, ($configPath + ".tmp"), ($configPath + ".bak"), $localConfig, $fallbackConfig,
            ([IO.Path]::Combine($here, "site_attendance_sent.json")),
            ([IO.Path]::Combine($here, "site_token.txt")),
            ([IO.Path]::Combine($here, "site_attendance_agent_README.md")))) {
        $excluded[$path.ToLowerInvariant()] = $true
    }
    $ownNames = @{}
    foreach ($name in @("site_token.txt", "site_attendance_sent.json", "site_attendance_sent.state",
            "site_attendance_sent.state.tmp", "site_attendance_sent.state.bak",
            "site_attendance_agent.log", "site_attendance_agent.log.1",
            "site_attendance_agent.config", "site_attendance_agent.config.tmp",
            "site_attendance_agent.config.bak", "site_attendance_agent_README.md")) {
        $ownNames[$name.ToLowerInvariant()] = $true
    }
    $sent = Read-Pairs $StateFile
    $since = (Get-Date).AddDays(-$Days)
    $failed = 0
    $count = 0
    foreach ($file in (Find-Records $WatchDir | Sort-Object LastWriteTime)) {
        if ($file.LastWriteTime -lt $since) { continue }
        $name = $file.FullName
        if ($name.StartsWith("\\?\UNC\")) { $name = "\\" + $name.Substring(8) }
        elseif ($name.StartsWith("\\?\")) { $name = $name.Substring(4) }
        $relative = $name.Substring($WatchDir.Length).TrimStart("\")
        $copy = [IO.Path]::GetTempFileName()
        try {
            try {
                # 읽기 공유만 허용: 프로그램이 쓰는 중이면 이번 회차를 건너뛴다.
                # $input은 PowerShell 예약 변수라 쓰면 표준 입력이 닫힐 때까지 시작하지 못한다.
                $recordStream = [IO.File]::Open($file.FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
            } catch [IO.IOException] {
                Write-AgentLog "사용 중인 파일 건너뜀(다음 실행에 재시도): $relative"
                continue
            }
            try {
                if ($recordStream.Length -gt 10MB) { throw "10MB를 넘는 파일입니다. 출입기록을 나눠 저장하세요." }
                $output = [IO.File]::Create($copy)
                try {
                    $buffer = New-Object byte[] 65536
                    while (($read = $recordStream.Read($buffer, 0, $buffer.Length)) -gt 0) { $output.Write($buffer, 0, $read) }
                } finally { $output.Dispose() }
            } finally { $recordStream.Dispose() }
            $stream = [IO.File]::OpenRead($copy)
            $sha = [Security.Cryptography.SHA256]::Create()
            try { $hash = [BitConverter]::ToString($sha.ComputeHash($stream)).Replace("-", "") }
            finally { $stream.Dispose(); $sha.Dispose() }
            if ($sent[$relative] -eq $hash) { continue }
            # 서버는 파일 이름으로 형식을 판별하므로 경로는 로컬 상태에만 사용한다.
            $url = $ServerUrl.TrimEnd("/") + "/api/site-attendance/ingest?file_name=" + [Uri]::EscapeDataString($file.Name)
            $request = [Net.HttpWebRequest]::Create($url)
            $request.Method = "POST"
            $request.AllowAutoRedirect = $false
            $request.Timeout = 60000
            $request.ReadWriteTimeout = 60000
            $request.ContentType = "application/octet-stream"
            $request.Headers["Authorization"] = "Bearer " + $tokenValue
            $body = [IO.File]::ReadAllBytes($copy)
            $request.ContentLength = $body.Length
            $requestStream = $request.GetRequestStream()
            try { $requestStream.Write($body, 0, $body.Length) }
            finally { $requestStream.Dispose() }
            $response = $request.GetResponse()
            try {
                $reader = New-Object IO.StreamReader($response.GetResponseStream())
                try { $reply = $reader.ReadToEnd() } finally { $reader.Dispose() }
                if ([int]$response.StatusCode -lt 200 -or [int]$response.StatusCode -ge 300) { throw "서버 응답 오류" }
            } finally { $response.Close() }
            if ($reply -notmatch '"status"\s*:\s*"(STORED|UNCHANGED)"') { throw "서버가 수신 성공을 확인하지 않았습니다." }
            $sent[$relative] = $hash
            # 성공마다 즉시 저장한다. 중간 실패 시에도 이미 보낸 파일을 되풀이하지 않는다.
            Write-Pairs $StateFile $sent
            $count++
            Write-AgentLog "보냄: $relative"
        } catch {
            $failed++
            # 서버 응답/토큰은 로그에 남기지 않는다.
            Write-AgentLog "실패: $relative / $($_.Exception.Message)"
        } finally { [IO.File]::Delete($copy) }
    }
    Write-AgentLog "완료: 전송 $count 파일, 실패 $failed 파일 / 기록: $StateFile"
    if ($failed) { exit 1 }
    exit 0
} catch {
    Write-AgentLog "중단: $($_.Exception.Message)"
    exit 2
} finally {
    if ($owned) { $mutex.ReleaseMutex() }
    if ($mutex) { $mutex.Close() }
}
