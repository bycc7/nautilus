@echo off
REM Nautilus patch: compile the vendored ui.hlsl into the #load-ed .dxbc blobs.
REM Run this after ANY edit to src\gpu\shaders\ui.hlsl, otherwise the binary
REM keeps using the stale precompiled bytecode (the default path at runtime).
setlocal
set SRC=src\gpu\shaders\ui.hlsl
set OUT=src\gpu\shaders

set FXC=
where fxc.exe >nul 2>nul && set FXC=fxc.exe
if not defined FXC (
  for /f "delims=" %%D in ('where /R "%ProgramFiles(x86)%\Windows Kits\10\bin" fxc.exe 2^>nul') do (
    echo(%%D | findstr /i /c:"\x64\fxc.exe" >nul && set "FXC=%%D"
  )
)
if not defined FXC (
  echo fxc.exe not found; install the Windows SDK or put its x64 fxc.exe on PATH
  exit /b 1
)

"%FXC%" /nologo /T vs_5_0 /E vs_main /O3 /Fo "%OUT%\ui_vs.dxbc" "%SRC%" || exit /b 1
"%FXC%" /nologo /T ps_5_0 /E ps_main /O3 /Fo "%OUT%\ui_ps.dxbc" "%SRC%" || exit /b 1
echo shaders compiled: %OUT%\ui_vs.dxbc %OUT%\ui_ps.dxbc
