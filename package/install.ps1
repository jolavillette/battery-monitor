# install.ps1 - installs the battery monitor for the current user (no administrator rights): program files in
# %LOCALAPPDATA%\Programs\BatteryMonitor, shortcuts in the Start menu and on the desktop, optionally at logon (window
# hidden in the notification area). Running it again updates the program; calibrations and logs
# (%LOCALAPPDATA%\BatteryMonitor) are never touched. -Quiet: no question, no launch; -TestRoot <dir>: everything under <dir>.
param([switch]$Quiet, [switch]$Startup, [string]$TestRoot)
$here = Split-Path -Parent $MyInvocation.MyCommand.Path   # Windows 7 (PowerShell 2.0) has no PSScriptRoot
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
$fr = (Get-UICulture).TwoLetterISOLanguageName -eq 'fr'
$title = if ($fr) { 'Moniteur de batterie' } else { 'Battery monitor' }
function Say($f, $e, $buttons = 'OK', $icon = 'Information') { $t = if ($fr) { $f } else { $e }; if ($Quiet) { Write-Output $t; return 'Yes' }; return [string][Windows.Forms.MessageBox]::Show($t, $title, $buttons, $icon) }
if ($TestRoot) { $dst = Join-Path $TestRoot 'app'; $progs = Join-Path $TestRoot 'programs'; $desk = Join-Path $TestRoot 'desktop'; $boot = Join-Path $TestRoot 'startup'; foreach ($d in $progs, $desk, $boot) { New-Item -ItemType Directory $d -Force | Out-Null } }
else { $dst = Join-Path $env:LOCALAPPDATA 'Programs\BatteryMonitor'; $progs = [Environment]::GetFolderPath('Programs'); $desk = [Environment]::GetFolderPath('Desktop'); $boot = [Environment]::GetFolderPath('Startup') }
try {
  if (-not (Get-WmiObject Win32_Battery)) { Say "Aucune batterie détectée : ce moniteur est fait pour les ordinateurs portables." "No battery found: this monitor is for laptops." 'OK' 'Error' | Out-Null; exit 1 }
  # An update replaces a running copy: stop it first (the data folder keeps the calibrations).
  Get-WmiObject Win32_Process -Filter "Name='powershell.exe'" | Where-Object { $_.CommandLine -and $_.CommandLine.Contains("$dst\battery-monitor.ps1") } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
  New-Item -ItemType Directory $dst -Force | Out-Null
  foreach ($f in 'battery-monitor.ps1', 'start.vbs', 'battery.ico', 'uninstall.ps1', 'LISEZMOI.txt', 'README.txt', 'VERSION.txt') { if (Test-Path (Join-Path $here $f)) { Copy-Item (Join-Path $here $f) $dst -Force } }
  if (Get-Command Unblock-File -ErrorAction SilentlyContinue) { Get-ChildItem $dst | Unblock-File }   # not in PowerShell 2.0
  $sh = New-Object -ComObject WScript.Shell
  function Lnk($path, $target, $arguments, $desc) { $l = $sh.CreateShortcut($path); $l.TargetPath = $target; $l.Arguments = $arguments; $l.WorkingDirectory = $dst; $l.IconLocation = "$dst\battery.ico,0"; $l.Description = $desc; $l.Save() }
  $wscript = Join-Path $env:WINDIR 'System32\wscript.exe'; $run = '"' + "$dst\start.vbs" + '"'
  Lnk (Join-Path $progs "$title.lnk") $wscript $run $title
  Lnk (Join-Path $desk "$title.lnk") $wscript $run $title
  $un = if ($fr) { "$title - désinstaller" } else { "$title - uninstall" }
  Lnk (Join-Path $progs "$un.lnk") (Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe') ('-NoProfile -ExecutionPolicy Bypass -File "' + "$dst\uninstall.ps1" + '"') $un
  $atLogon = if ($Quiet) { [bool]$Startup } else { (Say "Lancer le moniteur à chaque ouverture de session ? (il se met dans la zone de notification, à côté de l'horloge)" "Start the monitor at each logon? (it goes to the notification area, next to the clock)" 'YesNo' 'Question') -eq 'Yes' }
  $lb = Join-Path $boot "$title.lnk"; if ($atLogon) { Lnk $lb $wscript ($run + ' -Tray') $title } elseif (Test-Path $lb) { Remove-Item $lb }
  if (-not $Quiet) { Start-Process $wscript $run }
  Say "Installé dans $dst.`nRaccourcis : menu Démarrer et bureau.`nPour une estimation juste, lance un étalonnage (bouton Étalonner...) quand tu as quelques heures." "Installed in $dst.`nShortcuts: Start menu and desktop.`nFor a right estimate, run a calibration (Calibrate... button) when you have a few hours." | Out-Null
} catch { Say ("L'installation a échoué : " + $_.Exception.Message) ("Installation failed: " + $_.Exception.Message) 'OK' 'Error' | Out-Null; exit 1 }
