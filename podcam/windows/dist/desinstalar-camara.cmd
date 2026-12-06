@echo off
rem Quita el registro de la camara virtual "Podcam".
net session >nul 2>&1
if %errorlevel% neq 0 (
  powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
  exit /b
)
regsvr32 /s /u "%ProgramData%\Podcam\podcam_vcam.dll"
del /q "%ProgramData%\Podcam\podcam_vcam.dll" 2>nul
echo Camara virtual Podcam eliminada.
pause
