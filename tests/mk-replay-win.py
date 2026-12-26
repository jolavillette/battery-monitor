# mk-replay-win.py <battery-monitor.ps1> <out.ps1> - test copy of the Windows monitor that replays a day of its own log
# (time, V, discharge W, charge W, on mains) through Tick, at the log's times, as the Mac app's --replay does.
# Run on a Windows laptop, in a folder of its own, data folder apart, the installed monitor untouched:
#   set LOCALAPPDATA=<test dir>&& set BM_REPLAYLOG=<battery-yyyyMMdd.csv>&& powershell -NoProfile -ExecutionPolicy Bypass -File out.ps1 -UiTest
# -UiTest skips the single-instance check. The battery id is "TEST" (copy a calibration with that id into the data
# folder). BM_FAKECONS=<level> fakes a Lenovo battery saver set to that level (60/70/80); without it the saver is absent.
# Alarm and sounds are off. Prints each change of the big line or of the charge note, the time to full every 10 min,
# then the learned charge of the history, the discharges and charges learned, the health line and the calibration in use. Its variables start with rp_: PowerShell names ignore case, $ln would be $lN.
import sys
src, out = sys.argv[1], sys.argv[2]
t = open(src, encoding='utf-8-sig').read().replace('\r\n', '\n')
def ins_after(a, b):
    global t
    assert t.count(a) == 1, a; t = t.replace(a, a + b)
def ins_before(a, b):
    global t
    assert t.count(a) == 1, a; t = t.replace(a, b + a)
ins_after("$ErrorActionPreference = 'Stop'\n", r'''$script:replayClock = $null; $script:replaySample = $null
function Get-Date { if ($null -ne $script:replayClock -and $args.Count -eq 0) { return $script:replayClock }; Microsoft.PowerShell.Utility\Get-Date @args }
''')
ins_before("$st0 = GetState\n", r'''function ReadBattery { $script:replaySample }
function BatteryId { 'TEST' }
if ($env:BM_FAKECONS) { $script:fakeCons = $false; $App.conserve = $true; $App.consLevel = [int]$env:BM_FAKECONS
  function ConsRead { $script:fakeCons }; function ConsSet([bool]$on) { $script:fakeCons = $on; $script:consOn = $on } }
else { function ConsRead { $null } }
$script:batId = 'TEST'; $script:cal = LoadCalibration; $App.alarm = $false; $App.fullSound = $false
''')
ins_before("if ($UiTest) { PowerToForm; Tick; 'ui ok:", r'''if ($env:BM_REPLAYLOG) {
  $rp_day = [regex]::Match($env:BM_REPLAYLOG, '\d{8}').Value; $rp_shown = ''; $rp_ic = [Globalization.CultureInfo]::InvariantCulture
  foreach ($rp_line in @(Get-Content $env:BM_REPLAYLOG | Select-Object -Skip 1)) { $rp_a = $rp_line.Split(','); if ($rp_a.Count -ne 5) { continue }
    $rp_t = [datetime]::ParseExact($rp_day + ' ' + $rp_a[0], 'yyyyMMdd HH:mm:ss', $rp_ic); $script:replayClock = $rp_t
    $rp_v = [double]::Parse($rp_a[1], $rp_ic); $rp_pd = [double]::Parse($rp_a[2], $rp_ic); $rp_pc = [double]::Parse($rp_a[3], $rp_ic); $rp_ac = $rp_a[4] -eq '1'
    $script:replaySample = New-Object PSObject -Property @{ T = $rp_t; V = $rp_v; Pd = $rp_pd; Pc = $rp_pc; Ac = $rp_ac; Dis = -not $rp_ac; Rem = 0.0 }
    Tick
    $rp_cn = ChargeNote (ConsTarget)
    $rp_ln = if ($script:learn) { ' | learn x0 {0:N2} in {1:N1} Wh out {2:N1} Wh' -f [double]$script:learn.x0, [double]$script:learn.inWh, [double]$script:learn.outWh } else { '' }
    $rp_key = $lA.Text.Substring(0, [math]::Min(8, $lA.Text.Length)) + '|' + $rp_cn + '|' + [bool]$script:learn
    if ($rp_key -ne $rp_shown -or ($rp_ac -and $rp_pc -ge 0.3 -and ($rp_t.Minute % 10) -eq 0 -and $rp_t.Second -lt 15)) { $rp_shown = $rp_key; '{0} {1:N2} V {2:N1} W ac {3}: {4} | {5}{6}' -f $rp_a[0], $rp_v, $rp_pc, [int]$rp_ac, $lA.Text, $rp_cn, $rp_ln }
  }
  $rp_hh = LoadHistory; $rp_h = @($rp_hh | Where-Object { [string]$_.battery -eq 'TEST' -and -not $_.top }) | Select-Object -Last 1
  $rp_cw = if ($rp_h.charge_W) { (@($rp_h.charge_W) | ForEach-Object { '{0:N1}' -f [double]$_ }) -join ' ' } else { '-' }
  'history: charge_eff {0} full_V {1} charge_W {2}' -f $(if ($rp_h.charge_eff) { '{0:N2}' -f [double]$rp_h.charge_eff } else { '-' }), $(if ($rp_h.full_V) { '{0:N2}' -f [double]$rp_h.full_V } else { '-' }), $rp_cw
  'calibration: charge_W {0}, learn running: {1}, PowerShell {2}' -f $(if ($script:cal.charge_W) { 'yes' } else { 'no' }), [bool]$script:learn, $PSVersionTable.PSVersion.Major
  $rp_sg = LoadSegs; 'discharges: ' + (($rp_sg | Where-Object { [string]$_.src -ne 'charge' } | ForEach-Object { '{0}-{1} k {2} w {3} r {4} steps {5} p {6}' -f ([string]$_.start).Substring(0, 16), ([string]$_.end).Substring(11, 5), $(if ($null -ne $_.k) { '{0:N3}' -f [double]$_.k } else { '-' }), $(if ($null -ne $_.w) { '{0:N2}' -f [double]$_.w } else { '-' }), $(if ($null -ne $_.r) { '{0:N2}' -f [double]$_.r } else { '-' }), $_.rn, $(if ($null -ne $_.p) { '{0:N1}' -f [double]$_.p } else { '-' }) }) -join '; ')
  'charges: ' + (($rp_sg | Where-Object { [string]$_.src -eq 'charge' } | ForEach-Object { '{0}-{1} k {2} w {3} x {4} p {5}' -f ([string]$_.start).Substring(0, 16), ([string]$_.end).Substring(11, 5), $(if ($null -ne $_.k) { '{0:N3}' -f [double]$_.k } else { '-' }), $(if ($null -ne $_.w) { '{0:N2}' -f [double]$_.w } else { '-' }), $(if ($null -ne $_.x) { '{0:N2}' -f [double]$_.x } else { '-' }), $(if ($null -ne $_.p) { '{0:N1}' -f [double]$_.p } else { '-' }) }) -join '; ')
  'health: ' + ($script:healthStr -replace "`n", ' | ')
  'in use: {0:N2} Wh, {1:N2} ohm | note: {2}' -f [double]$script:cal.energy_Wh, [double]$script:cal.r_ohm, ((NoteText) -replace "`n", ' | ')
  $rp_hh2 = LoadHistory; $rp_hl = if ($rp_hh2.Count) { $rp_hh2[$rp_hh2.Count - 1] } else { $null }; if ($rp_hl) { 'last run: {0} {1:N2} Wh, mean {2:N2} W, {3} min' -f $rp_hl.date, [double]$rp_hl.energy_Wh, [double]$rp_hl.mean_W, $rp_hl.minutes }
  $rp_el = Join-Path $Dir 'errors.log'; if (Test-Path $rp_el) { 'errors:'; Get-Content $rp_el }
  exit
}
''')
open(out, 'w', encoding='utf-8-sig', newline='\r\n').write(t)
print(out)
