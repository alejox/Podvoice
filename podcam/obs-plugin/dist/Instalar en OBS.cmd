@echo off
rem Instala el plugin Podcam en OBS (Windows). Cierra OBS antes de ejecutarlo.
set "DEST=%ProgramData%\obs-studio\plugins\podcam-obs"
xcopy /E /I /Y "%~dp0podcam-obs" "%DEST%" >nul
if errorlevel 1 (
  echo No se pudo copiar el plugin. Cierra OBS e intentalo de nuevo.
) else (
  echo Plugin Podcam instalado. Abre OBS: Fuentes ^> + ^> Podcam, y el menu Docks ^> Podcam.
)
pause
