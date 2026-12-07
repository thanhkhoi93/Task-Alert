@echo off
rem First run only. After that, open the "Task Alert" shortcut (no console window).
start "" "%WINDIR%\System32\conhost.exe" --headless "%WINDIR%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -STA -ExecutionPolicy Bypass -File "%~dp0TaskAlert.ps1"
