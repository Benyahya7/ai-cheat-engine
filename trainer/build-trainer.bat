@echo off
REM build-trainer.bat — builds windows\trainer.exe from trainer_template.cpp.
REM Needs: Visual Studio Build Tools 2022 (vcvars64.bat). The trainer loads
REM memory_engine.dll at runtime (LoadLibrary/GetProcAddress), so no
REM link-time dependency on the DLL. The built exe is copied to
REM windows\trainer.exe, which is what `flutter build windows` installs
REM next to the app exe.
setlocal
call "C:\Program Files (x86)\Microsoft Visual Studio\2022\BuildTools\VC\Auxiliary\Build\vcvars64.bat" || exit /b 1
cd /d %~dp0
cl.exe /EHsc /O2 /MD /Fe:trainer.exe trainer_template.cpp user32.lib gdi32.lib shell32.lib || exit /b 1
copy /Y trainer.exe ..\windows\trainer.exe || exit /b 1
echo TRAINER_BUILD_OK
