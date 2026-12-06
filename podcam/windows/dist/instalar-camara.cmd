@echo off
rem Registra la camara virtual "Podcam" (Windows 11). Pide permisos de administrador.
net session >nul 2>&1
if %errorlevel% neq 0 (
  powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
  exit /b
)
set DEST=%ProgramData%\Podcam
if not exist "%DEST%" mkdir "%DEST%"
if exist "%DEST%\podcam_vcam.dll" regsvr32 /s /u "%DEST%\podcam_vcam.dll"
copy /y "%~dp0podcam_vcam.dll" "%DEST%\podcam_vcam.dll" >nul || goto fallo
regsvr32 /s "%DEST%\podcam_vcam.dll" || goto fallo
echo.
echo Listo: la camara virtual Podcam quedo registrada.
echo Abre Podcam.exe y activa la camara virtual en la pestana Salida.
echo.
if /i "%~1"=="/q" exit /b 0
pause
exit /b 0
:fallo
echo.
echo No se pudo registrar la camara. Cierra Podcam y las apps de video e intentalo de nuevo.
if /i "%~1"=="/q" exit /b 1
pause
exit /b 1
