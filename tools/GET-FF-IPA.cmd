@echo off
chcp 65001 >nul
title FF IPA
cd /d "%~dp0"

set "PS1=%~dp0_get_ff_ipa.ps1"
set "LOG=%TEMP%\get_ff_ipa.log"

echo ============================================
echo   Tai Free Fire IPA tu App Store
echo ============================================
echo.

if not exist "%PS1%" (
  echo [LOI] khong thay: %PS1%
  echo       file .ps1 phai nam cung thu muc voi file .cmd nay
  goto :end
)

powershell -NoProfile -ExecutionPolicy Bypass -Command "& '%PS1%' -Out D:\ff.ipa *>&1 | Tee-Object -FilePath '%LOG%'"
if errorlevel 1 (
  echo.
  echo [LOI] xem log: %LOG%
)

:end
echo.
echo Nhan phim bat ky de dong cua so...
pause >nul

