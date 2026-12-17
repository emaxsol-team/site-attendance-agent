@echo off
setlocal
set "EMAXSOL_AGENT_DIR=%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "$p=Join-Path $env:EMAXSOL_AGENT_DIR 'site_attendance_agent.ps1'; $q=[char]39; $s='& '+$q+$p.Replace([string]$q,([string]$q+[string]$q))+$q+' -Uninstall; $rc=$LASTEXITCODE; Read-Host ''Press Enter to close''; exit $rc'; $b=[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($s)); try { $r=Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -Verb RunAs -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-EncodedCommand',$b) -Wait -PassThru; exit $r.ExitCode } catch { Write-Host $_; exit 2 }"
if errorlevel 1 pause
endlocal