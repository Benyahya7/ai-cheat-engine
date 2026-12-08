@echo off
REM build-dll.bat — builds windows\memory_engine.dll from memory_engine.cpp.
REM Needs: Visual Studio Build Tools 2022 (vcvars64.bat) + Capstone 5.0.6
REM static lib. Set CAPSTONE_DIR to your Capstone checkout (default
REM C:\capstone). The built DLL is copied to windows\memory_engine.dll,
REM which is what `flutter build windows` installs next to the exe.
setlocal
if "%CAPSTONE_DIR%"=="" set CAPSTONE_DIR=C:\capstone
if not exist "%CAPSTONE_DIR%\build\Release\capstone.lib" (
  echo Capstone static lib not found at %CAPSTONE_DIR%\build\Release\capstone.lib
  echo Build Capstone 5.0.6 first (see README.md), or set CAPSTONE_DIR.
  exit /b 1
)
call "C:\Program Files (x86)\Microsoft Visual Studio\2022\BuildTools\VC\Auxiliary\Build\vcvars64.bat" || exit /b 1
cd /d %~dp0
cl.exe /LD /EHsc /O2 /MD /I "%CAPSTONE_DIR%\include" memory_engine.cpp "%CAPSTONE_DIR%\build\Release\capstone.lib" user32.lib ole32.lib gdiplus.lib shell32.lib || exit /b 1
copy /Y memory_engine.dll ..\memory_engine.dll || exit /b 1
echo DLL_BUILD_OK
