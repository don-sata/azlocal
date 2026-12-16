@echo off
setlocal

rem =====================================================================
rem  azlocal - levanta el dashboard local (server.ps1)
rem
rem  Uso:
rem    start-azlocal.bat                  puerto 8080 + abre el navegador
rem    start-azlocal.bat 9000             puerto 9000
rem    start-azlocal.bat 9000 nobrowser   sin abrir el navegador
rem
rem  Requisito: 'az login' hecho previamente.
rem =====================================================================

set "ROOT=%~dp0"
set "PORT=%~1"
if "%PORT%"=="" set "PORT=8080"

if not exist "%ROOT%server.ps1" (
    echo No se encontro server.ps1 junto a este .bat.
    echo Ruta esperada: %ROOT%server.ps1
    pause
    exit /b 1
)

rem PowerShell 7 si esta instalado; si no, Windows PowerShell 5.1.
set "PS=pwsh.exe"
where /q pwsh.exe || set "PS=powershell.exe"

rem Aviso temprano: sin la CLI de Azure el server arranca igual, pero los
rem endpoints /api/* responden ok:false.
where /q az || echo [aviso] No se encontro 'az' en el PATH.

echo.
echo   azlocal  ^|  http://localhost:%PORT%/
echo   Motor    ^|  %PS%
echo   Ctrl+C para detener.
echo.

if /i not "%~2"=="nobrowser" (
    start "" /b cmd /c "ping -n 3 127.0.0.1 >nul & start http://localhost:%PORT%/"
)

"%PS%" -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%ROOT%server.ps1" -Port %PORT%
set "CODE=%ERRORLEVEL%"

if not "%CODE%"=="0" (
    echo.
    echo   El servidor termino con codigo %CODE%.
    echo   Si fue por permisos del listener, ejecuta una vez como administrador:
    echo     netsh http add urlacl url=http://localhost:%PORT%/ user=%%USERNAME%%
    echo.
    pause
)

endlocal & exit /b %CODE%
