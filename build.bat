@echo off
rem Nautilus build script (Windows). Requires Odin compiler on PATH or ODIN env var.
setlocal
set ODIN_CMD=odin
if not "%ODIN%"=="" set ODIN_CMD=%ODIN%

rem -o:speed matters: the LUT map loop is ~19x slower unoptimized.
rem The exe name is not cosmetic. Windows Game Bar matches running processes against a
rem Microsoft-shipped game list by file name, and "nautilus.exe" collides with an entry
rem there. A match makes Windows ask for the game overlay; on a machine without Xbox Game
rem Bar that request fails into the "ms-gamingoverlay" protocol prompt. Keep this name
rem naut-viewer.exe; never rename it to nautilus.exe.
set OUT=naut-viewer.exe
set RES=assets\nautilus.res

rem --- exe icon ---------------------------------------------------------------
rem The .res carries the Windows icon (Explorer, taskbar pin, Alt+Tab). It is
rem optional: if rc.exe is missing the build still produces a working exe, just
rem with the default icon, so a machine without the SDK is not blocked.
set RC_CMD=
if not "%RC%"=="" set RC_CMD=%RC%
if "%RC_CMD%"=="" (
  for /f "delims=" %%p in ('where rc.exe 2^>nul') do if not defined RC_CMD set RC_CMD=%%p
)
if "%RC_CMD%"=="" (
  for /d %%d in ("%ProgramFiles(x86)%\Windows Kits\10\bin\10.*") do (
    if exist "%%~d\x64\rc.exe" set RC_CMD=%%~d\x64\rc.exe
  )
)

set RES_ARG=
if not "%RC_CMD%"=="" (
  if exist assets\nautilus.ico (
    pushd assets
    "%RC_CMD%" /nologo /fo nautilus.res nautilus.rc
    if errorlevel 1 (
      popd
      echo build: rc.exe failed, continuing without an exe icon
    ) else (
      popd
      set RES_ARG=-resource:assets\nautilus.res
    )
  )
) else (
  echo build: rc.exe not found, skipping the exe icon
)

rem -subsystem:windows keeps Explorer from opening a console beside the
rem window. The CLI modes attach to the parent console themselves (see
rem cli_mode / windows_attach_parent_console in src/main.odin).
rem vendor/odui is the vendored copy of D:/Odin/ui (collection "odui"); the
rem relative collection path resolves from this repo root, where the build runs.
%ODIN_CMD% build src -o:speed -subsystem:windows -out:%OUT% -collection:odui=vendor\odui\src %RES_ARG% %*
if errorlevel 1 exit /b 1
endlocal
