' Starts the MewMew farm bridge hidden (no console window) with a restart loop.
' Registered once in HKCU\...\Run by install-bridge.ps1.
Dim fso, shell, here, cmd
Set fso = CreateObject("Scripting.FileSystemObject")
Set shell = CreateObject("WScript.Shell")
here = fso.GetParentFolderName(WScript.ScriptFullName)
cmd = "cmd.exe /c """ & here & "\supervise-bridge.cmd"""
shell.Run cmd, 0, False
