@echo off
rem Nautilus packaging (Windows). Produces dist\nautilus-<version>.zip
rem containing the exe and a short README.
setlocal enabledelayedexpansion

set ROOT=%~dp0
set DIST=%ROOT%dist
set STAGE=%DIST%\nautilus

rem Version: the git short hash, or "dev" outside a repo. Override with
rem `package.bat 1.2.0`.
set VERSION=%~1
if "%VERSION%"=="" (
  for /f "delims=" %%h in ('git -C "%ROOT%." rev-parse --short HEAD 2^>nul') do set VERSION=%%h
)
if "%VERSION%"=="" set VERSION=dev

set ZIP=%DIST%\nautilus-%VERSION%.zip

rem --- build ------------------------------------------------------------------
call "%ROOT%build.bat"
if errorlevel 1 (
  echo package: build failed
  exit /b 1
)
if not exist "%ROOT%naut-viewer.exe" (
  echo package: naut-viewer.exe missing after build
  exit /b 1
)

rem --- stage ------------------------------------------------------------------
if exist "%STAGE%" rd /s /q "%STAGE%"
mkdir "%STAGE%" 2>nul
if not exist "%STAGE%" (
  echo package: cannot create %STAGE%
  exit /b 1
)

copy /y "%ROOT%naut-viewer.exe" "%STAGE%\" >nul

> "%STAGE%\README.txt" (
  echo Nautilus %VERSION%
  echo.
  echo Double-click naut-viewer.exe to start.
  echo.
  echo Keep the file name: Windows' Game Bar matches game names by file name,
  echo and renaming this to nautilus.exe makes it ask for Xbox Game Bar.
  echo.
  echo Windows 10 or newer, 64-bit.
)

rem --- zip --------------------------------------------------------------------
rem Compress-Archive ships with PowerShell 5 (Windows 10), so there is no
rem dependency on an external zip tool.
if exist "%ZIP%" del /q "%ZIP%"
powershell -NoProfile -Command ^
  "Compress-Archive -Path '%STAGE%\*' -DestinationPath '%ZIP%' -CompressionLevel Optimal -Force"
if errorlevel 1 (
  echo package: Compress-Archive failed
  exit /b 1
)
if not exist "%ZIP%" (
  echo package: %ZIP% was not produced
  exit /b 1
)

for %%z in ("%ZIP%") do echo package: %%z  (%%~zz bytes)

rd /s /q "%STAGE%"
endlocal
