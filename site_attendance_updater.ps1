<#
.SYNOPSIS
  지점 출입기록 전송 프로그램의 자동 업데이트. 예약 작업이 10분마다 실행한다.
.DESCRIPTION
  GitHub main의 site_attendance_agent.ps1이 바뀌었으면 시험한 뒤 교체하고, 전송을 실행한다.
  새 버전이 실패하면 직전 정상 버전으로 다시 전송하고, 이런 일이 3번 쌓이면 그 버전으로 되돌린다.
  GitHub에 접속하지 못해도 설치된 버전으로 계속 전송한다.
  이 파일 자체는 자동으로 바뀌지 않는다. 고치면 지점에서 다시 설치해야 하므로 작게 유지한다.
  Windows PowerShell 2.0 구문만 사용하고 UTF-8 BOM을 유지한다.
#>
[CmdletBinding()]
param(
    [string]$SourceUrl = "https://raw.githubusercontent.com/emaxsol-team/site-attendance-agent/main/site_attendance_agent.ps1",
    [int]$TimeoutMinutes = 30,
    [switch]$CheckOnly
)

$ErrorActionPreference = "Stop"
$here = [IO.Path]::GetFullPath((Split-Path -Parent $MyInvocation.MyCommand.Path))
$current = [IO.Path]::Combine($here, "site_attendance_agent.ps1")
$previous = [IO.Path]::Combine($here, "site_attendance_agent.previous.ps1")
$candidate = [IO.Path]::Combine($here, "site_attendance_agent.new.ps1")
$sentState = [IO.Path]::Combine($here, "site_attendance_sent.state")
$updateState = [IO.Path]::Combine($here, "site_attendance_update.state")
$logFile = [IO.Path]::Combine($here, "site_attendance_update.log")
$utf8 = New-Object Text.UTF8Encoding($true)
$maxFailures = 3

function Write-UpdateLog([string]$message) {
    $line = "{0:yyyy-MM-dd HH:mm:ss} {1}" -f (Get-Date), $message
    Write-Host $line
    if ($CheckOnly) { return }
    try {
        if ([IO.File]::Exists($logFile) -and (New-Object IO.FileInfo($logFile)).Length -gt 1MB) {
            [IO.File]::Delete($logFile + ".1")
            [IO.File]::Move($logFile, $logFile + ".1")
        }
        [IO.File]::AppendAllText($logFile, $line + "`r`n", $utf8)
    } catch { Write-Warning "업데이트 로그를 쓸 수 없습니다: $logFile" }
}
function Bytes-Hash([byte[]]$bytes) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace("-", "") }
    finally { $sha.Dispose() }
}
function File-Hash([string]$path) {
    if (-not [IO.File]::Exists($path)) { return "" }
    return Bytes-Hash ([IO.File]::ReadAllBytes($path))
}
# 쓰는 도중 전원이 꺼져도 반쯤 쓰인 파일이 남지 않도록 임시 파일을 완성한 뒤 바꾼다.
function Write-Atomic([string]$path, [byte[]]$bytes) {
    $tmp = $path + ".tmp"
    $old = $path + ".old"
    [IO.File]::WriteAllBytes($tmp, $bytes)
    if ([IO.File]::Exists($path)) {
        [IO.File]::Replace($tmp, $path, $old)
        [IO.File]::Delete($old)
    } else { [IO.File]::Move($tmp, $path) }
}
# confirmed: 실제 전송까지 성공한 버전, rejected: 다시 받지 않을 버전, failed/failures: 시험 중인 버전의 실패 횟수
function Read-State {
    $state = @{ confirmed = ""; rejected = ""; failed = ""; failures = "0" }
    if ([IO.File]::Exists($updateState)) {
        foreach ($line in [IO.File]::ReadAllLines($updateState)) {
            if ($line -match '^(confirmed|rejected|failed|failures)=([0-9A-F]+)$') { $state[$matches[1]] = $matches[2] }
        }
    }
    return $state
}
function Save-State($state) {
    $text = ""
    foreach ($key in @("confirmed", "rejected", "failed", "failures")) { $text += $key + "=" + $state[$key] + "`r`n" }
    Write-Atomic $updateState ([Text.Encoding]::ASCII.GetBytes($text))
}
function Get-Remote {
    $uri = New-Object Uri($SourceUrl)
    if ($uri.Scheme -ne "https" -and -not ($uri.Scheme -eq "http" -and $uri.IsLoopback)) { throw "업데이트 주소는 HTTPS여야 합니다." }
    $request = [Net.HttpWebRequest]::Create($uri)
    $request.AllowAutoRedirect = $false
    $request.Timeout = 20000
    $request.ReadWriteTimeout = 20000
    $request.UserAgent = "site-attendance-updater"
    $response = $request.GetResponse()
    $memory = New-Object IO.MemoryStream
    try {
        if ([int]$response.StatusCode -ne 200) { throw "응답 코드 $([int]$response.StatusCode)" }
        $stream = $response.GetResponseStream()
        $buffer = New-Object byte[] 65536
        while (($read = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $memory.Write($buffer, 0, $read)
            if ($memory.Length -gt 1MB) { throw "파일이 너무 큽니다." }
        }
        if ($response.ContentLength -ge 0 -and $response.ContentLength -ne $memory.Length) { throw "파일을 끝까지 받지 못했습니다." }
    } finally { $response.Close() }
    return ,$memory.ToArray()
}
function Invoke-Agent([string]$path, [string]$arguments, [int]$minutes) {
    $info = New-Object Diagnostics.ProcessStartInfo
    $info.FileName = [IO.Path]::Combine($PSHOME, "powershell.exe")
    $info.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $path + '" ' + $arguments
    $info.UseShellExecute = $false
    $process = [Diagnostics.Process]::Start($info)
    try {
        if (-not $process.WaitForExit($minutes * 60000)) {
            $process.Kill()
            $process.WaitForExit()
            Write-UpdateLog "$minutes 분 안에 끝나지 않아 중지했습니다: $([IO.Path]::GetFileName($path))"
            return -1
        }
        return $process.ExitCode
    } finally { $process.Close() }
}
function Update-Agent($state) {
    $bytes = Get-Remote
    $hash = Bytes-Hash $bytes
    $installed = File-Hash $current
    if ($hash -eq $installed -or $hash -eq $state.rejected) { return }
    $short = $hash.Substring(0, 12)
    [IO.File]::WriteAllBytes($candidate, $bytes)
    try { $code = Invoke-Agent $candidate "-SelfTest" 2 }
    finally { [IO.File]::Delete($candidate) }
    if ($code -ne 77) {
        $state.rejected = $hash
        Save-State $state
        Write-UpdateLog "새 버전 $short 시작 시험 실패(코드 $code). 기존 버전을 유지합니다."
        return
    }
    # 아직 전송에 성공하지 못한 버전으로 직전 정상 버전을 덮어쓰지 않는다.
    if ($installed -and ($installed -eq $state.confirmed -or -not [IO.File]::Exists($previous))) {
        Write-Atomic $previous ([IO.File]::ReadAllBytes($current))
    }
    Write-Atomic $current $bytes
    Write-UpdateLog "새 버전 $short 을(를) 설치했습니다."
}

$mutex = $null
$owned = $false
try {
    [Net.ServicePointManager]::SecurityProtocol = 3072
    if ($CheckOnly) {
        [void](Get-Remote)
        Write-UpdateLog "업데이트 서버 접속을 확인했습니다."
        exit 0
    }
    $mutex = New-Object Threading.Mutex($false, "Global\EMAXSOL_SiteAttendanceUpdater_$((Bytes-Hash ([Text.Encoding]::UTF8.GetBytes($here.ToLowerInvariant()))))")
    try { $owned = $mutex.WaitOne(0, $false) }
    catch [Threading.AbandonedMutexException] { $owned = $true }
    if (-not $owned) { Write-Host "이미 실행 중이므로 이번 실행을 건너뜁니다."; exit 0 }

    $state = Read-State
    try { Update-Agent $state }
    catch { Write-UpdateLog "업데이트 확인 실패, 설치된 버전으로 계속합니다: $($_.Exception.Message)" }
    if (-not [IO.File]::Exists($current) -and [IO.File]::Exists($previous)) {
        Write-Atomic $current ([IO.File]::ReadAllBytes($previous))
        Write-UpdateLog "전송 프로그램이 없어 직전 버전으로 복구했습니다."
    }

    $arguments = '-DataDir "' + $here + '"'
    $installed = File-Hash $current
    $before = File-Hash $sentState
    $code = Invoke-Agent $current $arguments $TimeoutMinutes
    if ($installed -eq $state.confirmed) { exit $code }
    if ($code -eq 0) {
        # 보낼 파일이 없어 성공한 것은 검증으로 치지 않는다. 실제로 한 건이라도 보내야 정상 버전으로 확정한다.
        if ((File-Hash $sentState) -ne $before) {
            $state.confirmed = $installed
            $state.failed = ""
            $state.failures = "0"
            Save-State $state
            Write-UpdateLog "버전 $($installed.Substring(0, 12)) 전송 성공을 확인했습니다."
        }
        exit 0
    }
    if (-not [IO.File]::Exists($previous) -or (File-Hash $previous) -eq $installed) { exit $code }

    # 직전 버전도 실패하면 서버나 PC 문제이므로 새 버전 탓으로 보지 않는다.
    $retry = Invoke-Agent $previous $arguments $TimeoutMinutes
    if ($retry -ne 0) { exit $code }
    $failures = 1
    if ($state.failed -eq $installed) { $failures = [int]$state.failures + 1 }
    $state.failed = $installed
    $state.failures = [string]$failures
    Write-UpdateLog "새 버전이 실패(코드 $code)하여 직전 버전으로 전송했습니다($failures/$maxFailures)."
    if ($failures -ge $maxFailures) {
        $state.rejected = $installed
        Save-State $state
        Write-Atomic $current ([IO.File]::ReadAllBytes($previous))
        Write-UpdateLog "버전 $($installed.Substring(0, 12)) 을(를) 취소하고 직전 버전으로 되돌렸습니다."
    } else { Save-State $state }
    exit 0
} catch {
    Write-UpdateLog "중단: $($_.Exception.Message)"
    exit 2
} finally {
    if ($owned) { $mutex.ReleaseMutex() }
    if ($mutex) { $mutex.Close() }
}
