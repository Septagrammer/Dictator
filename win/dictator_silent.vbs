' Silent launcher for Dictator: no console window, no taskbar entry.
' Used both for manual launches and for autostart via shell:startup.
Set WshShell = CreateObject("WScript.Shell")
WshShell.CurrentDirectory = "D:\iCloudDrive\dictator-win"
WshShell.Run "cmd /c set ""PYTHONPATH=src"" && "".venv\Scripts\pythonw.exe"" -m dictator", 0, False
