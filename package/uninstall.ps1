# uninstall.ps1 - removes the battery monitor installed by install.ps1 (program, shortcuts). The calibrations and logs in
# %LOCALAPPDATA%\BatteryMonitor are removed only if the user says so. -Quiet: no question (data kept); -TestRoot as install.ps1.
param([switch]$Quiet, [string]$TestRoot)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
$fr = (Get-UICulture).TwoLetterISOLanguageName -eq 'fr'
$title = if ($fr) { 'Moniteur de batterie' } else { 'Battery monitor' }
function Say($f, $e, $buttons = 'OK', $icon = 'Information') { $t = if ($fr) { $f } else { $e }; if ($Quiet) { Write-Output $t; return 'No' }; return [string][Windows.Forms.MessageBox]::Show($t, $title, $buttons, $icon) }
if ($TestRoot) { $dst = Join-Path $TestRoot 'app'; $progs = Join-Path $TestRoot 'programs'; $desk = Join-Path $TestRoot 'desktop'; $boot = Join-Path $TestRoot 'startup'; $data = Join-Path $TestRoot 'data' }
else { $dst = Join-Path $env:LOCALAPPDATA 'Programs\BatteryMonitor'; $progs = [Environment]::GetFolderPath('Programs'); $desk = [Environment]::GetFolderPath('Desktop'); $boot = [Environment]::GetFolderPath('Startup'); $data = Join-Path $env:LOCALAPPDATA 'BatteryMonitor' }
if (-not $Quiet -and (Say "Désinstaller le moniteur de batterie ?" "Uninstall the battery monitor?" 'YesNo' 'Question') -ne 'Yes') { exit }
Get-WmiObject Win32_Process -Filter "Name='powershell.exe'" | Where-Object { $_.CommandLine -and $_.CommandLine.Contains("$dst\battery-monitor.ps1") } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
foreach ($n in "$title.lnk", 'Moniteur de batterie - désinstaller.lnk', 'Battery monitor - uninstall.lnk') { foreach ($d in $progs, $desk, $boot) { $p = Join-Path $d $n; if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p } } }
# Battery saver (Lenovo conservation mode) turned on by the monitor: normal charging again, through the same driver.
try { $sj = Join-Path $data 'settings.json'
      if ((Test-Path $sj) -and [IO.File]::ReadAllText($sj) -match '"conserve"\s*:\s*true') {
        Add-Type -Namespace BatteryMonitorUninstall -Name Energy -MemberDefinition '[DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern System.IntPtr CreateFile(string n, uint a, uint s, System.IntPtr sa, uint c, uint f, System.IntPtr t); [DllImport("kernel32.dll")] static extern bool DeviceIoControl(System.IntPtr h, uint code, byte[] ib, int isz, byte[] ob, int osz, out int ret, System.IntPtr ov); [DllImport("kernel32.dll")] static extern bool CloseHandle(System.IntPtr h); public static void Off() { System.IntPtr h = CreateFile(@"\\.\EnergyDrv", 0xC0000000, 3, System.IntPtr.Zero, 3, 0, System.IntPtr.Zero); if (h == new System.IntPtr(-1)) return; int r; DeviceIoControl(h, 0x831020F8, new byte[] { 5 }, 1, new byte[4], 4, out r, System.IntPtr.Zero); CloseHandle(h); }'
        [BatteryMonitorUninstall.Energy]::Off() } } catch {}
if (Test-Path $dst) { Remove-Item $dst -Recurse -Force }
$wipe = (Say "Effacer aussi les étalonnages et les journaux ($data) ? Garde-les si tu réinstalles plus tard." "Also delete the calibrations and logs ($data)? Keep them if you reinstall later." 'YesNo' 'Question') -eq 'Yes'
if ($wipe -and (Test-Path $data)) { Remove-Item $data -Recurse -Force }
Say "Désinstallé." "Uninstalled." | Out-Null
