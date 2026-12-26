' Starts battery-monitor.ps1 with no console window; arguments are passed on (-Tray for the logon shortcut).
Set sh = CreateObject("WScript.Shell")
d = CreateObject("Scripting.FileSystemObject").GetParentFolderName(WScript.ScriptFullName)
a = ""
For Each x In WScript.Arguments
  a = a & " " & x
Next
sh.Run "powershell.exe -Sta -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & d & "\battery-monitor.ps1""" & a, 0, False
