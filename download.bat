@echo off
chcp 65001 >nul
setlocal
set "BAIXAR_SCRIPT=%~dp0download.ps1"

if not exist "%BAIXAR_SCRIPT%" (
  echo Erro: download.ps1 nao foi encontrado ao lado deste launcher.
  if "%~1"=="" if not defined BAIXAR_NO_PAUSE pause
  exit /b 1
)

powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%BAIXAR_SCRIPT%" %*
set "EXIT_CODE=%ERRORLEVEL%"

if "%~1"=="" if not defined BAIXAR_NO_PAUSE pause
endlocal & exit /b %EXIT_CODE%
