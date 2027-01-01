@echo off
chcp 65001 >nul
set "INSTALL_DIR=%LOCALAPPDATA%\DeskCraft"
if not exist "%INSTALL_DIR%" mkdir "%INSTALL_DIR%"
copy /Y "%~dp0deskcraft-agent-windows-x86_64.exe" "%INSTALL_DIR%\deskcraft-agent.exe" >nul
echo [1/3] Installed DeskCraft v1.0.1 to %INSTALL_DIR%\deskcraft-agent.exe

netsh advfirewall firewall show rule name="DeskCraft Host 17900" >nul 2>&1
if errorlevel 1 (
  netsh advfirewall firewall add rule name="DeskCraft Host 17900" dir=in action=allow protocol=TCP localport=17900 >nul 2>&1
)
echo [2/3] Firewall TCP 17900 rule checked

powershell -NoProfile -Command "$ws=New-Object -ComObject WScript.Shell; $sc=$ws.CreateShortcut([Environment]::GetFolderPath('Desktop')+'\DeskCraft Host.lnk'); $sc.TargetPath='%INSTALL_DIR%\deskcraft-agent.exe'; $sc.Arguments='--port 17900'; $sc.WorkingDirectory='%INSTALL_DIR%'; $sc.Save()" >nul 2>&1
echo [3/3] Created Desktop shortcut (with --port 17900): DeskCraft Host.lnk
echo.
echo Starting DeskCraft Host Agent v1.0.1...
"%INSTALL_DIR%\deskcraft-agent.exe" --port 17900
pause
