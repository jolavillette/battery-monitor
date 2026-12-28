# mk-shot-win.py <battery-monitor.ps1> <out.ps1> - test copy of the Windows monitor that draws its curves window into a
# PNG file and quits, the Windows counterpart of the Mac app's --shot. Run on a Windows laptop with a data folder apart,
# the installed monitor untouched:
#   set LOCALAPPDATA=<test dir>&& set BM_CURVESHOT=<file.png>&& set BM_CURVEDAY=bat&& powershell -NoProfile
#     -ExecutionPolicy Bypass -File out.ps1 -UiTest -Lang fr
# BM_CURVEDAY: "bat" for the battery chart, or yyyyMMdd for that day's chart. -UiTest skips the single-instance check.
# BM_NOW="<Wh> <V> <charge W>": the present state drawn on the battery chart instead of the measured one.
# BM_MAINSHOT=<file.png> instead draws the main window with its details unfolded, and the settings window into
# <file>-settings.png.
# The start-up scans (one-time migrations, learning from the logs) run before the picture, on the test folder's data;
# the copy prints the calibration's charge voltage and current first. Use a copy of real data
# (%LOCALAPPDATA%\BatteryMonitor) as the test folder, never the folder itself.
import sys
src, out = sys.argv[1], sys.argv[2]
t = open(src, encoding='utf-8-sig').read().replace('\r\n', '\n')
a = "if ($UiTest) { PowerToForm; Tick; 'ui ok:"
assert t.count(a) == 1, a
# The copy must not drive the laptop's battery saver: its own settings and level could start or stop the real charge.
c = "function ConsSet([bool]$on) { try {"
assert t.count(c) == 1, c
t = t.replace(c, "function ConsSet([bool]$on) { return; try {")
blk = r'''if ($env:BM_MAINSHOT) {
  $App.details = $true; $form.Opacity = 0; $form.Show(); ShowDetails; Tick; $form.Refresh(); [Windows.Forms.Application]::DoEvents()
  $bmp = New-Object Drawing.Bitmap $form.Width, $form.Height; $form.DrawToBitmap($bmp, (New-Object Drawing.Rectangle 0, 0, $form.Width, $form.Height))
  $bmp.Save($env:BM_MAINSHOT)
  $sform.Opacity = 0; $sform.Show(); SetLayout; $sform.Refresh(); [Windows.Forms.Application]::DoEvents()
  $bmp = New-Object Drawing.Bitmap $sform.Width, $sform.Height; $sform.DrawToBitmap($bmp, (New-Object Drawing.Rectangle 0, 0, $sform.Width, $sform.Height))
  $bmp.Save(($env:BM_MAINSHOT -replace '\.png$', '-settings.png')); 'shot main ' + $lUpd.Text; [Environment]::Exit(0) }
if ($env:BM_CURVESHOT) {
  'cal charge_V: ' + (($script:cal.charge_V | ForEach-Object { Inv '{0:N2}' $_ }) -join ' ')
  'cal charge_A: ' + (($script:cal.charge_A | ForEach-Object { Inv '{0:N2}' $_ }) -join ' ')
  CurvesOpen
  for ($q = 0; $q -lt $script:curItems.Count; $q++) { if ($script:curItems[$q][0] -eq $env:BM_CURVEDAY -or ($env:BM_CURVEDAY -ne 'bat' -and [string]$script:curItems[$q][1] -like ('*' + $env:BM_CURVEDAY + '*.csv'))) { $gSel.SelectedIndex = $q; break } }
  if ($env:BM_CURVEDAY -eq 'bat') { Tick }
  if ($env:BM_NOW) { $w = $env:BM_NOW.Split(' '); $ic = [Globalization.CultureInfo]::InvariantCulture; $script:acWh = [double]::Parse($w[0], $ic); $script:nowV = [double]::Parse($w[1], $ic); $script:nowPc = [double]::Parse($w[2], $ic) }
  ShowCurves; $gform.Refresh(); $bmp = New-Object Drawing.Bitmap $gform.Width, $gform.Height
  $gform.DrawToBitmap($bmp, (New-Object Drawing.Rectangle 0, 0, $gform.Width, $gform.Height)); $bmp.Save($env:BM_CURVESHOT)
  'shot ' + $gSel.Text; [Environment]::Exit(0) }
'''
t = t.replace(a, blk + a)
open(out, 'w', encoding='utf-8-sig', newline='\r\n').write(t)
print(out)
