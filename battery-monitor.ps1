# battery-monitor.ps1 - battery voltage, time left before the battery cuts the power, and when to shut down.
# For laptops whose battery gauge (the Windows percentage) cannot be trusted. Windows 7 to 11 (PowerShell 2.0 to 5.1),
# nothing to install. English or French, following the Windows display language (-Lang en|fr to force it).
# The estimate uses a calibration: one full discharge recorded by the app (guided, button "Calibrate..."):
# voltage -> energy left; time left = energy left / current power; near the end the voltage slope is used too.
# The voltage read under load is first moved to the calibration's mean power (internal resistance from the record),
# so the energy left and its percentage of the usable capacity do not jump when the load changes.
# Minimising the window puts it in the taskbar; the tray icon shows the level, a click on it hides or shows the window.
# Details > Settings...: language, alarm, logon, battery saver, updates. Details > Curves...: one day of the log (voltage, discharge and charge power) and the battery by energy stored (mean
# discharge and charge voltage, charge power and current), with a few lines under each chart. Developer guide: DEVELOPMENT.md.
# Lenovo IdeaPad and Legion: battery saver on mains (charging stops at 60, 70 or 80 %), through Lenovo's energy driver.
# Any laptop: before its first calibration (or after a battery change) the figures come from the Windows gauge.
# Needs a battery that reports its voltage and discharge power (check with -Once). Two-battery laptops: first one only.
# Every calibration adds to the earlier ones of the same battery (calibration-history.json): calibration.json combines
# them, recent ones weighing more (half weight every 60 days, the battery ages), and its end tells how far the estimate
# used until then was off on the new discharge.
# Files: %LOCALAPPDATA%\BatteryMonitor (calibration.json, calibration-history.json, calibration-state.json, calibration-run*.csv, logs\).
# Test options: -Once (one reading, console), -PowerDump (Windows power settings), -Replay <csv> (replays a recorded discharge),
# -BuildCalibration <csv> (builds a calibration file from a recorded discharge, written next to the script), with
# -ChargeLog <csv> (the charge that followed that discharge's cut: full-battery voltage, charge efficiency, charge profile);
# -ChargeLog <csv> -RunDate yyyy-MM-dd alone adds that charge's profile to the history entry of that date, then combines.
# The <csv> of -Replay, -BuildCalibration and -ChargeLog comes from an external logger that polls the laptop: columns time
# (HH:mm:ss, the logger's clock), time_laptop ("unreachable" when the laptop did not answer), voltage_mV, discharge_mW,
# charge_mW.
# -Tray starts with the window hidden in the notification area (used by the logon shortcut of the installer).
# -Update check|install: the update check or install run by the window in a child process (see "updates").
param([switch]$Once, [switch]$PowerDump, [switch]$UiTest, [Alias('Tray')][switch]$StartInTray, [string]$Replay, [string]$BuildCalibration, [string]$ChargeLog, [string]$RunDate, [ValidateSet('', 'check', 'install')][string]$Update = '', [int]$WaitPid = 0, [ValidateSet('', 'en', 'fr')][string]$Lang = '')

$ErrorActionPreference = 'Stop'
$AppVersion = 'dev'   # set by make-package.sh
$Dir = Join-Path $env:LOCALAPPDATA 'BatteryMonitor'
$CalFile = Join-Path $Dir 'calibration.json'
$StateFile = Join-Path $Dir 'calibration-state.json'
$RunFile = Join-Path $Dir 'calibration-run.csv'
$HistFile = Join-Path $Dir 'calibration-history.json'
$ChargeFile = Join-Path $Dir 'charge-state.json'
$LogDir = Join-Path $Dir 'logs'
$SampleSec = 15
$EstWin = 12   # samples behind the energy estimate (3 min): voltage and power are not read at the same instant
foreach ($d in $Dir, $LogDir) { if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d | Out-Null } }

# ---------------------------------------------------------------- Windows 7
# Windows 7 comes with PowerShell 2.0 on .NET 3.5, and the same script runs there: WMI rather than CIM, no JSON cmdlets
# (the reader and writer below, C# 3), no [ordered] or [pscustomobject] literals, no -Raw. PowerShell 2.0 also gives no
# .Count on a single object (wrap it in @()), no property of the items through a list ($list.V), and runs a foreach
# over $null once.
$Self = $MyInvocation.MyCommand.Path; $Here = Split-Path -Parent $Self
function ReadText([string]$f) { [IO.File]::ReadAllText($f) }
function BootTime { [Management.ManagementDateTimeConverter]::ToDateTime((Get-WmiObject Win32_OperatingSystem).LastBootUpTime) }
Add-Type -TypeDefinition @'
using System; using System.Collections; using System.Globalization; using System.Management.Automation; using System.Text;
namespace BatteryMonitor {
  // JSON for PowerShell 2.0 to 5.1. Objects are read as PowerShell objects (note properties), arrays as object[], whole
  // numbers as int (long past int), others as double. Written: dictionaries and PowerShell objects as objects, other
  // lists as arrays, dates in ISO 8601, indented by 2.
  public static class Json {
    public static object Parse(string s) { int i = 0; object v = Val(s, ref i); Ws(s, ref i); if (i < s.Length) throw Bad(i); return v; }
    static Exception Bad(int i) { return new FormatException("JSON: unexpected text at character " + i); }
    static void Ws(string s, ref int i) { while (i < s.Length && char.IsWhiteSpace(s[i])) i++; }
    static char Next(string s, ref int i) { Ws(s, ref i); if (i >= s.Length) throw Bad(i); return s[i++]; }
    static object Val(string s, ref int i) {
      char c = Next(s, ref i);
      if (c == '{') {
        PSObject o = new PSObject(); Ws(s, ref i); if (i < s.Length && s[i] == '}') { i++; return o; }
        while (true) {
          if (Next(s, ref i) != '"') throw Bad(i - 1); string k = Str(s, ref i); if (Next(s, ref i) != ':') throw Bad(i - 1);
          object v = Val(s, ref i); if (o.Properties[k] != null) o.Properties.Remove(k); o.Properties.Add(new PSNoteProperty(k, v));
          c = Next(s, ref i); if (c == '}') return o; if (c != ',') throw Bad(i - 1);
        }
      }
      if (c == '[') {
        ArrayList a = new ArrayList(); Ws(s, ref i); if (i < s.Length && s[i] == ']') { i++; return a.ToArray(); }
        while (true) { a.Add(Val(s, ref i)); c = Next(s, ref i); if (c == ']') return a.ToArray(); if (c != ',') throw Bad(i - 1); }
      }
      if (c == '"') return Str(s, ref i);
      i--; if (Word(s, ref i, "true")) return true; if (Word(s, ref i, "false")) return false; if (Word(s, ref i, "null")) return null;
      int b = i; while (i < s.Length && "+-0123456789.eE".IndexOf(s[i]) >= 0) i++; if (i == b) throw Bad(i);
      string n = s.Substring(b, i - b); long l;
      if (n.IndexOfAny(new char[] { '.', 'e', 'E' }) < 0 && long.TryParse(n, NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture, out l)) { if (l >= int.MinValue && l <= int.MaxValue) return (int)l; return l; }
      return double.Parse(n, NumberStyles.Float, CultureInfo.InvariantCulture);
    }
    static bool Word(string s, ref int i, string w) { if (string.CompareOrdinal(s, i, w, 0, w.Length) != 0) return false; i += w.Length; return true; }
    static string Str(string s, ref int i) {
      StringBuilder sb = new StringBuilder();
      while (i < s.Length) {
        char c = s[i++]; if (c == '"') return sb.ToString(); if (c != '\\') { sb.Append(c); continue; }
        if (i >= s.Length) break; c = s[i++];
        switch (c) {
          case 'b': sb.Append('\b'); break; case 'f': sb.Append('\f'); break; case 'n': sb.Append('\n'); break; case 'r': sb.Append('\r'); break; case 't': sb.Append('\t'); break;
          case 'u': if (i + 4 > s.Length) throw Bad(i); sb.Append((char)Convert.ToInt32(s.Substring(i, 4), 16)); i += 4; break;
          default: sb.Append(c); break;
        }
      }
      throw Bad(i);
    }
    public static string Write(object v) { StringBuilder sb = new StringBuilder(); W(sb, v, 0); return sb.ToString(); }
    static void Nl(StringBuilder sb, int d) { sb.Append("\r\n"); sb.Append(' ', 2 * d); }
    static void Q(StringBuilder sb, string s) {
      sb.Append('"');
      foreach (char c in s) {
        if (c == '"' || c == '\\') { sb.Append('\\'); sb.Append(c); }
        else if (c == '\n') sb.Append("\\n"); else if (c == '\r') sb.Append("\\r"); else if (c == '\t') sb.Append("\\t");
        else if (c < ' ') sb.Append("\\u" + ((int)c).ToString("x4")); else sb.Append(c);
      }
      sb.Append('"');
    }
    static void W(StringBuilder sb, object v, int d) {
      PSObject p = v as PSObject; if (p != null && !(p.BaseObject is PSCustomObject)) { v = p.BaseObject; p = null; }
      if (v == null) { sb.Append("null"); return; }
      if (v is string || v is char || v is Enum) { Q(sb, v.ToString()); return; }
      if (v is bool) { sb.Append((bool)v ? "true" : "false"); return; }
      if (v is DateTime) { Q(sb, ((DateTime)v).ToString("o", CultureInfo.InvariantCulture)); return; }
      if (v is double || v is float) { double x = Convert.ToDouble(v, CultureInfo.InvariantCulture); sb.Append(double.IsNaN(x) || double.IsInfinity(x) ? "null" : x.ToString("R", CultureInfo.InvariantCulture)); return; }
      if (v is IConvertible) { sb.Append(((IConvertible)v).ToString(CultureInfo.InvariantCulture)); return; }
      bool first = true; IDictionary h = v as IDictionary;
      if (h != null || p != null) {
        sb.Append('{');
        if (h != null) foreach (DictionaryEntry e in h) { sb.Append(first ? "" : ","); first = false; Nl(sb, d + 1); Q(sb, e.Key.ToString()); sb.Append(": "); W(sb, e.Value, d + 1); }
        else foreach (PSPropertyInfo q in p.Properties) { sb.Append(first ? "" : ","); first = false; Nl(sb, d + 1); Q(sb, q.Name); sb.Append(": "); W(sb, q.Value, d + 1); }
        if (!first) Nl(sb, d); sb.Append('}'); return;
      }
      IEnumerable en = v as IEnumerable;
      if (en != null) { sb.Append('['); foreach (object x in en) { sb.Append(first ? "" : ","); first = false; Nl(sb, d + 1); W(sb, x, d + 1); } if (!first) Nl(sb, d); sb.Append(']'); return; }
      Q(sb, v.ToString());
    }
  }
}
'@
function FromJson([string]$s) { return ,([BatteryMonitor.Json]::Parse($s)) }
function ToJson($v) { [BatteryMonitor.Json]::Write($v) }

# ---------------------------------------------------------------- language
# The language: -Lang, else the setting chosen under Settings (settings.json "lang"), else the Windows display language.
if (-not $Lang) { try { $lj = FromJson (ReadText (Join-Path $Dir 'settings.json')); if (@('en', 'fr') -contains [string]$lj.lang) { $Lang = [string]$lj.lang } } catch {} }
if (-not $Lang) { $Lang = if ((Get-UICulture).TwoLetterISOLanguageName -eq 'fr') { 'fr' } else { 'en' } }
$Text = @{
 en = @{
  title = 'Battery monitor'; onac_charging = 'On mains, charging'; onac_full = 'On mains, battery full'; onac_idle = 'On mains, not charging'; full_big = 'Charge complete'
  ac_at = 'Time left worked out for {0:N1} W (the calibration''s mean).'; ac_atn = 'Time left worked out for {0:N1} W (the calibrations'' mean).'; big_charging = 'Charging'; big_idle = 'Not charging'; full_in = 'Full in {0}, at {1}'; empty_in = 'Empty in {0}, at {1}'
  ac_nocal = 'Time to full and time left on mains: available after the calibration.'; ch_unlearned = 'Time to full: learned at the next recharge started under 10 % and run to the end.'
  ch_unlearned_t = 'Time to full: learned at the next recharge started under 10 % and run up to {0} %.'; ch_learning = 'Time to full: being learned, let the charge run to the end without unplugging.'
  ch_learning_t = 'Time to full: being learned, let the charge run up to {0} % without unplugging.'
  details_show = 'Details ▼'; details_hide = 'Hide details ▲'; ver_full = 'Version {0}'; bat_rest = 'battery at rest'
  ac_draw = 'Windows does not show what the laptop itself draws.'
  ac_draw_ch = 'These figures are the battery''s charge; Windows does not show what the laptop itself draws.'
  left = 'Power cut around {0}'; shutdown_before = 'Shut down before {0}'; shutdown_now = 'SHUT DOWN NOW'
  note_cal = 'Calibrated {0}, cut-off at {1:N2} V.'; note_caln = 'Calibrated {1} times, last on {0}, cut-off at {2:N2} V.'; note_builtin = 'Built-in calibration for this battery ({0}).'
  note_cap0 = 'Usable capacity {0:N1} Wh.'
  note_seg = ' From {0} since the calibration, which gave {1:N1} Wh.'; seg_d1 = 'one discharge'; seg_dn = '{0} discharges'; seg_c1 = 'one charge'; seg_cn = '{0} charges'; seg_and = ' and '
  h_head = 'Health: {0}'; h_good = 'good'; h_fair = 'tired'; h_worn = 'worn'; h_none = 'not assessed yet (a charge run to full is needed)'
  h_cap = 'Capacity: {0:N0} % of new, {1}'; h_cap_ok = '(good shape: 80 % or more)'; h_eff = 'Charge efficiency: {0:N0} %, {1}'; h_eff_ok = '(good shape: 90 % or more)'
  h_slow = 'Fast charge up to {0:N0} %, {1}'; h_slow_ok = '(good shape: 70 to 85 %)'; h_gf0 = 'good'; h_gf1 = 'fair'; h_gf2 = 'worn'; h_gm0 = 'good'; h_gm1 = 'fair'; h_gm2 = 'low'
  h_r = 'Resistance: {0:N2} ohm, followed over time'; h_cyc = 'Cycles: {0}'
  h_evo = 'Since {0}: {1}'; h_evo_cap = 'capacity {0:N1} → {1:N1} Wh'; h_evo_r = 'resistance {0:N2} → {1:N2} ohm'; h_evo_slow = 'fast charge up to {0:N0} → {1:N0} %'; h_evo_wait = 'Trend: shown after a month of measurements'
  tray_show = 'Show'; tray_quit = 'Quit'
  note_none = 'Not calibrated: the figures come from the Windows gauge. Click Calibrate.'; note_changed = 'Battery changed since the calibration: figures from the Windows gauge. Click Calibrate.'
  note_calrun = 'Calibration in progress, step {0} of 5 (its window must stay open).'
  read_error = 'Cannot read the battery'; calibrate = 'Calibrate...'; cal_title = 'Battery calibration'
  btn_apply = 'Set them for me'; btn_cancel = 'Cancel calibration'; btn_close = 'Close'; btn_skip = 'Continue anyway'
  s0 = 'Calibrate the battery?'; btn_start = 'Start the calibration'
  s0_txt = "The calibration measures how much energy this battery really holds and the voltage at which it cuts the power, so that the time left is estimated right.`nIt takes several hours: a full charge, then a full discharge until the laptop switches itself off. This window must stay open the whole time (it can be minimised).`nYou can stop it at any time: close this window. Nothing is saved and the current calibration stays as it is."
  s1 = 'Step 1 of 5: charge to full'
  s1_txt = "Plug the charger in and leave the laptop on.`nThe step ends by itself when the battery stops charging (this can take one or two hours after the percentage says 100 %).`nIf the laptop limits the charge (conservation mode, 80 % limit), turn the limit off for the calibration.`nIf the charge never ends, 'Start now' goes on without waiting (a less precise calibration)."
  btn_now = 'Start now'
  now_q = "The battery is not full (Windows says {0} %). The calibration can start anyway, but it will only measure the battery from the level it has when you unplug down to the cut.`n`nWhat it changes:`nThe usable capacity is worked out from the Windows percentage at the unplug, so it is less sure.`nAbove that level the monitor cannot tell the levels apart: until the battery has come back down to it, it shows that level at most and a time left that is too short. Below it the estimate is right.`nThe charge efficiency is not learned from this calibration.`nA later calibration from a full battery corrects all this.`n`nStart now?"
  s1_live = 'Charger: {0}.  Charging: {1:N1} W.'
  s2 = 'Step 2 of 5: let the laptop run until the battery is empty'
  s2_txt = "On battery, Windows must neither sleep, hibernate nor shut down by itself, or the calibration would stop early.`nSet these to Never / Do nothing (Control Panel > Power Options > Change plan settings > Change advanced power settings), or click the button:"
  s2_item = '{0}: {1}'; ok = 'OK'; todo = 'to change'
  k_crit = 'Battery > Critical battery action (on battery)'; k_low = 'Battery > Low battery action (on battery)'
  k_sleep = 'Sleep > Sleep after (on battery)'; k_hib = 'Sleep > Hibernate after (on battery)'
  s2_fail = 'Could not change the settings (administrator rights may be needed): {0}'
  s3 = 'Step 3 of 5: unplug'
  s3_txt = "Close games and heavy programs. Keep the screen on and this window open.`nWhen you are ready, unplug the charger: the recording starts at once."
  s4 = 'Step 4 of 5: use the laptop until it switches itself off'
  s4_txt = "Use the laptop normally and lightly (web, office). Do not plug the charger back in.`nThe end is an abrupt power cut: save your work often and close important files before the end. Keep this window open."
  s4_live = 'Recording for {0}.  {1:N2} V, {2:N1} W, {3:N1} Wh used so far.'
  s4_plugged = "The charger was plugged in before the end: this calibration is incomplete.`nCancel it, or unplug again to go on."
  s5 = 'Step 5 of 5: done'
  s5_txt = "Calibration complete: {0} on battery at {1:N1} W on average, {2:N1} Wh, cut-off at {3:N2} V.`nRemember to restore your sleep settings if you want them back. Then let the laptop charge to full without unplugging it: that charge learns the charge efficiency."
  s5_nocut = "The discharge stopped with about {0:N1} Wh ({1:N0} %) still left according to the current calibration: Windows shut down or went to sleep rather than the battery cutting the power?`nCalibration not saved."
  s5_nopower = 'This battery does not report its discharge power: it cannot be calibrated.'
  s5_more1 = 'Combined with the earlier discharge of this battery: usable capacity {1:N1} Wh, internal resistance {2:N2} ohm.'
  s5_more = 'Combined with the {0} earlier discharges of this battery: usable capacity {1:N1} Wh, internal resistance {2:N2} ohm.'
  s5_err = 'On this discharge the estimate used until now was off by {0:N1} Wh on average ({1:N0} %), {2:N1} Wh at worst.'
  s5_partial = 'Partial calibration, started at {0:N0} % (Windows): usable capacity estimated at {1:N1} Wh.'; note_est = ' Estimated (partial calibration).'
  s5_bad = "The recording is too short or the voltage hardly moved ({0}, {1:N2} V drop): calibration not saved. Start again."
  cancelled = 'Calibration cancelled.'
  cons_set = 'Spare the battery on mains, stop charging at'; cons_once = 'Charge to 100 % this time'; cons_once_on = 'Charging to 100 %, until unplugged'
  held = 'Held at {0:N0} % (battery spared)'; held_x = 'Held at about {0} % (battery spared)'; to_level = 'To {2} % in {0}, at {1}'; cons_title = 'Spare the battery'
  cons_q = "The laptop stays plugged in and its battery has been full for 2 hours. A lithium battery wears more slowly when it does not stay full: 60 % is best, 80 % a good compromise (the level is chosen in Settings). The laptop keeps running on mains, the battery just stops charging above that level.`n`nBefore going on battery, 'Charge to 100 % this time' (under Details) fills it.`n`nKeep the battery at about {0} % while the laptop is plugged in?"
  cons_yes = 'Yes, keep it at {0} %'; cons_no = 'No, do not ask again'; cons_later = 'Later'
  btn_curves = 'Curves...'; cur_title = 'Battery curves'; cur_day = 'Day {0}: voltage and power'; cur_bat = 'Battery: voltage, power and current by energy stored'
  cur_vdis = 'Discharge voltage (mean)'; cur_vchg = 'Charge voltage (mean)'; cur_wchg = 'Charge power (mean)'; cur_achg = 'Charge current (mean)'; cur_a = 'Current (A)'; cur_v = 'Voltage (V)'; cur_w = 'Power (W)'; cur_pd = 'Discharge (W)'; cur_pc = 'Charge (W)'
  cur_time = 'Time'; cur_ewh = 'Energy in the battery (Wh)'; cur_none = 'No data'
  cur_x_day = 'The day as the app measured it: horizontally the time; vertically on the left the voltage; vertically on the right the power drawn from the battery and the charge power. No line while the machine slept or was off: nothing is known meanwhile.'
  cur_x_bat = 'Horizontally: the energy in the battery, from 0 at the cut-off to full. Vertically on the left, solid: the voltage during a discharge (black), at the mean power, and during a charge (red), at the mean current; the app reads the voltage and deduces the energy left. The gap between the two comes from the internal resistance: energy lost as heat. At the end of a charge the voltage is held at its maximum and the current falls. Vertically on the right, dashed: the charge power, current times voltage. Vertically on the far right, dotted: the charge current; flat while the charger gives all it can (fast charge), it falls as the battery fills. Each curve is the mean of what the app measured. The vertical line and its dots: the battery now.'
  cur_now = 'now: {0:N1} Wh, {1:N2} V'; cur_now_ch = 'now: {0:N1} Wh, {1:N2} V, {2:N1} W, {3:N2} A'
  btn_power = 'Power settings...'; pw_title = 'Windows power settings (this power plan)'
  pw_col_set = 'Setting'; pw_col_ac = 'On mains'; pw_col_dc = 'On battery'
  pw_sleep = 'Sleep after (minutes, 0 = never)'; pw_hib = 'Hibernate after (minutes, 0 = never)'; pw_disp = 'Turn off the screen after (minutes, 0 = never)'
  pw_lowact = 'Low battery action'; pw_lowlvl = 'Low battery level (%)'; pw_critact = 'Critical battery action'; pw_critlvl = 'Critical battery level (%)'
  pw_lid = 'Closing the lid'; pw_pbtn = 'Power button'
  act0 = 'Do nothing'; act1 = 'Sleep'; act2 = 'Hibernate'; act3 = 'Shut down'
  pw_apply = 'Apply'; pw_reload = 'Reload'; pw_off = 'Disable all automatic sleep and shutdown'; pw_restore = 'Restore saved values'
  pw_saved = 'Current values saved ({0}).'; pw_done = 'Applied.'; pw_nobackup = 'No saved values yet.'; pw_restored = 'Saved values of {0} restored.'
  pw_err = 'Could not apply (administrator rights may be needed): {0}'
  pw_off_note = 'Disables: sleep and hibernate timers, low and critical battery actions (mains and battery). The screen, lid and power button are left as they are.'
  alarm_title = 'Battery alarm'; alarm_big = 'Shut down now'; alarm_small = 'Estimated power cut around {0} ({1} left). Save your work.'
  alarm_snooze = 'Remind me in 5 min'; alarm_ok = 'Got it'; alarm_shutdown = 'Shut down Windows now'
  alarm_confirm = 'Shut down Windows now? Unsaved work will be lost.'
  set_alarm = 'Alarm'; set_margin = 'min before the estimated cut'; set_full_sound = 'Sound when the battery is full'
  set_title = 'Settings'; btn_settings = 'Settings...'; set_lang = 'Language'; lang_auto = 'Automatic (Windows language)'
  set_logon = 'Start at logon (in the notification area)'
  upd_check = 'Check for updates every day (GitHub)'; upd_auto = 'Install them automatically'; upd_now = 'Check now'; upd_install = 'Install v{0}'
  upd_never = 'Updates: not checked yet'; upd_checking = 'Checking for updates...'; upd_latest = 'Up to date: v{0} is the latest (checked {1})'
  upd_avail = 'Version v{0} is available'; upd_cal = 'Version v{0} is available: it installs after the calibration'
  upd_dev = 'Development build: the latest release is v{0}'; upd_err = 'Update check failed: {0}'; upd_dl = 'Downloading and installing v{0}...'
  upd_fail = 'Update failed: {0}'; upd_done = 'Updated to v{0}'; upd_nopkg = 'no Windows package in this release'; upd_nosums = 'no SHA256SUMS in this release'
  upd_nocheck = 'no newer version found, check first'; upd_badsum = 'the download does not match SHA256SUMS'; upd_badpkg = 'the package is not the expected version'
 }
 fr = @{
  title = 'Moniteur de batterie'; onac_charging = 'Sur secteur, en charge'; onac_full = 'Sur secteur, batterie pleine'; onac_idle = 'Sur secteur, pas en charge'; full_big = 'Charge terminée'
  ac_at = 'Autonomie calculée pour {0:N1} W (moyenne de l''étalonnage).'; ac_atn = 'Autonomie calculée pour {0:N1} W (moyenne des étalonnages).'; big_charging = 'En charge'; big_idle = 'Pas en charge'; full_in = 'Pleine dans {0}, à {1}'; empty_in = 'Vide dans {0}, à {1}'
  ac_nocal = 'Durée de charge et autonomie sur secteur : disponibles après l''étalonnage.'; ch_unlearned = 'Durée de charge : apprise à la prochaine recharge partie de moins de 10 % et menée jusqu''au bout.'
  ch_unlearned_t = 'Durée de charge : apprise à la prochaine recharge partie de moins de 10 % et menée jusqu''à {0} %.'; ch_learning = 'Durée de charge : en cours d''apprentissage, laisse la charge aller jusqu''au bout sans débrancher.'
  ch_learning_t = 'Durée de charge : en cours d''apprentissage, laisse la charge aller jusqu''à {0} % sans débrancher.'
  details_show = 'Détails ▼'; details_hide = 'Masquer les détails ▲'; ver_full = 'Version {0}'; bat_rest = 'batterie au repos'
  ac_draw = 'Windows n''indique pas ce que consomme le portable.'
  ac_draw_ch = 'Ces chiffres sont ceux de la charge de la batterie ; Windows n''indique pas ce que consomme le portable.'
  left = 'Coupure vers {0}'; shutdown_before = 'Éteindre avant {0}'; shutdown_now = 'ÉTEINS MAINTENANT'
  note_cal = 'Étalonnée le {0}, coupure à {1:N2} V.'; note_caln = 'Étalonnée {1} fois, la dernière le {0}, coupure à {2:N2} V.'; note_builtin = 'Étalonnage fourni pour cette batterie ({0}).'
  note_cap0 = 'Capacité utile {0:N1} Wh.'
  note_seg = ' D''après {0} depuis l''étalonnage, qui donnait {1:N1} Wh.'; seg_d1 = 'une décharge'; seg_dn = '{0} décharges'; seg_c1 = 'une charge'; seg_cn = '{0} charges'; seg_and = ' et '
  h_head = 'Santé : {0}'; h_good = 'bonne'; h_fair = 'fatiguée'; h_worn = 'usée'; h_none = 'pas encore évaluée (il faut une charge menée jusqu''au bout)'
  h_cap = 'Capacité : {0:N0} % de la neuve, {1}'; h_cap_ok = '(bon état : 80 % et plus)'; h_eff = 'Rendement de charge : {0:N0} %, {1}'; h_eff_ok = '(bon état : 90 % et plus)'
  h_slow = 'Charge rapide jusqu''à {0:N0} %, {1}'; h_slow_ok = '(bon état : 70 à 85 %)'; h_gf0 = 'bonne'; h_gf1 = 'moyenne'; h_gf2 = 'usée'; h_gm0 = 'bon'; h_gm1 = 'moyen'; h_gm2 = 'faible'
  h_r = 'Résistance : {0:N2} ohm, suivie dans le temps'; h_cyc = 'Cycles : {0}'
  h_evo = 'Depuis le {0} : {1}'; h_evo_cap = 'capacité {0:N1} → {1:N1} Wh'; h_evo_r = 'résistance {0:N2} → {1:N2} ohm'; h_evo_slow = 'charge rapide jusqu''à {0:N0} → {1:N0} %'; h_evo_wait = 'Évolution : visible après un mois de mesures'
  tray_show = 'Afficher'; tray_quit = 'Quitter'
  note_none = 'Pas étalonné : chiffres de la jauge de Windows. Clique sur Étalonner.'; note_changed = 'Batterie changée depuis l''étalonnage : chiffres de la jauge de Windows. Clique sur Étalonner.'
  note_calrun = 'Étalonnage en cours, étape {0} sur 5 (sa fenêtre doit rester ouverte).'
  read_error = 'Lecture de la batterie impossible'; calibrate = 'Étalonner...'; cal_title = 'Étalonnage de la batterie'
  btn_apply = 'Les régler pour moi'; btn_cancel = 'Annuler l''étalonnage'; btn_close = 'Fermer'; btn_skip = 'Continuer quand même'
  s0 = 'Étalonner la batterie ?'; btn_start = 'Démarrer l''étalonnage'
  s0_txt = "L'étalonnage mesure l'énergie que cette batterie contient vraiment et la tension à laquelle elle coupe le courant, pour que le temps restant soit bien estimé.`nIl prend plusieurs heures : une charge complète, puis une décharge complète jusqu'à ce que le portable s'éteigne tout seul. Cette fenêtre doit rester ouverte tout du long (elle peut être réduite).`nTu peux l'interrompre à tout moment : ferme cette fenêtre. Rien n'est enregistré et l'étalonnage actuel reste tel quel."
  s1 = 'Étape 1 sur 5 : charger à fond'
  s1_txt = "Branche le chargeur et laisse le portable allumé.`nL'étape se termine toute seule quand la batterie cesse de charger (cela peut prendre une à deux heures après l'affichage de 100 %).`nSi le portable limite la charge (mode conservation, limite à 80 %), désactive cette limite pendant l'étalonnage.`nSi la charge n'en finit pas, « Commencer maintenant » continue sans attendre (étalonnage moins précis)."
  btn_now = 'Commencer maintenant'
  now_q = "La batterie n'est pas pleine (Windows indique {0} %). L'étalonnage peut commencer quand même, mais il ne mesurera la batterie que du niveau qu'elle aura au débranchement jusqu'à la coupure.`n`nCe que ça change :`nLa capacité utile est déduite du pourcentage de Windows au débranchement, donc moins sûre.`nAu-dessus de ce niveau, le moniteur ne sait pas distinguer les niveaux : tant que la batterie n'y est pas redescendue, il affiche au plus ce niveau et un temps restant trop court. En dessous, l'estimation est juste.`nLe rendement de charge n'est pas appris par cet étalonnage.`nUn étalonnage plus tard, batterie pleine, corrige tout cela.`n`nCommencer maintenant ?"
  s1_live = 'Chargeur : {0}.  Charge : {1:N1} W.'
  s2 = 'Étape 2 sur 5 : laisser le portable tourner jusqu''au bout'
  s2_txt = "Sur batterie, Windows ne doit ni se mettre en veille, ni en veille prolongée, ni s'éteindre tout seul, sinon l'étalonnage s'arrêterait trop tôt.`nRègle ces options sur Jamais / Ne rien faire (Panneau de configuration > Options d'alimentation > Modifier les paramètres du mode > Modifier les paramètres d'alimentation avancés), ou clique sur le bouton :"
  s2_item = '{0} : {1}'; ok = 'OK'; todo = 'à changer'
  k_crit = 'Batterie > Action critique de la batterie (sur batterie)'; k_low = 'Batterie > Action de batterie faible (sur batterie)'
  k_sleep = 'Veille > Mettre en veille après (sur batterie)'; k_hib = 'Veille > Mettre en veille prolongée après (sur batterie)'
  s2_fail = 'Impossible de changer les réglages (droits administrateur peut-être nécessaires) : {0}'
  s3 = 'Étape 3 sur 5 : débrancher'
  s3_txt = "Ferme les jeux et les programmes lourds. Laisse l'écran allumé et cette fenêtre ouverte.`nQuand tu es prêt, débranche le chargeur : l'enregistrement démarre aussitôt."
  s4 = 'Étape 4 sur 5 : utiliser le portable jusqu''à ce qu''il s''éteigne'
  s4_txt = "Utilise le portable normalement et légèrement (web, bureautique). Ne rebranche pas le chargeur.`nLa fin est une coupure nette : enregistre ton travail souvent et ferme les fichiers importants avant la fin. Laisse cette fenêtre ouverte."
  s4_live = 'Enregistrement depuis {0}.  {1:N2} V, {2:N1} W, {3:N1} Wh consommés.'
  s4_plugged = "Le chargeur a été rebranché avant la fin : cet étalonnage est incomplet.`nAnnule-le, ou débranche de nouveau pour continuer."
  s5 = 'Étape 5 sur 5 : terminé'
  s5_txt = "Étalonnage terminé : {0} sur batterie à {1:N1} W en moyenne, {2:N1} Wh, coupure à {3:N2} V.`nPense à remettre tes réglages de veille si tu veux les retrouver. Laisse ensuite le portable charger jusqu'au bout sans débrancher : cette recharge apprend le rendement de charge."
  s5_nocut = "La décharge s'est arrêtée alors qu'il restait environ {0:N1} Wh ({1:N0} %) d'après l'étalonnage actuel : arrêt ou mise en veille de Windows plutôt que coupure de la batterie ?`nÉtalonnage non enregistré."
  s5_nopower = 'Cette batterie n''indique pas sa puissance de décharge : elle ne peut pas être étalonnée.'
  s5_more1 = 'Combiné avec la décharge précédente de cette batterie : capacité utile {1:N1} Wh, résistance interne {2:N2} ohm.'
  s5_more = 'Combiné avec les {0} décharges précédentes de cette batterie : capacité utile {1:N1} Wh, résistance interne {2:N2} ohm.'
  s5_err = 'Sur cette décharge, l''estimation utilisée jusqu''ici se trompait de {0:N1} Wh en moyenne ({1:N0} %), {2:N1} Wh au pire.'
  s5_partial = 'Étalonnage partiel, commencé à {0:N0} % (Windows) : capacité utile estimée à {1:N1} Wh.'; note_est = ' Estimée (étalonnage partiel).'
  s5_bad = "Enregistrement trop court ou tension presque inchangée ({0}, {1:N2} V de baisse) : étalonnage non enregistré. Recommence."
  cancelled = 'Étalonnage annulé.'
  cons_set = 'Ménager la batterie sur secteur, charge arrêtée à'; cons_once = 'Charger à 100 % cette fois'; cons_once_on = 'Charge à 100 % demandée, jusqu''au débranchement'
  held = 'Maintenue à {0:N0} % (batterie ménagée)'; held_x = 'Maintenue vers {0} % (batterie ménagée)'; to_level = 'Vers {2} % dans {0}, à {1}'; cons_title = 'Ménager la batterie'
  cons_q = "Le portable reste branché et sa batterie est pleine depuis 2 heures. Une batterie lithium s'use moins vite si elle ne reste pas pleine : 60 % est le mieux, 80 % un bon compromis (le niveau se choisit dans Réglages). Le portable continue de marcher sur le secteur, la batterie ne se charge simplement plus au-delà de ce niveau.`n`nAvant de partir sur batterie, « Charger à 100 % cette fois » (dans Détails) la remplit.`n`nGarder la batterie vers {0} % quand le portable est branché ?"
  cons_yes = 'Oui, garder vers {0} %'; cons_no = 'Non, ne plus demander'; cons_later = 'Plus tard'
  btn_curves = 'Courbes...'; cur_title = 'Courbes de la batterie'; cur_day = 'Journée du {0} : tension et puissance'; cur_bat = 'Batterie : tension, puissance et courant selon l''énergie stockée'
  cur_vdis = 'Tension en décharge (moyenne)'; cur_vchg = 'Tension en charge (moyenne)'; cur_wchg = 'Puissance de charge (moyenne)'; cur_achg = 'Courant de charge (moyen)'; cur_a = 'Courant (A)'; cur_v = 'Tension (V)'; cur_w = 'Puissance (W)'; cur_pd = 'Décharge (W)'; cur_pc = 'Charge (W)'
  cur_time = 'Heure'; cur_ewh = 'Énergie dans la batterie (Wh)'; cur_none = 'Pas de données'
  cur_x_day = 'La journée telle que l''app l''a mesurée : horizontalement l''heure ; verticalement à gauche la tension ; verticalement à droite la puissance prise sur la batterie et la puissance de charge. Pas de trait quand la machine dormait ou était éteinte : on ne sait rien pendant ce temps.'
  cur_x_bat = 'Horizontalement : l''énergie dans la batterie, de 0 à la coupure jusqu''à pleine. Verticalement à gauche, en trait plein : la tension pendant une décharge (noir), à la puissance moyenne, et pendant une charge (rouge), au courant moyen ; l''app lit la tension et en déduit l''énergie qui reste. L''écart entre les deux vient de la résistance interne : c''est de l''énergie perdue en chaleur. En fin de charge, la tension est tenue à son maximum et le courant baisse. Verticalement à droite, en tirets : la puissance de charge, courant fois tension. Verticalement tout à droite, en points : le courant de charge ; constant tant que le chargeur donne tout ce qu''il peut (charge rapide), il baisse quand la batterie se remplit. Chaque courbe est la moyenne de ce que l''app a mesuré. Le trait vertical et ses points : la batterie en ce moment.'
  cur_now = 'maintenant : {0:N1} Wh, {1:N2} V'; cur_now_ch = 'maintenant : {0:N1} Wh, {1:N2} V, {2:N1} W, {3:N2} A'
  btn_power = 'Réglages d''alimentation...'; pw_title = 'Réglages d''alimentation de Windows (ce mode d''alimentation)'
  pw_col_set = 'Réglage'; pw_col_ac = 'Sur secteur'; pw_col_dc = 'Sur batterie'
  pw_sleep = 'Mise en veille après (minutes, 0 = jamais)'; pw_hib = 'Veille prolongée après (minutes, 0 = jamais)'; pw_disp = 'Éteindre l''écran après (minutes, 0 = jamais)'
  pw_lowact = 'Action de batterie faible'; pw_lowlvl = 'Niveau de batterie faible (%)'; pw_critact = 'Action de batterie critique'; pw_critlvl = 'Niveau de batterie critique (%)'
  pw_lid = 'Fermeture du capot'; pw_pbtn = 'Bouton d''alimentation'
  act0 = 'Ne rien faire'; act1 = 'Veille'; act2 = 'Veille prolongée'; act3 = 'Arrêter'
  pw_apply = 'Appliquer'; pw_reload = 'Relire'; pw_off = 'Désactiver toutes les veilles et extinctions automatiques'; pw_restore = 'Restaurer les valeurs sauvegardées'
  pw_saved = 'Valeurs actuelles sauvegardées ({0}).'; pw_done = 'Appliqué.'; pw_nobackup = 'Aucune valeur sauvegardée pour l''instant.'; pw_restored = 'Valeurs sauvegardées le {0} restaurées.'
  pw_err = 'Impossible d''appliquer (droits administrateur peut-être nécessaires) : {0}'
  pw_off_note = 'Désactive : minuteries de veille et de veille prolongée, actions de batterie faible et critique (secteur et batterie). L''écran, le capot et le bouton d''alimentation restent tels quels.'
  alarm_title = 'Alarme batterie'; alarm_big = 'Éteins maintenant'; alarm_small = 'Coupure estimée vers {0} (reste {1}). Enregistre ton travail.'
  alarm_snooze = 'Rappelle-moi dans 5 min'; alarm_ok = 'J''ai compris'; alarm_shutdown = 'Éteindre Windows maintenant'
  alarm_confirm = 'Éteindre Windows maintenant ? Le travail non enregistré sera perdu.'
  set_alarm = 'Alarme'; set_margin = 'min avant la coupure estimée'; set_full_sound = 'Son quand la batterie est pleine'
  set_title = 'Réglages'; btn_settings = 'Réglages...'; set_lang = 'Langue'; lang_auto = 'Automatique (langue de Windows)'
  set_logon = 'Lancer à l''ouverture de session (dans la zone de notification)'
  upd_check = 'Chercher les mises à jour chaque jour (GitHub)'; upd_auto = 'Les installer automatiquement'; upd_now = 'Vérifier'; upd_install = 'Installer v{0}'
  upd_never = 'Mises à jour : pas encore vérifié'; upd_checking = 'Recherche de mise à jour...'; upd_latest = 'À jour : v{0} est la dernière (vérifié {1})'
  upd_avail = 'La version v{0} est disponible'; upd_cal = 'La version v{0} est disponible : elle s''installera après l''étalonnage'
  upd_dev = 'Version de développement : la dernière publiée est v{0}'; upd_err = 'Échec de la recherche de mise à jour : {0}'; upd_dl = 'Téléchargement et installation de v{0}...'
  upd_fail = 'Échec de la mise à jour : {0}'; upd_done = 'Mis à jour en v{0}'; upd_nopkg = 'pas de paquet Windows dans cette version'; upd_nosums = 'pas de SHA256SUMS dans cette version'
  upd_nocheck = 'pas de version plus récente trouvée, vérifier d''abord'; upd_badsum = 'le téléchargement ne correspond pas à SHA256SUMS'; upd_badpkg = 'le paquet n''est pas la version attendue'
 }
}
function L([string]$k) { $s = $Text[$Lang][$k]; if ($null -eq $s) { $s = $Text['en'][$k] }; if ($args.Count) { return [string]::Format($s, [object[]]$args) }; return $s }   # $s -f $args: PowerShell 2.0 takes $args as one value
# CSV files get a decimal point whatever the Windows language: -f follows it (French writes 11,000 and splits the columns).
# [math]::Max(0, $x) and the like round $x to a whole number in PowerShell 5.1 (Int32 overload): write 0.0.
function Inv([string]$fmt) { [string]::Format([Globalization.CultureInfo]::InvariantCulture, $fmt, [object[]]$args) }
function Fmt($m) { $t = [int][math]::Floor($m); if ($t -ge 60) { '{0} h {1:00}' -f [int][math]::Floor($t / 60), ($t % 60) } else { '{0} min' -f $t } }   # whole minutes, as on the Mac (7 h 59.6 is 7 h 59, never 7 h 60)
function Median($vals) { $s = @($vals | Sort-Object); if ($s.Count -eq 0) { return $null }; if ($s.Count % 2) { return $s[[int](($s.Count - 1) / 2)] }; return ($s[$s.Count / 2 - 1] + $s[$s.Count / 2]) / 2 }

# ---------------------------------------------------------------- battery
function BatteryPct { try { [int](Get-WmiObject Win32_Battery | Select-Object -First 1).EstimatedChargeRemaining } catch { -1 } }
function BatteryId { try { ((Get-WmiObject Win32_Battery | Select-Object -First 1).DeviceID).Trim() } catch { '' } }
function BatteryRaw { Get-WmiObject -Namespace root\wmi -Class BatteryStatus | Select-Object -First 1 }
function ReadBattery {
  $b = BatteryRaw; $t = Get-Date; $rem = $b.RemainingCapacity / 1000.0
  # Rates in mW. Right after plugging in, WMI may give a charge rate of several hundred watts for a sample or two
  # (775 W seen): no laptop battery takes that, read as 0. Some batteries give the discharge rate with a sign
  # (negative while discharging): its size is the power. The unknown rate (0x80000000, read as -2147483648), or no rate
  # while discharging: the drop of the remaining energy since the start of this stay on battery.
  $dr = [double]$b.DischargeRate; $cr = [double]$b.ChargeRate
  $pd = if ($dr -eq -2147483648) { -1.0 } else { [math]::Abs($dr) / 1000.0 }; $pc = if ($cr -gt 0) { $cr / 1000.0 } else { 0.0 }
  if ($pd -gt 150) { $pd = 0.0 }; if ($pc -gt 150) { $pc = 0.0 }
  if ($pd -lt 0 -or ($pd -eq 0 -and $b.Discharging)) { $pd = RemDrop $t $rem }
  (New-Object PSObject -Property @{ T = $t; V = $b.Voltage / 1000.0; Pd = $pd; Pc = $pc; Ac = [bool]$b.PowerOnline; Dis = [bool]$b.Discharging; Rem = $rem })
}
# Power from the remaining energy: the first sample of this stay on battery, once it is 3 minutes old (the gauge moves in
# steps), else 0.
# errors.log in the data folder: date, version, text. Enough to find an error on a PC out of reach.
function LogError([string]$text) { try { ('{0} {1} {2}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $AppVersion, $text) | Add-Content (Join-Path $Dir 'errors.log') -Encoding UTF8 } catch {} }
function RemDrop($t, $rem) {
  $o = $null; foreach ($h in $script:hist) { if ($h.Ac) { $o = $null } elseif (-not $o) { $o = $h } }
  if ($o -and ($t - $o.T).TotalMinutes -ge 3 -and $o.Rem -gt $rem) { return ($o.Rem - $rem) / ($t - $o.T).TotalHours }
  return 0.0
}
function WinFullWh { try { [double](Get-WmiObject -Namespace root\wmi -Class BatteryFullChargedCapacity | Select-Object -First 1).FullChargedCapacity / 1000 } catch { 0.0 } }

# ---------------------------------------------------------------- calibration
# Only a calibration of the battery in the laptop is used: calibration.json, else the earlier discharges of this battery in
# the history (a battery put back in), else the built-in file if it was made for it. Another battery's calibration does
# not fit (cells, capacity): $script:calOther then says the battery changed and the Windows gauge is used meanwhile.
# In use: that calibration ($script:calRaw) adjusted by what the discharges since taught (ApplySegs).
function LoadCalibration { $script:calRaw = LoadCalibrationRaw; if ($script:calRaw) { $c = ApplySegs $script:calRaw; $script:healthStr = HealthText $c; return $c }; $script:healthStr = ''; return $null }
function LoadCalibrationRaw {
  $id = BatteryId; $script:calOther = $false
  if (Test-Path $CalFile) {
    $c = FromJson (ReadText $CalFile)
    if ([string]$c.battery -eq $id) { $c | Add-Member -MemberType NoteProperty -Name File -Value $CalFile -Force; return $c }
    $script:calOther = $true
  }
  $h = LoadHistory; $runs = @($h | Where-Object { [string]$_.battery -eq $id })   # through a variable: piped directly, the list comes as one item
  if ($runs.Count) { $c = CombineRuns $runs; $c | Add-Member -MemberType NoteProperty -Name File -Value $CalFile -Force; $script:calOther = $false; return $c }
  $f = Join-Path $Here 'default-calibration.json'
  if (Test-Path $f) { $c = FromJson (ReadText $f); if ([string]$c.battery -eq $id) { $c | Add-Member -MemberType NoteProperty -Name File -Value $f -Force; return $c } }
  return $null
}
# Energy given since the first point (objects T, V, Pd and, in a calibration run, Rem: the Windows gauge in Wh). A gap of
# more than 2 minutes (the charger plugged in a while, the app not running) counts the gauge's change when the run has
# it: its drop, or less when the charger put energy back meanwhile.
function CumEnergy($pts) {
  $E = New-Object double[] $pts.Count
  for ($i = 1; $i -lt $pts.Count; $i++) { $dt = ($pts[$i].T - $pts[$i-1].T).TotalSeconds
    if ($dt -gt 120 -and $pts[$i].Rem -gt 0 -and $pts[$i-1].Rem -gt 0) { $E[$i] = $E[$i-1] + $pts[$i-1].Rem - $pts[$i].Rem }
    else { $E[$i] = $E[$i-1] + $dt / 3600 * [math]::Max(0.0, $pts[$i-1].Pd) } }
  return ,$E
}
# Energy and hours over the samples close in time only (no gap): the mean power while the laptop ran on battery.
function ActiveEnergy($pts) { $e = 0.0; $h = 0.0; for ($i = 1; $i -lt $pts.Count; $i++) { $dt = ($pts[$i].T - $pts[$i-1].T).TotalSeconds; if ($dt -le 120) { $e += $dt / 3600 * [math]::Max(0.0, $pts[$i-1].Pd); $h += $dt / 3600 } }; return @($e, $h) }
function BuildCurve($pts) {
  # $pts: objects T, V, Pd (Rem) in time order, on battery until the cut. Returns the calibration object.
  # Readings taken before the gauge saw the discharge (under 1 W just after unplugging) still show the resting voltage.
  $k0 = 0; while ($k0 -lt $pts.Count - 1 -and $pts[$k0].Pd -lt 1) { $k0++ }; if ($k0) { $pts = @($pts[$k0..($pts.Count - 1)]) }
  $E = CumEnergy $pts
  $tot = $E[$pts.Count - 1]
  # Internal resistance: voltage change over current change across the record's load steps (a worn laptop battery: about 0.6 ohm).
  $rs = @(for ($i = 1; $i -lt $pts.Count; $i++) { $di = $pts[$i].Pd / $pts[$i].V - $pts[$i-1].Pd / $pts[$i-1].V
    if ([math]::Abs($pts[$i].Pd - $pts[$i-1].Pd) -gt 3 -and [math]::Abs($di) -gt 0.2) { -($pts[$i].V - $pts[$i-1].V) / $di } })
  $ro = if ($rs.Count -ge 4) { [math]::Round([math]::Max(0.1, [math]::Min(0.8, (Median $rs))), 2) } else { 0.5 }
  $ae = ActiveEnergy $pts; $pm = if ($ae[1] -gt 0) { $ae[0] / $ae[1] } else { 0.0 }
  # Each reading moved to the record's mean power, as Veq does for the estimate: under a heavy load the voltage sags, and
  # a raw reading would put a low voltage where much energy is still left (the curve then kept flat steps).
  $vq = @(foreach ($q in $pts) { $q.V + [math]::Max(-0.8, [math]::Min(0.8, $ro * ($q.Pd - $pm) / $q.V)) })
  $t0 = $pts[0].T; $skip = @(0..($pts.Count - 1) | Where-Object { ($pts[$_].T - $t0).TotalMinutes -ge 8 })
  $pairs = foreach ($i in $skip) {
    $lo = [math]::Max($skip[0], $i - 5); $hi = [math]::Min($pts.Count - 1, $i + 5)
    (New-Object PSObject -Property @{ V = (Median $vq[$lo..$hi]); E = $tot - $E[$i] })
  }
  $vmax = ($pairs | Measure-Object V -Maximum).Maximum; $vmin = ($pairs | Measure-Object V -Minimum).Minimum
  $curve = New-Object System.Collections.Generic.List[object]
  for ($v = [math]::Floor($vmax * 20) / 20; $v -ge $vmin - 0.001; $v -= 0.05) {
    $b = @($pairs | Where-Object { [math]::Abs($_.V - $v) -le 0.03 } | ForEach-Object { $_.E })
    if ($b.Count) { $curve.Add(@([math]::Round($v, 2), [math]::Round((Median $b), 2))) }
  }
  for ($k = $curve.Count - 2; $k -ge 0; $k--) { if ($curve[$k][1] -lt $curve[$k+1][1]) { $curve[$k][1] = $curve[$k+1][1] } }
  $vfull = [math]::Round(($pts | Select-Object -First 3 | Measure-Object V -Maximum).Maximum, 2)
  if ($curve.Count -eq 0 -or $vfull -gt $curve[0][0]) { $curve.Insert(0, @($vfull, [math]::Round($tot, 2))) }
  $curve.Add(@([math]::Round($pts[$pts.Count - 1].V, 2), 0))
  $mins = ($pts[$pts.Count - 1].T - $t0).TotalMinutes
  (New-Object PSObject -Property @{ battery = BatteryId; date = $t0.ToString('yyyy-MM-dd'); minutes = [math]::Round($mins); energy_Wh = [math]::Round($tot, 2)
    mean_W = [math]::Round($pm, 2); cutoff_V = [math]::Round($pts[$pts.Count - 1].V, 2); r_ohm = $ro; r_steps = $rs.Count; curve = $curve.ToArray() })
}
function EnergyLeft($cal, [double]$v) {
  $c = $cal.curve
  if ($v -ge $c[0][0]) { return [double]$c[0][1] }
  for ($i = 0; $i -lt $c.Count - 1; $i++) { $a = $c[$i]; $b = $c[$i+1]
    if ($v -le $a[0] -and $v -ge $b[0]) { if ($a[0] -eq $b[0]) { return [double]$b[1] }; return $b[1] + ($a[1] - $b[1]) * ($v - $b[0]) / ($a[0] - $b[0]) } }
  return 0.0
}
# The curve holds the voltage at the calibration's mean power; at another power the battery reads lower (more current)
# or higher, by r_ohm x the current difference. Moving the reading back to the mean power keeps the energy left steady.
function Veq($cal, [double]$vs, [double]$pw) { $ro = if ($cal.r_ohm) { [double]$cal.r_ohm } else { 0.5 }; return $vs + [math]::Max(-0.8, [math]::Min(0.8, $ro * ($pw - [double]$cal.mean_W) / $vs)) }
# How far a calibration's energy left was off along a recorded discharge (points T, V, Pd until the cut), as the app
# computes it: medians of $EstWin samples, after the first 8 minutes. Returns the mean and worst error in Wh.
function RunError($cal, $pts) {
  $E = CumEnergy $pts
  $tot = $E[$pts.Count - 1]; $sum = 0.0; $max = 0.0; $k = 0
  for ($i = $EstWin - 1; $i -lt $pts.Count; $i++) {
    if (($pts[$i].T - $pts[0].T).TotalMinutes -lt 8) { continue }
    $win = $pts[($i - $EstWin + 1)..$i]; $vs = Median ($win | ForEach-Object { $_.V }); $pw = Median ($win | ForEach-Object { $_.Pd })
    $d = [math]::Abs((EnergyLeft $cal (Veq $cal $vs $pw)) - ($tot - $E[$i])); $sum += $d; $max = [math]::Max($max, $d); $k++
  }
  if ($k -eq 0) { return $null }; return (New-Object PSObject -Property @{ Mean = $sum / $k; Max = $max })
}
function LoadHistory { $h = New-Object System.Collections.Generic.List[object]; if (Test-Path $HistFile) { foreach ($r in (FromJson (ReadText $HistFile))) { $h.Add($r) } }; return ,$h }
function SaveHistory($h) { (ToJson $h) | Set-Content $HistFile -Encoding UTF8 }
# One calibration from all the recorded discharges of a battery. Weights halve every 60 days before the latest one.
# Each discharge's curve is first moved to the common mean power (with the pooled internal resistance), then the energy
# left is averaged as a share of each discharge's own total and scaled to the weighted usable capacity.
# A partial run (started before the battery was full) measured the energy from its start level to the cut: its curve is
# right where it has data, its capacity is that energy over the Windows level at the unplug. It does not count for the
# capacity when a full run exists, nor for the curve above its own top.
function RunCap($r) { if (-not $r.partial) { return [double]$r.energy_Wh }; if ([double]$r.start_pct -gt 5) { return [double]$r.energy_Wh * 100 / [double]$r.start_pct }; return [double]$r.energy_Wh }
function CombineRuns($runs) {
  # A top run (LearnTopRuns: a discharge that started full and stopped before the end) counts at half weight for the
  # curve's shape above its lowest voltage, as a share of the capacity it was measured against (e_ref), and never for the
  # capacity, the cut-off, the date or the number of calibrations.
  $runs = @($runs | Sort-Object { [datetime]$_.date }); $n = $runs.Count
  $cals = @($runs | Where-Object { -not $_.top }); $lr = if ($cals.Count) { $cals[$cals.Count - 1] } else { $runs[$n - 1] }
  $last = $lr | Select-Object * -ExcludeProperty File, Matches, runs, cap_est, top, e_ref, start
  if ($n -eq 1) { $last | Add-Member -MemberType NoteProperty -Name runs -Value 1 -Force
    if ($last.partial) { $last | Add-Member -MemberType NoteProperty -Name energy_Wh -Value ([math]::Round((RunCap $last), 2)) -Force; $last | Add-Member -MemberType NoteProperty -Name cap_est -Value $true -Force }
    return $last }
  $nfull = @($cals | Where-Object { -not $_.partial }).Count
  $d0 = @($runs | ForEach-Object { [datetime]$_.date } | Sort-Object) | Select-Object -Last 1
  $w = @(foreach ($r in $runs) { [math]::Pow(0.5, ($d0 - [datetime]$r.date).TotalDays / 60) * $(if ($r.top) { 0.5 } else { 1.0 }) }); $sw = ($w | Measure-Object -Sum).Sum
  $E = 0.0; $ew = 0.0; $P = 0.0; $cut = 0.0; $cutw = 0.0; $rn = 0.0; $rd = 0.0; $fv = 0.0; $fw = 0.0; $ce = 0.0; $cw = 0.0; $steps = 0
  for ($i = 0; $i -lt $n; $i++) { $r = $runs[$i]
    if (-not $r.top) { if ($nfull -eq 0 -or -not $r.partial) { $E += $w[$i] * (RunCap $r); $ew += $w[$i] }; $cut += $w[$i] * $r.cutoff_V; $cutw += $w[$i] }
    $P += $w[$i] * $r.mean_W
    if ($r.r_ohm -and $r.r_steps) { $rn += $w[$i] * $r.r_steps * $r.r_ohm; $rd += $w[$i] * $r.r_steps; $steps += $r.r_steps }
    if ($r.full_V) { $fv += $w[$i] * $r.full_V; $fw += $w[$i] }
    if ($r.charge_eff) { $ce += $w[$i] * $r.charge_eff; $cw += $w[$i] } }
  $E /= $ew; $P /= $sw; $cut /= $cutw; $ro = if ($rd -gt 0) { $rn / $rd } else { 0.5 }
  $vtop = ($runs | ForEach-Object { [double]$_.curve[0][0] - $ro * ($P - $_.mean_W) / $_.curve[0][0] } | Measure-Object -Maximum).Maximum
  # Share of each run's capacity left at voltage $v (moved to the common power), averaged over the runs that saw $v.
  $share = { param($v) $f = 0.0; $fw = 0.0; for ($i = 0; $i -lt $n; $i++) { $r = $runs[$i]; $vr = $v + $ro * ($P - $r.mean_W) / $v
      if ($r.partial -and $vr -gt [double]$r.curve[0][0] + 0.01) { continue }
      if ($r.top) { if ($vr -lt [double]$r.curve[$r.curve.Count - 1][0]) { continue }; $er = if ($r.e_ref) { [double]$r.e_ref } else { $E }; $f += $w[$i] * (EnergyLeft $r $vr) / $er; $fw += $w[$i]; continue }
      $f += $w[$i] * (EnergyLeft $r $vr) / (RunCap $r); $fw += $w[$i] }
    if ($fw -gt 0) { $f / $fw } else { $null } }
  $curve = New-Object System.Collections.Generic.List[object]; $ft = & $share $vtop; if ($null -eq $ft) { $ft = 1.0 }; $curve.Add(@([math]::Round($vtop, 2), [math]::Round($E * [math]::Min(1.0, $ft), 2)))
  for ($v = [math]::Floor($vtop * 20) / 20; $v -gt $cut + 0.001; $v -= 0.05) {
    if ($v -ge [math]::Round($vtop, 2)) { continue }
    $f = & $share $v; if ($null -ne $f) { $curve.Add(@([math]::Round($v, 2), [math]::Round($E * $f, 2))) }
  }
  $curve.Add(@([math]::Round($cut, 2), 0))
  for ($k = $curve.Count - 2; $k -ge 0; $k--) { if ($curve[$k][1] -lt $curve[$k+1][1]) { $curve[$k][1] = $curve[$k+1][1] } }
  $c = @{ battery = $last.battery; date = $last.date; minutes = $last.minutes; energy_Wh = [math]::Round($E, 2); mean_W = [math]::Round($P, 2); cutoff_V = [math]::Round($cut, 2)
    r_ohm = [math]::Round($ro, 2); r_steps = $steps; runs = $cals.Count; curve = $curve.ToArray() }; if ($nfull -eq 0) { $c.cap_est = $true }
  if ($fw -gt 0) { $c.full_V = [math]::Round($fv / $fw, 2) }; if ($cw -gt 0) { $c.charge_eff = [math]::Round($ce / $cw, 2) }
  # Charge power and current: each step, the mean of the charges that measured it, weighted as the discharges.
  $prof = MeanProfile $runs $w 'charge_W'; if ($prof) { $c.charge_W = [double[]]$prof }
  $cur = MeanProfile $runs $w 'charge_A'; if ($cur) { $c.charge_A = [double[]]$cur }
  $cv = MeanProfile $runs $w 'charge_V'; if ($cv) { $c.charge_V = [double[]]$cv }
  return (New-Object PSObject -Property $c)
}
# Charge profile: the charge power along the share of the usable capacity, 40 steps of 2.5 %, the median of each step.
# The charge went from share $x0 to $x1 (0 to 1: from empty after a calibration's cut, to full); each point sits at $x0
# plus its share of the energy put in. Steps outside $x0..$x1: -2, not seen. Up to the charge's highest power and while
# the power stays within 5 % of it, the charger sets the power, not the battery: -1, the power of the moment. After that
# the battery sets it (the taper, power going down as the battery fills), whatever the charger. A gap of 15 min or more
# with the battery charging on both sides (laptop asleep on the charger) hides energy put in: no profile. Points: T, Pc
# (W), on mains.
function ChargeProfile($pts, [double]$x0 = 0, [double]$x1 = 1) {
  $n = 40; $e = 0.0; $xs = New-Object System.Collections.Generic.List[object]
  for ($i = 0; $i -lt $pts.Count; $i++) {
    if ($i -gt 0) { $h = ($pts[$i].T - $pts[$i-1].T).TotalHours
      if ($h -ge 0.25 -and $pts[$i-1].Pc -ge 0.3 -and $pts[$i].Pc -ge 0.3) { return $null }
      if ($h -gt 0 -and $h -lt 0.25) { $e += $h * $pts[$i-1].Pc } }
    if ($pts[$i].Pc -ge 0.3) { $xs.Add(@($e, [double]$pts[$i].Pc)) } }
  if ($xs.Count -lt 20 -or $e -lt 5 -or $x1 - $x0 -lt 0.05) { return $null }
  $k0 = [math]::Min($n - 1, [int][math]::Floor($n * $x0)); $k1 = [math]::Max($k0, [math]::Min($n - 1, [int][math]::Ceiling($n * $x1) - 1))
  $b = @{}; foreach ($x in $xs) { $k = [math]::Min($k1, [math]::Max($k0, [int][math]::Floor($n * ($x0 + ($x1 - $x0) * $x[0] / $e)))); if (-not $b.ContainsKey($k)) { $b[$k] = New-Object System.Collections.Generic.List[double] }; $b[$k].Add($x[1]) }
  $p = New-Object double[] $n; for ($k = 0; $k -lt $n; $k++) { $p[$k] = if ($b.ContainsKey($k)) { [double](Median $b[$k]) } else { -1 } }
  $known = @(for ($k = $k0; $k -le $k1; $k++) { if ($p[$k] -ge 0) { $k } })   # steps without a sample: from their neighbours
  if ($known.Count -eq 0) { return $null }
  for ($k = $k0; $k -le $k1; $k++) { if ($p[$k] -ge 0) { continue }
    $lo = @($known | Where-Object { $_ -lt $k }) | Select-Object -Last 1; $hi = @($known | Where-Object { $_ -gt $k }) | Select-Object -First 1
    $p[$k] = if ($null -eq $lo) { $p[$hi] } elseif ($null -eq $hi) { $p[$lo] } else { $p[$lo] + ($p[$hi] - $p[$lo]) * ($k - $lo) / ($hi - $lo) } }
  $mx = -1.0; $km = $k0; for ($k = $k0; $k -le $k1; $k++) { if ($p[$k] -gt $mx) { $mx = $p[$k]; $km = $k } }
  if ($mx -le 0) { return $null }
  $prev = $mx; $out = New-Object double[] $n; for ($k = 0; $k -lt $n; $k++) { $out[$k] = -2 }
  for ($k = $k0; $k -le $k1; $k++) { if ($k -le $km -or $p[$k] -ge 0.95 * $mx) { $out[$k] = -1; continue }; $prev = [math]::Min($prev, $p[$k]); $out[$k] = [math]::Round($prev, 2) }
  return ,$out
}
# Charge current ($volts false: charge W / V) or voltage ($volts true) along the share of the usable capacity, 40 steps,
# the median of each step, over the whole charge: the start too, where the charger gives all its current (flat), then
# the fall as the battery fills. Same placing and gap rule as ChargeProfile; steps without a sample between two seen
# ones from their neighbours, outside $x0..$x1: -2. Points: the log's samples (LogSamples; a sample on battery charges
# nothing). The voltage is read under the charge current of the moment; the mean of several charges is then the voltage
# at their mean current (V is linear in I).
function ChargeCurrent($pts, [double]$x0 = 0, [double]$x1 = 1, [bool]$volts = $false) {
  $n = 40; $e = 0.0; $xs = New-Object System.Collections.Generic.List[object]; $pc0 = 0.0
  for ($i = 0; $i -lt $pts.Count; $i++) {
    $pc = if ($pts[$i].Ac -and $pts[$i].Pc -le 150) { [double]$pts[$i].Pc } else { 0.0 }
    if ($i -gt 0) { $h = ($pts[$i].T - $pts[$i-1].T).TotalHours
      if ($h -ge 0.25 -and $pc0 -ge 0.3 -and $pc -ge 0.3) { return $null }
      if ($h -gt 0 -and $h -lt 0.25) { $e += $h * $pc0 } }
    if ($pc -ge 0.3 -and $pts[$i].V -gt 5) { $xs.Add(@($e, $(if ($volts) { [double]$pts[$i].V } else { $pc / [double]$pts[$i].V }))) }
    $pc0 = $pc }
  if ($xs.Count -lt 20 -or $e -lt 5 -or $x1 - $x0 -lt 0.05) { return $null }
  $k0 = [math]::Min($n - 1, [int][math]::Floor($n * $x0)); $k1 = [math]::Max($k0, [math]::Min($n - 1, [int][math]::Ceiling($n * $x1) - 1))
  $b = @{}; foreach ($x in $xs) { $k = [math]::Min($k1, [math]::Max($k0, [int][math]::Floor($n * ($x0 + ($x1 - $x0) * $x[0] / $e)))); if (-not $b.ContainsKey($k)) { $b[$k] = New-Object System.Collections.Generic.List[double] }; $b[$k].Add($x[1]) }
  $out = New-Object double[] $n; for ($k = 0; $k -lt $n; $k++) { $out[$k] = if ($b.ContainsKey($k)) { [math]::Round([double](Median $b[$k]), 2) } else { -2 } }
  $known = @(for ($k = 0; $k -lt $n; $k++) { if ($out[$k] -ge 0) { $k } }); if ($known.Count -eq 0) { return $null }
  for ($k = $known[0]; $k -le $known[$known.Count - 1]; $k++) { if ($out[$k] -ge 0) { continue }
    $lo = @($known | Where-Object { $_ -lt $k }) | Select-Object -Last 1; $hi = @($known | Where-Object { $_ -gt $k }) | Select-Object -First 1
    $out[$k] = [math]::Round($out[$lo] + ($out[$hi] - $out[$lo]) * ($k - $lo) / ($hi - $lo), 2) }
  return ,$out
}
# Profiles of several charges (property $prop of each run: steps of the share of the usable capacity) as one: each step,
# the mean of the values the charges measured there, weighted by $w; a step only seen at the charger's limit stays -1, a
# step never seen -2.
function MeanProfile($runs, $w, [string]$prop) {
  $ps = New-Object System.Collections.Generic.List[object]; $ws = New-Object System.Collections.Generic.List[double]
  for ($i = 0; $i -lt $runs.Count; $i++) { $p = $runs[$i].$prop; if ($p -and @($p).Count) { $ps.Add(@($p | ForEach-Object { [double]$_ })); $ws.Add([double]$w[$i]) } }
  if ($ps.Count -eq 0) { return $null }; $n = $ps[0].Count
  foreach ($p in $ps) { if ($p.Count -ne $n) { return ,$ps[$ps.Count - 1] } }
  $out = New-Object double[] $n
  for ($k = 0; $k -lt $n; $k++) { $sum = 0.0; $sw = 0.0; $lim = $false
    for ($j = 0; $j -lt $ps.Count; $j++) { $v = $ps[$j][$k]; if ($v -ge 0) { $sum += $ws[$j] * $v; $sw += $ws[$j] } elseif ($v -gt -1.5) { $lim = $true } }
    $out[$k] = if ($sw -gt 0) { [math]::Round($sum / $sw, 2) } elseif ($lim) { -1 } else { -2 } }
  return ,$out
}
# A newer current (or voltage) profile into the one a calibration already holds: each step the newer charge saw moves
# the older value a third of the way to the new one (a running mean over that calibration's charges, newest first).
function MergeCurrent($old, $new) {
  $nw = @($new | ForEach-Object { [double]$_ }); if (-not $old) { return ,$nw }
  $o = @($old | ForEach-Object { [double]$_ }); if ($o.Count -ne $nw.Count) { return ,$nw }
  for ($k = 0; $k -lt $nw.Count; $k++) { if ($nw[$k] -ge 0) { $o[$k] = if ($o[$k] -ge 0) { [math]::Round($o[$k] + ($nw[$k] - $o[$k]) / 3, 2) } else { $nw[$k] } } }
  return ,$o
}
# A newer power profile into the one a calibration already holds: a power the newer charge learned moves the older step
# a third of the way to it (a running mean, newest first), or fills it if it had none; a step the newer charge saw at the
# charger's limit (-1) fills only a step never seen (-2), unless the newer charge ran to full (it then marks every step
# it saw so: a charge stopped early, efficiency unknown, may have put its powers a step or two low).
function MergeProfile($old, $new, [bool]$full = $false) {
  $nw = @($new | ForEach-Object { [double]$_ }); if (-not $old) { return ,$nw }
  $o = @($old | ForEach-Object { [double]$_ }); if ($o.Count -ne $nw.Count) { return ,$nw }
  for ($k = 0; $k -lt $nw.Count; $k++) {
    if ($nw[$k] -ge 0) { $o[$k] = if ($o[$k] -ge 0) { [math]::Round($o[$k] + ($nw[$k] - $o[$k]) / 3, 2) } else { $nw[$k] } }
    elseif ($nw[$k] -gt -1.5 -and ($full -or $o[$k] -lt -1.5)) { $o[$k] = $nw[$k] } }
  return ,$o
}
# Does the profile reach the target share (within 5 %)? Steps under the charges seen run at the power of the moment (the
# start of a charge is the charger's), steps above them are unknown: no time to full from it then.
function ProfileReaches($prof, [double]$target) {
  $pr = @($prof | ForEach-Object { [double]$_ }); $top = -1; for ($k = 0; $k -lt $pr.Count; $k++) { if ($pr[$k] -gt -1.5) { $top = $k } }
  return ($top -ge 0 -and ($top + 1) / $pr.Count -ge $target - 0.05)
}
# The app's own log lines (time, V, discharge W, charge W, on mains) between two times: T, Pc, 0 on battery (a short
# unplug adds no charge). Lines written with decimal commas (before 2026-12-06 10:46) have more fields and are skipped:
# no charge was learned from them. Charge rates over 150 W are WMI glitches (see ReadBattery).
function LogSamples([datetime]$since, [datetime]$until) {
  $ic = [Globalization.CultureInfo]::InvariantCulture; $pts = New-Object System.Collections.Generic.List[object]
  for ($d = $since.Date; $d -le $until.Date; $d = $d.AddDays(1)) {
    $f = Join-Path $LogDir ('battery-' + $d.ToString('yyyyMMdd') + '.csv'); if (-not (Test-Path $f)) { continue }
    foreach ($line in @(Get-Content $f | Select-Object -Skip 1)) { $a = $line.Split(','); if ($a.Count -ne 5) { continue }
      try { $t = $d.Add([timespan]::Parse($a[0])); if ($t -lt $since -or $t -gt $until) { continue }
        $pts.Add((New-Object PSObject -Property @{ T = $t; V = [double]::Parse($a[1], $ic); Pd = [double]::Parse($a[2], $ic); Pc = [double]::Parse($a[3], $ic); Ac = ($a[4] -eq '1') })) } catch { continue } } }
  return ,$pts
}
# The charge power from the log between two times: T, Pc, 0 on battery.
function LogPoints([datetime]$since, [datetime]$until) {
  $pts = New-Object System.Collections.Generic.List[object]
  foreach ($s in (LogSamples $since $until)) { $pc = if ($s.Ac) { $s.Pc } else { 0.0 }; if ($pc -le 150) { $pts.Add((New-Object PSObject -Property @{ T = $s.T; Pc = $pc })) } }
  return ,$pts
}

# ---------------------------------------------------------------- learning from every discharge
# Every stay on battery, run to the battery's cut or not (a cancelled calibration too), teaches two things: the internal
# resistance, from its load steps (voltage change over current change), and, with a calibration of this battery, how
# much energy the battery gave between two voltages against what the calibration expected (k: 0.95 = 5 % less, the
# battery wears). A new calibration measures the capacity itself: the k learned before it are dropped, the resistances kept.
# A charge run to full is kept here too (src "charge"): its k and w (a second check of the wear), x where it slowed down.
$SegFile = Join-Path $Dir 'discharge-learning.json'
function LoadSegs { $l = New-Object System.Collections.Generic.List[object]; if (Test-Path $SegFile) { try { foreach ($g in (FromJson (ReadText $SegFile))) { $l.Add($g) } } catch {} }; return ,$l }
function SaveSegs($l) { $o = New-Object System.Collections.Generic.List[object]; $n = $l.Count; $i = 0; foreach ($g in $l) { if ($i -ge $n - 300) { $o.Add($g) }; $i++ }; (ToJson $o) | Set-Content $SegFile -Encoding UTF8 }
$script:calDoneAt = $null   # the end of the last calibration finished: the stays it measured teach nothing more
# The calibration runs kept (calibration-run-yyyyMMdd-HHmm.csv, from their first point): a stay that holds one's start was
# that run, already learned as a calibration. Runs that did not reach the battery's cut (-not-cut) are not among them.
function RunStarts { @(Get-ChildItem $Dir -Filter 'calibration-run-*.csv' -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^calibration-run-\d{8}-\d{4}\.csv$' } | ForEach-Object { [datetime]::ParseExact($_.Name.Substring(16, 13), 'yyyyMMdd-HHmm', $null) }) }
# The stays on battery between two times that ended (a mains sample after them); no $since: the last one only.
function LearnDischarges($since, [datetime]$until) {
  $id = BatteryId; if (-not $id) { return }
  $from = if ($since) { [datetime]$since } else { $until.AddHours(-26) }
  # Each stay with the minutes its voltage needs to settle: 30 when it starts within 10 minutes of a charge (the voltage
  # stays high a while after the charge current), else 8.
  $stays = New-Object System.Collections.Generic.List[object]; $cur = New-Object System.Collections.Generic.List[object]; $lastCharge = $null; $settle = 8
  foreach ($s in (LogSamples $from $until)) {
    if ($s.Ac) { if ($cur.Count) { $stays.Add((New-Object PSObject -Property @{ P = $cur.ToArray(); S = $settle })); $cur.Clear() }; if ($s.Pc -ge 0.3) { $lastCharge = $s.T } }
    else { if (-not $cur.Count) { $settle = if ($lastCharge -and ($s.T - $lastCharge).TotalMinutes -le 10) { 30 } else { 8 } }; $cur.Add($s) } }
  if (-not $since -and $stays.Count) { $l = $stays[$stays.Count - 1]; $stays.Clear(); $stays.Add($l) }
  $segs = LoadSegs; $added = $false; $runs = RunStarts
  foreach ($sx in $stays) { $st = $sx.P
    if ($script:calDoneAt -and $st[0].T -le $script:calDoneAt) { continue }
    $t0 = $st[0].T.AddMinutes(-15); $t1 = $st[$st.Count - 1].T; if (@($runs | Where-Object { $_ -ge $t0 -and $_ -le $t1 }).Count) { continue }
    $end = $st[$st.Count - 1].T.ToString('o'); if (@($segs | Where-Object { [string]$_.battery -eq $id -and [string]$_.end -eq $end }).Count) { continue }
    $g = LearnStay $st $id $sx.S; if ($g) { $segs.Add($g); $added = $true } }
  if ($added) { SaveSegs $segs; $script:cal = LoadCalibration; ShowNote }
}
# The energy left the calibration $c reads at sample $i of a stay (medians of the $EstWin samples before, within the
# stretch that starts at $a), or $null.
function StayLeft($c, $pts, [int]$i, [int]$a) {
  if ($i - $EstWin + 1 -lt $a) { return $null }
  $win = $pts[($i - $EstWin + 1)..$i]; return (EnergyLeft $c (Veq $c (Median ($win | ForEach-Object { $_.V })) (Median ($win | ForEach-Object { $_.Pd }))))
}
function LearnStay($pts, [string]$id, [double]$settle = 8) {
  $n = $pts.Count; if ($n -lt 40) { return $null }
  # The resistance as a calibration measures it: the load steps between two samples close in time.
  $rs = New-Object System.Collections.Generic.List[double]
  for ($i = 1; $i -lt $n; $i++) { $p = $pts[$i]; $q = $pts[$i-1]
    if (($p.T - $q.T).TotalSeconds -le 120 -and $p.V -gt 0 -and $q.V -gt 0) { $di = $p.Pd / $p.V - $q.Pd / $q.V
      if ([math]::Abs($p.Pd - $q.Pd) -gt 3 -and [math]::Abs($di) -gt 0.2) { $rs.Add(-($p.V - $q.V) / $di) } } }
  $r = $null; if ($rs.Count -ge 4) { $r = [math]::Round([math]::Max(0.1, [math]::Min(0.8, (Median $rs.ToArray()))), 2) }
  # The energy against the calibration, over each stretch without a gap (asleep: the energy meanwhile is unknown), once
  # the voltage settled (the stay's first stretch: $settle minutes; after a sleep: 8) and below the curve's flat top. The
  # readings move to the curve's power with the resistance this stay measured. Only near the calibration's mean power (0.4
  # to 2.5 times): far above it the battery gives less and its voltage sags more than the resistance says.
  $k = $null; $w = $null; $pm = $null; $c = $script:calRaw
  if ($c -and [string]$c.battery -eq $id -and [double]$c.energy_Wh -gt 0) {
    $cc = $c | Select-Object battery, energy_Wh, mean_W, r_ohm, curve; if ($null -ne $r) { $cc.r_ohm = $r }
    $top = [double]$c.curve[0][1]; $dCal = 0.0; $dMeas = 0.0; $hrs = 0.0; $a = 0
    while ($a -lt $n) {
      $b = $a; while ($b + 1 -lt $n -and ($pts[$b+1].T - $pts[$b].T).TotalSeconds -le 120) { $b++ }
      if (($pts[$b].T - $pts[$a].T).TotalMinutes -ge 20) {
        $i0 = $a; $wait = if ($a -eq 0) { $settle } else { 8 }
        while ($i0 -lt $b) { if (($pts[$i0].T - $pts[$a].T).TotalMinutes -ge $wait) { $e = StayLeft $cc $pts $i0 $a; if ($null -ne $e -and $e -lt $top - 0.05) { break } }; $i0++ }
        if ($i0 -lt $b -and ($pts[$b].T - $pts[$i0].T).TotalMinutes -ge 10) {
          $e0 = StayLeft $cc $pts $i0 $a; $e1 = StayLeft $cc $pts $b $a
          if ($null -ne $e0 -and $null -ne $e1) { $dCal += $e0 - $e1; for ($j = $i0 + 1; $j -le $b; $j++) { $h = ($pts[$j].T - $pts[$j-1].T).TotalHours; $dMeas += $h * [math]::Max(0.0, $pts[$j-1].Pd); $hrs += $h } } }
      }
      $a = $b + 1
    }
    if ($hrs -gt 0) { $pm = [math]::Round($dMeas / $hrs, 2) }
    $pr = if ($null -ne $pm -and [double]$c.mean_W -gt 0) { $pm / [double]$c.mean_W } else { 0 }
    if ($dCal -ge 0.15 * [double]$c.energy_Wh -and $pr -ge 0.4 -and $pr -le 2.5) { $kk = $dMeas / $dCal; if ($kk -ge 0.6 -and $kk -le 1.4) { $k = [math]::Round($kk, 3); $w = [math]::Round($dCal / [double]$c.energy_Wh, 2) } }
  }
  if ($null -eq $k -and $null -eq $r) { return $null }
  return (New-Object PSObject -Property @{ battery = $id; start = $pts[0].T.ToString('o'); end = $pts[$n - 1].T.ToString('o'); k = $k; w = $w; r = $r; rn = $rs.Count; p = $pm })
}
# The calibration in use: capacity and curve x the weighted mean of the k since the calibration (weights: the share of the
# capacity each stay covered, half of it for a charge, halved every 60 days before the newest), once they cover 30 % of
# it in all; the resistance pooled with the calibration's (load steps as weights, halved every 60 days).
function ApplySegs($c0) {
  $c = $c0 | Select-Object *; $all = LoadSegs; $segs = @($all | Where-Object { [string]$_.battery -eq [string]$c.battery })
  $ks = @($segs | Where-Object { $null -ne $_.k -and $null -ne $_.w })
  if ($ks.Count) {
    $newest = [datetime]::MinValue; foreach ($g in $ks) { $t = [datetime]$g.end; if ($t -gt $newest) { $newest = $t } }
    $num = 0.0; $den = 0.0; $cover = 0.0
    foreach ($g in $ks) { $d = [math]::Pow(0.5, ($newest - [datetime]$g.end).TotalDays / 60); $num += [double]$g.w * $d * [double]$g.k; $den += [double]$g.w * $d; $cover += [double]$g.w }
    if ($cover -ge 0.3 -and $den -gt 0) {
      $K = [math]::Max(0.7, [math]::Min(1.15, $num / $den))
      $nd = @($ks | Where-Object { [string]$_.src -ne 'charge' }).Count
      $c | Add-Member -MemberType NoteProperty -Name seg_base -Value ([double]$c.energy_Wh) -Force; $c | Add-Member -MemberType NoteProperty -Name seg_n -Value $nd -Force; $c | Add-Member -MemberType NoteProperty -Name seg_nc -Value ($ks.Count - $nd) -Force
      $c.energy_Wh = [math]::Round([double]$c.energy_Wh * $K, 2)
      $nc = New-Object System.Collections.Generic.List[object]; foreach ($p in $c.curve) { $nc.Add(@([double]$p[0], [math]::Round([double]$p[1] * $K, 2))) }; $c.curve = $nc.ToArray() } }
  $rsg = @($segs | Where-Object { $null -ne $_.r -and $_.rn -gt 0 })
  if ($rsg.Count) {
    $rn = 0.0; $rr = 0.0; if ($c.r_ohm -and $c.r_steps) { $rn = [double]$c.r_steps; $rr = $rn * [double]$c.r_ohm }
    foreach ($g in $rsg) { $d = [math]::Pow(0.5, [math]::Max(0.0, ((Get-Date) - [datetime]$g.end).TotalDays) / 60); $rr += $d * [double]$g.rn * [double]$g.r; $rn += $d * [double]$g.rn }
    if ($rn -gt 0) { $c | Add-Member -MemberType NoteProperty -Name r_ohm -Value ([math]::Round([math]::Max(0.1, [math]::Min(0.8, $rr / $rn)), 2)) -Force } }
  return $c
}
# A cancelled calibration is not lost: the stays on battery it recorded that ended teach like any other discharge.
function LearnCancelled($st) { if ($st -and $st.step -eq 'recording' -and $st.start) { try { LearnDischarges ([datetime]$st.start) (Get-Date) } catch { LogError ('learn cancelled: ' + $_.Exception.Message) } } }

# ---------------------------------------------------------------- learning from every charge run to full
# A charge that ends full teaches where it slows down: the charger keeps its current until the battery's voltage reaches
# its limit, then the current falls to the end. The higher the internal resistance, the sooner that limit comes (x: the
# share of the usable capacity where the current starts to fall for good; a battery in good shape holds it to 70-85 %).
# With a calibration of this battery that learned the charge efficiency, it also checks the wear, apart from the
# discharges: the energy put in times the efficiency, against what the calibration says was missing at the plug-in (read
# from the voltage before it, as on battery).
# The stays on mains between two times that ended full; no $since: the last one only. An unplug under a minute does not
# split a charge.
function LearnCharges($since, [datetime]$until) {
  $id = BatteryId; $c0 = $script:calRaw
  if (-not $id -or -not $c0 -or [string]$c0.battery -ne $id -or [double]$c0.energy_Wh -le 0) { return }
  $from = if ($since) { [datetime]$since } else { $until.AddHours(-48) }
  $stays = New-Object System.Collections.Generic.List[object]; $cur = New-Object System.Collections.Generic.List[object]; $curAc = $null
  foreach ($s in (LogSamples $from $until)) { if ($s.Pc -gt 150) { continue }
    if ($cur.Count -and $s.Ac -ne $curAc) { $stays.Add((New-Object PSObject -Property @{ Ac = $curAc; P = $cur.ToArray() })); $cur.Clear() }
    $curAc = $s.Ac; $cur.Add($s) }
  if ($cur.Count) { $stays.Add((New-Object PSObject -Property @{ Ac = $curAc; P = $cur.ToArray() })) }
  $m = New-Object System.Collections.Generic.List[object]
  foreach ($x in $stays) { $n = $m.Count
    if ($x.Ac -and $n -ge 2 -and -not $m[$n-1].Ac -and $m[$n-2].Ac -and ($m[$n-1].P[$m[$n-1].P.Count - 1].T - $m[$n-1].P[0].T).TotalSeconds -lt 60) {
      $joined = $m[$n-2].P + $x.P; $m.RemoveAt($n - 1); $m[$n-2] = (New-Object PSObject -Property @{ Ac = $true; P = $joined }) }
    else { $m.Add($x) } }
  $idx = @(for ($i = 0; $i -lt $m.Count; $i++) { if ($m[$i].Ac) { $i } })
  if (-not $since -and $idx.Count) { $idx = @($idx[$idx.Count - 1]) }
  $segs = LoadSegs; $added = $false
  foreach ($i in $idx) { $st = $m[$i].P; $start = $st[0].T.ToString('o')
    if (@($segs | Where-Object { [string]$_.battery -eq $id -and [string]$_.src -eq 'charge' -and [string]$_.start -eq $start }).Count) { continue }
    $bat = if ($i -gt 0) { $m[$i - 1] } else { $null }; $prev = if ($i -gt 1) { $m[$i - 2] } else { $null }
    $g = ChargeCheck $st $bat $prev $id; if ($g) { $segs.Add($g); $added = $true } }
  if ($added) { SaveSegs $segs; $script:cal = LoadCalibration; ShowNote }
}
# One stay on mains ($st, its samples), the stay on battery before it ($bat) and the one before that ($prev).
function ChargeCheck($st, $bat, $prev, [string]$id) {
  $c0 = $script:calRaw; $n = $st.Count; $E0 = [double]$c0.energy_Wh
  $last = -1; $cn = 0; $maxPc = 0.0; for ($j = 0; $j -lt $n; $j++) { if ($st[$j].Pc -ge 0.3) { $last = $j; $cn++; if ($st[$j].Pc -gt $maxPc) { $maxPc = $st[$j].Pc } } }
  if ($cn -lt 20) { return $null }
  # Full: three samples not charging after the charge, at the full voltage the calibration learned less 0.15 V (not
  # learned: the charge ended in a taper), as the main window's "full".
  $jf = -1; $ni = 0; for ($j = $last + 1; $j -lt $n; $j++) { if ($st[$j].Pc -lt 0.3) { $ni++; if ($ni -eq 3) { $jf = $j; break } } }
  if ($jf -lt 0) { return $null }
  if ($c0.full_V -and [double]$c0.full_V -gt 0) { if ($st[$jf].V -lt [double]$c0.full_V - 0.15) { return $null } } elseif ($st[$last].Pc -gt 0.4 * $maxPc) { return $null }
  # Energy put in, and drawn from the battery meanwhile; a gap of 15 min or more while charging hides energy: nothing.
  $ein = 0.0; $eout = 0.0; $pts = New-Object System.Collections.Generic.List[object]
  for ($j = 1; $j -le $jf; $j++) { $h = ($st[$j].T - $st[$j-1].T).TotalHours
    if ($h -ge 0.25 -and $st[$j-1].Pc -ge 0.3 -and $st[$j].Pc -ge 0.3) { return $null }
    if ($h -gt 0 -and $h -lt 0.25) { $ein += $h * $st[$j-1].Pc; $eout += $h * $st[$j-1].Pd }
    if ($st[$j].Pc -ge 0.3 -and $st[$j].V -gt 0) { $pts.Add((New-Object PSObject -Property @{ T = $st[$j].T; E = $ein; I = $st[$j].Pc / $st[$j].V })) } }
  if ($pts.Count -lt 20 -or $ein -lt 0.1 * $E0) { return $null }
  # Where the current starts to fall for good: from the end back, every 5 min (median of the 2 min around), as long as
  # the current 15 min earlier was over 4.5 % higher. A fall from the very start of the charge is kept only when the
  # charge started low (the share comes out under 20 %): from higher up, the battery may have reached its limit sooner.
  $gE = New-Object System.Collections.Generic.List[double]; $gI = New-Object System.Collections.Generic.List[double]
  $np = $pts.Count; $t = $pts[$np - 1].T; $j = $np - 1
  while ($t -ge $pts[0].T) {
    while ($j -gt 0 -and $pts[$j].T -gt $t) { $j-- }
    $lo = $j; $hi = $j; while ($lo -gt 0 -and ($t - $pts[$lo - 1].T).TotalSeconds -le 60) { $lo-- }; while ($hi + 1 -lt $np -and ($pts[$hi + 1].T - $t).TotalSeconds -le 60) { $hi++ }
    $win = New-Object System.Collections.Generic.List[double]; for ($u = $lo; $u -le $hi; $u++) { $win.Add($pts[$u].I) }
    $gE.Add($pts[$j].E); $gI.Add((Median $win.ToArray())); $t = $t.AddMinutes(-5) }
  $q = 0; while ($q + 1 -lt $gI.Count -and $gI[[math]::Min($q + 3, $gI.Count - 1)] -gt 1.045 * $gI[$q]) { $q++ }
  $full = if ($script:cal) { [double]$script:cal.energy_Wh } else { $E0 }; $effX = if ($c0.charge_eff) { [double]$c0.charge_eff } else { 0.9 }
  $x = [math]::Round([math]::Max(0.0, [math]::Min(1.0, 1 - $effX * ($ein - $gE[$q]) / $full)), 2)
  if ($q -eq $gI.Count - 1 -and $x -gt 0.2) { $x = $null }
  # The wear: the level at the plug-in from the stay on battery just before (ended under 2 min before, settled: 8 min,
  # 30 when it started within 10 min of a charge; near the calibration's mean power), as k = energy stored / energy the
  # calibration says was missing. Not during a calibration, nor for a charge before the end of the calibration in use or
  # after the stay a calibration measured (it learns the efficiency: the check would agree by construction).
  $k = $null; $w = $null; $p = $null; $runs = RunStarts
  $calEnd = [datetime]::MinValue; if ($script:calDoneAt) { $calEnd = [datetime]$script:calDoneAt }
  $rmax = $null; foreach ($r in $runs) { if ($null -eq $rmax -or $r -gt $rmax) { $rmax = $r } }
  if ($rmax) { $re = $rmax.AddMinutes([double]$c0.minutes); if ($re -gt $calEnd) { $calEnd = $re } }
  if ($bat -and -not $bat.Ac -and $bat.P.Count -ge $EstWin -and $c0.charge_eff -and [double]$c0.charge_eff -gt 0 -and -not (GetState) -and $st[0].T -gt $calEnd) {
    $b = $bat.P; $nb = $b.Count; $b0 = $b[0].T; $b1 = $b[$nb - 1].T
    $inRun = @($runs | Where-Object { $_ -ge $b0.AddMinutes(-15) -and $_ -le $b1 }).Count
    if (($st[0].T - $b1).TotalSeconds -le 120 -and -not $inRun) {
      $lastCh = $null; if ($prev -and $prev.Ac) { foreach ($y in $prev.P) { if ($y.Pc -ge 0.3) { $lastCh = $y.T } } }
      $settle = if ($lastCh -and ($b0 - $lastCh).TotalMinutes -le 10) { 30 } else { 8 }
      $tail = $b[($nb - $EstWin)..($nb - 1)]; $pw = Median ($tail | ForEach-Object { $_.Pd }); $pr = if ([double]$c0.mean_W -gt 0) { $pw / [double]$c0.mean_W } else { 0 }
      if (($b1 - $b0).TotalMinutes -ge $settle -and $pr -ge 0.4 -and $pr -le 2.5) {
        $cc = $c0 | Select-Object battery, energy_Wh, mean_W, r_ohm, curve; if ($script:cal -and $script:cal.r_ohm) { $cc.r_ohm = $script:cal.r_ohm }
        $missing = $E0 - (EnergyLeft $cc (Veq $cc (Median ($tail | ForEach-Object { $_.V })) $pw))
        if ($missing -ge 0.4 * $E0) { $kk = ([double]$c0.charge_eff * $ein - $eout) / $missing
          if ($kk -ge 0.6 -and $kk -le 1.4) { $k = [math]::Round($kk, 3); $w = [math]::Round(0.5 * $missing / $E0, 2); $p = [math]::Round($pw, 2) } } } } }
  if ($null -eq $k -and $null -eq $x) { return $null }
  return (New-Object PSObject -Property @{ battery = $id; start = $st[0].T.ToString('o'); end = $st[$jf].T.ToString('o'); k = $k; w = $w; r = $null; rn = 0; p = $p; src = 'charge'; x = $x })
}

# ---------------------------------------------------------------- health
# From the monitor's own measurements: the charge efficiency (energy the battery gives back over the energy put in, the
# rest is lost as heat, more as it wears), up to where a charge run to full goes fast (the median of the last 3), the
# internal resistance; and the battery's own figures when Windows gives them (capacity when new, cycles). Each measure is
# judged against a battery in good shape (efficiency 90 % / 80 %, fast charge 70 % / 40 %, capacity 80 % / 65 % of new);
# the worst is the verdict. Trend: from the first calibration of this battery, once it is a month old.
$script:healthStr = ''
# A calibration date (yyyy-MM-dd) as the language says it short: "6 déc.", "Dec 6"; the year when it is not this one.
function DayShort([string]$s) {
  try { $d = [datetime]::ParseExact($s, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture) } catch { return $s }
  $fr = $Lang -eq 'fr'; $ci = New-Object Globalization.CultureInfo($(if ($fr) { 'fr-FR' } else { 'en-US' }))
  $f = if ($fr) { 'd MMM' } else { 'MMM d' }; if ($d.Year -ne (Get-Date).Year) { $f += $(if ($fr) { ' yyyy' } else { ', yyyy' }) }
  return $d.ToString($f, $ci)
}
function HealthText($c) {
  if (-not $c) { return '' }
  $id = [string]$c.battery; $all = LoadSegs; $xs = @($all | Where-Object { [string]$_.battery -eq $id -and $null -ne $_.x })
  $script:hLines = New-Object System.Collections.Generic.List[string]; $script:hGrade = -1
  if ($script:designWh -gt 0) { HealthJudged 'h_cap' ([double]$c.energy_Wh / $script:designWh) 0.8 0.65 'gf' }
  if ($c.charge_eff -and [double]$c.charge_eff -gt 0) { HealthJudged 'h_eff' ([double]$c.charge_eff) 0.9 0.8 'gm' }
  $xNow = $null; if ($xs.Count) { $xNow = Median (@($xs | Select-Object -Last 3) | ForEach-Object { [double]$_.x }) }
  if ($null -ne $xNow) { HealthJudged 'h_slow' $xNow 0.7 0.4 'gf' }
  if ($c.r_ohm -and [double]$c.r_ohm -gt 0) { $script:hLines.Add('   ' + (L 'h_r' ([double]$c.r_ohm))) }
  if ($script:cycles -gt 0) { $script:hLines.Add('   ' + (L 'h_cyc' $script:cycles)) }
  $hh = LoadHistory; $runs = @($hh | Where-Object { [string]$_.battery -eq $id -and -not $_.top } | Sort-Object { [datetime]::ParseExact([string]$_.date, 'yyyy-MM-dd', $null) })
  if ($runs.Count) {
    $first = $runs[0]; $d0 = [datetime]::ParseExact([string]$first.date, 'yyyy-MM-dd', $null)
    if (((Get-Date) - $d0).TotalDays -lt 30) { $script:hLines.Add('   ' + (L 'h_evo_wait')) }
    else {
      $evo = @(); $cap0 = RunCap $first
      if ([math]::Abs($cap0 - [double]$c.energy_Wh) -ge 0.05) { $evo += L 'h_evo_cap' $cap0 ([double]$c.energy_Wh) }
      if ($first.r_ohm -and $first.r_steps -and $c.r_ohm -and [math]::Abs([double]$first.r_ohm - [double]$c.r_ohm) -ge 0.01) { $evo += L 'h_evo_r' ([double]$first.r_ohm) ([double]$c.r_ohm) }
      if ($xs.Count -and $null -ne $xNow -and ([datetime]$xs[$xs.Count - 1].end - [datetime]$xs[0].end).TotalDays -ge 30) { $evo += L 'h_evo_slow' (100 * [double]$xs[0].x) (100 * $xNow) }
      if ($evo.Count) { $script:hLines.Add('   ' + (L 'h_evo' (DayShort ([string]$first.date)) ($evo -join ', '))) } } }
  $vk = @('h_none', 'h_good', 'h_fair', 'h_worn')[$script:hGrade + 1]
  return ((@(L 'h_head' (L $vk)) + $script:hLines.ToArray()) -join "`n")
}
# One measure judged good, fair or worn ($gw: the words for a feminine or masculine noun), then a battery in good shape's.
function HealthJudged([string]$key, [double]$v, [double]$good, [double]$fair, [string]$gw) {
  $g = if ($v -ge $good) { 0 } elseif ($v -ge $fair) { 1 } else { 2 }; if ($g -gt $script:hGrade) { $script:hGrade = $g }
  $script:hLines.Add('   ' + (L $key (100 * $v) (L ('h_' + $gw + $g)))); $script:hLines.Add('      ' + (L ($key + '_ok')))
}
# A charge recorded by an external logger (CSV columns time, voltage_mV, charge_mW): T, V, Pc.
function ChargeCsv($file) { @(Import-Csv $file | Where-Object { $_.voltage_mV } | ForEach-Object { (New-Object PSObject -Property @{ T = [datetime]::ParseExact($_.time, 'HH:mm:ss', $null); V = [double]$_.voltage_mV / 1000; Pc = [double]$_.charge_mW / 1000 }) }) }

# ---------------------------------------------------------------- estimate
$script:hist = New-Object System.Collections.Generic.List[object]
function Remember($s) { $script:hist.Add($s); while ($script:hist.Count -gt 0 -and ($s.T - $script:hist[0].T).TotalMinutes -gt 20) { $script:hist.RemoveAt(0) } }
function Estimate($cal) {
  $last = $script:hist[$script:hist.Count - 1]
  $vs = Median (@($script:hist | Select-Object -Last 5) | ForEach-Object { $_.V })
  $r = @{ Now = $last.T; V = $last.V; Vs = $vs; Veq = $null; Ac = ($last.Ac -or -not $last.Dis); Pc = $last.Pc; Pd = $null; Wh = $null; Pct = $null; Full = $null; Min = $null; Cut = $null; Off = $null; Level = 'grey'; Advice = '' }
  if ($r.Ac) { $r.Advice = if ($last.Pc -ge 0.3) { L 'onac_charging' $last.Pc } else { L 'onac_idle' }; return (New-Object PSObject -Property $r) }
  # On battery only battery samples count: the last samples on the charger would raise the voltage and zero the power.
  # The voltage shown and the end alarms use the last 5 samples; the energy left the last $EstWin (medians of each).
  $bat = @($script:hist | Where-Object { -not $_.Ac -and $_.Dis } | Select-Object -Last $EstWin); $b5 = @($bat | Select-Object -Last 5)
  $vs = Median ($b5 | ForEach-Object { $_.V }); $r.Vs = $vs
  $vw = Median ($bat | ForEach-Object { $_.V }); $pn = Median ($bat | ForEach-Object { $_.Pd })
  $pw = @($script:hist | Select-Object -Last 8 | Where-Object { $_.Pd -gt 1 } | ForEach-Object { $_.Pd })
  $p = if ($pw.Count) { Median $pw } elseif ($cal) { [double]$cal.mean_W } else { 12.0 }
  if ($cal) {
    $veq = Veq $cal $vw $pn
    $wh = EnergyLeft $cal $veq; $full = [double]$cal.energy_Wh; $cut = [double]$cal.cutoff_V + 0.07
    if ($null -ne $script:countWh) { $wh = [math]::Min($full, $script:countWh) }   # just unplugged: the count (Tick)
  }
  else {
    # Not calibrated: the Windows gauge is the only source, whatever the pack's cells (remaining and full charge capacity,
    # else its percentage). No voltage test then ($cut 0): the alarm follows the time left.
    if (-not $script:winFull) { $script:winFull = WinFullWh }; $full = if ($script:winFull -gt 0) { $script:winFull } else { 40.0 }
    $wh = if ($last.Rem -gt 0) { [math]::Min($full, $last.Rem) } else { $full * [math]::Max(0.0, (BatteryPct)) / 100 }; $veq = $vs; $cut = 0.0
  }
  $r.Veq = $veq; $r.Full = $full; $r.Pct = [math]::Max(0.0, [math]::Min(100.0, 100 * $wh / $full))
  $min = 60.0 * $wh / $p
  $w = @($script:hist | Where-Object { ($last.T - $_.T).TotalMinutes -le 10 -and -not $_.Ac })
  if ($w.Count -ge 12 -and $vs -lt ($cut + 1.1)) {
    $t0 = $w[0].T; $xs = @($w | ForEach-Object { ($_.T - $t0).TotalMinutes }); $ys = @($w | ForEach-Object { $_.V })
    $mx = ($xs | Measure-Object -Average).Average; $my = ($ys | Measure-Object -Average).Average; $num = 0.0; $den = 0.0
    for ($i = 0; $i -lt $w.Count; $i++) { $num += ($xs[$i] - $mx) * ($ys[$i] - $my); $den += ($xs[$i] - $mx) * ($xs[$i] - $mx) }
    if ($den -gt 0) { $slope = $num / $den; if ($slope -lt -0.002) { $m2 = ($vs - $cut) / (-$slope); if ($m2 -lt $min) { $min = [math]::Max(0.0, $m2) } } }
  }
  $r.Pd = $p; $r.Wh = $wh; $r.Min = $min; $r.Cut = $last.T.AddMinutes($min); $r.Off = $last.T.AddMinutes([math]::Max(0.0, $min - $script:MarginMin))
  if ($min -le $script:MarginMin -or $vs -le ($cut + 0.6)) { $r.Level = 'red'; $r.Advice = L 'shutdown_now' }
  else { $r.Level = if ($min -le 30) { 'orange' } else { 'green' }; $r.Advice = L 'shutdown_before' $r.Off.ToString('HH:mm') }
  return (New-Object PSObject -Property $r)
}

# ---------------------------------------------------------------- calibration steps (state persisted)
function GetState { if (Test-Path $StateFile) { return (FromJson (ReadText $StateFile)) }; return $null }
function SetState($step, $extra) { $o = @{ step = $step; since = (Get-Date).ToString('o') }; $prev = GetState; if ($prev) { foreach ($k in 'full_V', 'partial', 'start_pct') { if ($null -ne $prev.$k) { $o[$k] = $prev.$k } } }
  if ($extra) { foreach ($k in $extra.Keys) { $o[$k] = $extra[$k] } }; (ToJson $o) | Set-Content $StateFile -Encoding UTF8; ShowNote }
function ClearState { foreach ($f in $StateFile, $RunFile) { if (Test-Path $f) { Remove-Item $f } }; ShowNote }
# The main window note shows the calibration step: it follows every state change at once, never a sample later.
function ShowNote { if ($script:lN) { $script:lN.Text = NoteText; DetLayout } }
$PowerKeys = @(@('SUB_BATTERY', 'BATACTIONCRIT', 'k_crit'), @('SUB_BATTERY', 'BATACTIONLOW', 'k_low'), @('SUB_SLEEP', 'STANDBYIDLE', 'k_sleep'), @('SUB_SLEEP', 'HIBERNATEIDLE', 'k_hib'))
# powercfg ends a setting with its current AC then DC index ("...: 0x00000000"), in every language: the last two lines.
# Not found (no such setting, or another layout): both null.
function PowerIdx($out) {
  $l = @($out | ForEach-Object { [string]$_ } | Where-Object { $_.Trim() }); $v = @()
  if ($l.Count -ge 2) { foreach ($x in $l[-2], $l[-1]) { if ($x -match ':\s*0x([0-9a-fA-F]+)\s*$') { $v += [Convert]::ToInt32($matches[1], 16) } } }
  if ($v.Count -eq 2) { return (New-Object PSObject -Property @{ AC = $v[0]; DC = $v[1] }) }; return (New-Object PSObject -Property @{ AC = $null; DC = $null })
}
function DcValue($sub, $set) { (PowerIdx (powercfg /q SCHEME_CURRENT $sub $set)).DC }
function PowerCheck { foreach ($k in $PowerKeys) { (New-Object PSObject -Property @{ Key = $k[2]; Ok = ((DcValue $k[0] $k[1]) -eq 0) }) } }
# One setting at a time: a refused one does not stop the others, and the error names it with powercfg's own words.
function PowerApply {
  $ErrorActionPreference = 'Continue'; $bad = @()   # powercfg's error output is captured, not thrown
  foreach ($k in $PowerKeys) { $o = @(powercfg /setdcvalueindex SCHEME_CURRENT $k[0] $k[1] 0 2>&1); if ($LASTEXITCODE) { $bad += '{0} ({1})' -f (L $k[2]), ((@($o | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ }) -join ' ')) } }
  powercfg /setactive SCHEME_CURRENT | Out-Null
  if ($bad.Count) { throw ($bad -join '; ') }
}
# Versions before 2026-12-06 wrote decimal commas under a French Windows (2026-12-06 10:46:40,10,723,14,43): five fields
# are read back as time, volts, watts.
function RunPoints($file = $RunFile) {
  if (-not (Test-Path $file)) { return @() }
  @(Get-Content $file | Select-Object -Skip 1 | ForEach-Object { $f = $_.Split(','); if ($f.Count -eq 5) { $f = @($f[0], ($f[1] + '.' + $f[2]), ($f[3] + '.' + $f[4])) }
    if ($f.Count -eq 3 -or $f.Count -eq 4) { (New-Object PSObject -Property @{ T = [datetime]::ParseExact($f[0], 'yyyy-MM-dd HH:mm:ss', $null); V = [double]$f[1]; Pd = [double]$f[2]; Rem = $(if ($f.Count -eq 4) { [double]$f[3] } else { 0.0 }) }) } })
}
# Curves built before 2026-12-11 used the raw voltage, which a heavy load pulls down: the curve kept flat steps and put
# too much energy at the low voltages, and the discharges since learned a wrong k against it. Rebuilds the curve of each
# recorded discharge from its run file (the same run: same day and energy), then the calibration in use from the
# history, and drops the k learned since. Returns how many curves were rebuilt.
function RebuildCurves {
  $id = BatteryId; if (-not $id) { return 0 }
  $h = LoadHistory; $n = 0
  foreach ($f in @(Get-ChildItem $Dir -Filter 'calibration-run-*.csv' -ErrorAction SilentlyContinue | Sort-Object Name)) {
    $pts = @(RunPoints $f.FullName); if ($pts.Count -lt 20 -or -not @($pts | Where-Object { $_.Pd -ge 1 }).Count) { continue }
    $run = BuildCurve $pts
    foreach ($r in $h) {
      if ([string]$r.battery -eq $id -and -not $r.top -and [string]$r.date -eq [string]$run.date -and [math]::Abs([double]$r.energy_Wh - [double]$run.energy_Wh) -lt 0.05) {
        if ((ToJson $r.curve) -ne (ToJson $run.curve)) { $r.curve = $run.curve; $n++ }; break } } }
  if ($n -eq 0) { return 0 }
  SaveHistory $h
  if (Test-Path $CalFile) { $c = FromJson (ReadText $CalFile); if ([string]$c.battery -eq $id) { (ToJson (CombineRuns @($h | Where-Object { [string]$_.battery -eq $id }))) | Set-Content $CalFile -Encoding UTF8 } }
  $sg = LoadSegs; foreach ($g in $sg) { if ([string]$g.battery -eq $id) { $g.k = $null; $g.w = $null } }; SaveSegs $sg
  $script:cal = LoadCalibration
  return $n
}
# The charge current and voltage of the recharge that followed each recorded discharge, from the logs (versions before
# 2026-12-12 learned the power only, before 2026-12-13 no voltage). The recharge: the first stay on mains within a day after the run's last point (an unplug
# under a minute does not end it), from empty, up to where the charge stopped (under 0.3 W for 10 minutes on mains):
# full (1) when the voltage then reached the full voltage less 0.1 V, else the energy put in times the charge
# efficiency (0.9 when unknown) over the capacity (a battery saver stops it at 60-80 %). A full charge whose energy does
# not match the discharge before it (efficiency outside 0.5-0.98, the limits of LearnCharge) began unseen, the laptop
# off: it teaches nothing. $repair: only drops the profiles such charges left in the history, learns none.
# Returns how many discharges changed.
function LearnCurrents([bool]$repair = $false) {
  $id = BatteryId; $c = $script:calRaw; if (-not $id -or -not $c -or [string]$c.battery -ne $id -or [double]$c.energy_Wh -le 0) { return 0 }
  $h = LoadHistory; $n = 0
  foreach ($f in @(Get-ChildItem $Dir -Filter 'calibration-run-*.csv' -ErrorAction SilentlyContinue | Sort-Object Name)) {
    if (-not ($f.Name -match '^calibration-run-(\d{4})(\d{2})(\d{2})-\d{4}\.csv$')) { continue }; $day = '{0}-{1}-{2}' -f $matches[1], $matches[2], $matches[3]
    $r = @($h | Where-Object { [string]$_.battery -eq $id -and -not $_.top -and [string]$_.date -eq $day }) | Select-Object -Last 1; if (-not $r) { continue }
    $rp = @(RunPoints $f.FullName); if (-not $rp.Count) { continue }; $tEnd = $rp[$rp.Count - 1].T
    $ss = LogSamples ($tEnd.AddSeconds(1)) ($tEnd.AddDays(1)); $a0 = -1; for ($i = 0; $i -lt $ss.Count; $i++) { if ($ss[$i].Ac) { $a0 = $i; break } }; if ($a0 -lt 0) { continue }
    # The stay on mains; an unplug under a minute does not end it.
    $stay = New-Object System.Collections.Generic.List[object]; $i = $a0
    while ($i -lt $ss.Count) {
      if (-not $ss[$i].Ac) { $nx = -1; for ($q = $i; $q -lt $ss.Count; $q++) { if ($ss[$q].Ac) { $nx = $q; break } }
        if ($nx -lt 0 -or ($ss[$nx].T - $ss[$i].T).TotalSeconds -ge 60) { break }
        for ($q = $i; $q -lt $nx; $q++) { $stay.Add($ss[$q]) }; $i = $nx; continue }
      $stay.Add($ss[$i]); $i++ }
    $end = -1; $charged = $false
    for ($j = 0; $j -lt $stay.Count; $j++) { if ($stay[$j].Pc -ge 0.3) { $charged = $true; continue }; if (-not $charged) { continue }
      $last = $j; $more = $false; for ($q = $j; $q -lt $stay.Count -and ($stay[$q].T - $stay[$j].T).TotalSeconds -le 600; $q++) { $last = $q; if ($stay[$q].Pc -ge 0.3) { $more = $true } }
      if (-not $more -and ($stay[$last].T - $stay[$j].T).TotalSeconds -ge 540) { $end = $j; break } }
    if ($end -lt 0) { continue }
    $pts = New-Object System.Collections.Generic.List[object]; for ($i = 0; $i -le $end; $i++) { $pts.Add($stay[$i]) }
    $ein = 0.0; for ($i = 1; $i -lt $pts.Count; $i++) { $hh = ($pts[$i].T - $pts[$i-1].T).TotalHours; if ($hh -gt 0 -and $hh -lt 0.25) { $ein += $hh * [double]$pts[$i-1].Pc } }
    $fullV = if ($r.full_V) { [double]$r.full_V } elseif ($c.full_V) { [double]$c.full_V } else { 99.0 }
    $eff = if ($r.charge_eff) { [double]$r.charge_eff } elseif ($c.charge_eff) { [double]$c.charge_eff } else { 0.9 }
    $x1 = if ([double]$pts[$end].V -ge $fullV - 0.1) { 1.0 } else { [math]::Min(1.0, $ein * $eff / [double]$c.energy_Wh) }
    $e = if ($ein -gt 0) { [double]$r.energy_Wh / $ein } else { 99.0 }
    $bad = $x1 -eq 1.0 -and -not $r.partial -and ($e -lt 0.5 -or $e -gt 0.98)
    if ($repair) { if ($bad -and $r.charge_A) { $r.charge_A = $null; if ($r.charge_V) { $r.charge_V = $null }; $n++ }; continue }
    if ($bad) { continue }
    $cur = ChargeCurrent $pts 0 $x1; if ($cur) { $r | Add-Member -MemberType NoteProperty -Name charge_A -Value ([double[]]$cur) -Force; $n++
      $cv = ChargeCurrent $pts 0 $x1 $true; if ($cv) { $r | Add-Member -MemberType NoteProperty -Name charge_V -Value ([double[]]$cv) -Force } } }
  if ($n -eq 0) { return 0 }
  SaveHistory $h; (ToJson (CombineRuns @($h | Where-Object { [string]$_.battery -eq $id }))) | Set-Content $CalFile -Encoding UTF8
  $script:cal = LoadCalibration
  return $n
}
# A stay on battery that started full (a charge had just filled the battery) gives the top of the discharge curve
# without a full calibration: the energy left at each point is the capacity in use (the calibrations' times what the
# discharges since taught, so that the wear already learned is not counted twice) less what the stay gave since full. Only its first stretch without a gap (asleep, the energy given is unknown), and only when that
# stretch gave at least a quarter of the capacity; not a calibration run. Kept in the history as a top run (top, e_ref =
# that capacity, start), the newest 10 per battery; CombineRuns uses it. $since $null: the stay that just ended.
# Returns how many were added.
function LearnTopRuns($since, [datetime]$until) {
  $id = BatteryId; $c = $script:calRaw
  if (-not $id -or (GetState) -or -not $c -or [string]$c.battery -ne $id -or -not $c.full_V -or [double]$c.energy_Wh -le 0) { return 0 }
  $fv = [double]$c.full_V; $cap = if ($script:cal) { [double]$script:cal.energy_Wh } else { [double]$c.energy_Wh }
  $from = if ($since) { [datetime]$since } else { $until.AddDays(-2) }
  $stays = New-Object System.Collections.Generic.List[object]; $cur = New-Object System.Collections.Generic.List[object]
  foreach ($s in (LogSamples $from $until)) {
    if ($s.Ac) { if ($cur.Count -ge 40) { $stays.Add($cur) }; $cur = New-Object System.Collections.Generic.List[object] }
    else { $cur.Add((New-Object PSObject -Property @{ T = $s.T; V = [double]$s.V; Pd = [double]$s.Pd; Rem = 0.0 })) } }
  if (-not $since -and $stays.Count) { $l = $stays[$stays.Count - 1]; $stays = New-Object System.Collections.Generic.List[object]; $stays.Add($l) }
  $h = LoadHistory; $n = 0; $runs = @(RunStarts)
  foreach ($st in $stays) {
    $seg = New-Object System.Collections.Generic.List[object]; $seg.Add($st[0])
    for ($i = 1; $i -lt $st.Count; $i++) { if (($st[$i].T - $seg[$seg.Count - 1].T).TotalSeconds -gt 120) { break }; $seg.Add($st[$i]) }
    $t0 = $seg[0].T; $t1 = $st[$st.Count - 1].T
    $v3 = ($seg | Select-Object -First 3 | Measure-Object V -Maximum).Maximum
    if ($seg.Count -lt 40 -or $v3 -lt $fv - 0.15) { continue }
    if (@($runs | Where-Object { $_ -ge $t0.AddSeconds(-900) -and $_ -le $t1 }).Count) { continue }
    $start = $t0.ToString('s')
    if (@($h | Where-Object { [string]$_.battery -eq $id -and $_.top -and [string]$_.start -eq $start }).Count) { continue }
    $run = BuildCurve $seg.ToArray(); $offset = $cap - [double]$run.energy_Wh
    if ([double]$run.energy_Wh -lt 0.25 * $cap -or $offset -lt 0) { continue }
    $run.curve = @($run.curve | ForEach-Object { ,@([double]$_[0], [math]::Round([double]$_[1] + $offset, 2)) })
    $run | Add-Member -MemberType NoteProperty -Name top -Value $true -Force
    $run | Add-Member -MemberType NoteProperty -Name e_ref -Value ([math]::Round($cap, 2)) -Force
    $run | Add-Member -MemberType NoteProperty -Name start -Value $start -Force
    if (-not @($h | Where-Object { [string]$_.battery -eq $id -and -not $_.top }).Count) { $h.Add(($c | Select-Object * -ExcludeProperty File, Matches, runs, seg_base, seg_n)) }
    $h.Add($run); $n++ }
  if ($n -eq 0) { return 0 }
  $tops = @($h | Where-Object { [string]$_.battery -eq $id -and $_.top } | Sort-Object { [string]$_.start })
  if ($tops.Count -gt 10) { $drop = @($tops[0..($tops.Count - 11)]); $keep = New-Object System.Collections.Generic.List[object]; foreach ($r in $h) { if (-not ($drop | Where-Object { [object]::ReferenceEquals($_, $r) })) { $keep.Add($r) } }; $h = $keep }
  SaveHistory $h; (ToJson (CombineRuns @($h | Where-Object { [string]$_.battery -eq $id }))) | Set-Content $CalFile -Encoding UTF8
  $script:cal = LoadCalibration; ShowNote
  return $n
}
function FinishCalibration {
  $pts = @(RunPoints)
  if ($pts.Count -lt 20) { ClearState; return (L 's5_bad' (Fmt 0) 0) }
  $mins = ($pts[$pts.Count - 1].T - $pts[0].T).TotalMinutes; $drop = ($pts | Select-Object -First 5 | Measure-Object V -Maximum).Maximum - $pts[$pts.Count - 1].V
  if ($mins -lt 20 -or $drop -lt 0.8) { ClearState; return (L 's5_bad' (Fmt $mins) $drop) }
  if (-not @($pts | Where-Object { $_.Pd -ge 1 }).Count) { ClearState; return (L 's5_nopower') }
  $run = BuildCurve $pts
  # Learned at step 1: the voltage of the full battery once the charger stopped. The charge efficiency cannot be measured
  # by this run (its charge did not start from empty): the combination keeps the earlier values.
  $st = GetState; if ($st -and $st.full_V) { $run | Add-Member -MemberType NoteProperty -Name full_V -Value ([double]$st.full_V) }
  # Started before the battery was full: its capacity comes from the Windows percentage at the unplug (RunCap).
  if ($st -and $st.partial) { $run | Add-Member -MemberType NoteProperty -Name partial -Value $true; if ([double]$st.start_pct -gt 0) { $run | Add-Member -MemberType NoteProperty -Name start_pct -Value ([double]$st.start_pct) } }
  $prev = $script:cal; $same = $prev -and [string]$prev.battery -eq [string]$run.battery
  # Only a discharge ended by the battery's cut teaches anything: one stopped by Windows (shutdown, sleep) would pull every
  # later estimate down. The calibration in use must find under 20 % left at the last samples.
  if ($same) {
    $tail = @($pts | Select-Object -Last 5); $left = EnergyLeft $prev (Veq $prev (Median ($tail | ForEach-Object { $_.V })) (Median ($tail | ForEach-Object { $_.Pd })))
    if ($left -gt 0.2 * [double]$prev.energy_Wh) { Copy-Item $RunFile (Join-Path $Dir ('calibration-run-' + $pts[0].T.ToString('yyyyMMdd-HHmm') + '-not-cut.csv')); ClearState; return (L 's5_nocut' $left (100 * $left / [double]$prev.energy_Wh)) }
  }
  $err = if ($same) { RunError $prev $pts } else { $null }
  # The calibration in use joins the history first if it is not there (built-in one, or one made by an older version).
  $hist = LoadHistory
  $base = if ($script:calRaw) { $script:calRaw } else { $prev }
  if ($same -and -not @($hist | Where-Object { [string]$_.battery -eq [string]$run.battery -and -not $_.top }).Count) { $hist.Add(($base | Select-Object * -ExcludeProperty File, Matches, runs, seg_base, seg_n)) }
  $hist.Add($run); SaveHistory $hist
  $sg = LoadSegs; foreach ($g in $sg) { if ([string]$g.battery -eq [string]$run.battery) { $g.k = $null; $g.w = $null } }; SaveSegs $sg; $script:calDoneAt = Get-Date
  $runs = @($hist | Where-Object { [string]$_.battery -eq [string]$run.battery }); $cal = CombineRuns $runs
  (ToJson $cal) | Set-Content $CalFile -Encoding UTF8
  Copy-Item $RunFile (Join-Path $Dir ('calibration-run-' + $pts[0].T.ToString('yyyyMMdd-HHmm') + '.csv')); ClearState
  $txt = L 's5_txt' (Fmt $run.minutes) $run.mean_W $run.energy_Wh $run.cutoff_V
  if ($runs.Count -gt 1) { $txt += "`n" + (L $(if ($runs.Count -eq 2) { 's5_more1' } else { 's5_more' }) ($runs.Count - 1) $cal.energy_Wh $cal.r_ohm) }
  if ($err) { $txt += "`n" + (L 's5_err' $err.Mean (100 * $err.Mean / $run.energy_Wh) $err.Max) }
  if ($run.partial -and $run.start_pct) { $txt += "`n" + (L 's5_partial' $run.start_pct (RunCap $run)) }
  $script:lastRun = $run
  return $txt
}

# ---------------------------------------------------------------- Windows power settings (current plan)
$PowerFile = Join-Path $Dir 'power-backup.json'
$Settings = @(
  @{ Key = 'pw_sleep';    Sub = 'SUB_SLEEP';   Set = 'STANDBYIDLE';   Kind = 'min' },
  @{ Key = 'pw_hib';      Sub = 'SUB_SLEEP';   Set = 'HIBERNATEIDLE'; Kind = 'min' },
  @{ Key = 'pw_disp';     Sub = 'SUB_VIDEO';   Set = 'VIDEOIDLE';     Kind = 'min' },
  @{ Key = 'pw_lowact';   Sub = 'SUB_BATTERY'; Set = 'BATACTIONLOW';  Kind = 'act' },
  @{ Key = 'pw_lowlvl';   Sub = 'SUB_BATTERY'; Set = 'BATLEVELLOW';   Kind = 'pct' },
  @{ Key = 'pw_critact';  Sub = 'SUB_BATTERY'; Set = 'BATACTIONCRIT'; Kind = 'act' },
  @{ Key = 'pw_critlvl';  Sub = 'SUB_BATTERY'; Set = 'BATLEVELCRIT';  Kind = 'pct' },
  @{ Key = 'pw_lid';      Sub = 'SUB_BUTTONS'; Set = 'LIDACTION';     Kind = 'act' },
  @{ Key = 'pw_pbtn';     Sub = 'SUB_BUTTONS'; Set = 'PBUTTONACTION'; Kind = 'act' })
# Hidden settings included (/qh); a Windows without /qh: /q.
function PowerRead($sub, $set) { $r = PowerIdx (powercfg /qh SCHEME_CURRENT $sub $set); if ($null -eq $r.AC) { $r = PowerIdx (powercfg /q SCHEME_CURRENT $sub $set) }; return $r }
function PowerReadAll { $h = (New-Object Collections.Specialized.OrderedDictionary); foreach ($s in $Settings) { $h[$s.Set] = PowerRead $s.Sub $s.Set }; return $h }
function PowerWrite($sub, $set, $ac, $dc) {
  if ($null -ne $ac) { powercfg /setacvalueindex SCHEME_CURRENT $sub $set $ac | Out-Null; if ($LASTEXITCODE) { throw "powercfg $set AC exit $LASTEXITCODE" } }
  if ($null -ne $dc) { powercfg /setdcvalueindex SCHEME_CURRENT $sub $set $dc | Out-Null; if ($LASTEXITCODE) { throw "powercfg $set DC exit $LASTEXITCODE" } }
}
function PowerActivate { powercfg /setactive SCHEME_CURRENT | Out-Null }
function PowerBackup {
  $all = PowerReadAll; $o = @{ saved = (Get-Date).ToString('yyyy-MM-dd HH:mm'); values = (New-Object Collections.Specialized.OrderedDictionary) }
  foreach ($k in $all.Keys) { $o.values[$k] = @{ AC = $all[$k].AC; DC = $all[$k].DC } }
  (ToJson $o) | Set-Content $PowerFile -Encoding UTF8; return $o.saved
}
function PowerDisableAll {
  foreach ($s in $Settings | Where-Object { @('STANDBYIDLE', 'HIBERNATEIDLE', 'BATACTIONLOW', 'BATACTIONCRIT') -contains $_.Set }) { PowerWrite $s.Sub $s.Set 0 0 }
  PowerActivate
}
function PowerRestore {
  if (-not (Test-Path $PowerFile)) { return $null }
  $b = FromJson (ReadText $PowerFile)
  foreach ($s in $Settings) { $v = $b.values.($s.Set); if ($v) { PowerWrite $s.Sub $s.Set $v.AC $v.DC } }
  PowerActivate; return $b.saved
}

# ---------------------------------------------------------------- app settings (alarm)
$AppFile = Join-Path $Dir 'settings.json'
$App = @{ margin = 10; alarm = $true; fullSound = $true; designId = ''; designWh = 0; details = $false; conserve = $false; consAsk = ''; consNext = ''; consRestore = $false; consLevel = 60; chargeScan = $false; curvesAtPower = $false; currentScan = $false; chargeMean = $false; chargeVScan = $false; chargeVRepair = $false; topRunScan = $false; updCheck = $false; updInstall = $false; updLast = ''; lang = '' }
if (Test-Path $AppFile) { try { $j = FromJson (ReadText $AppFile); if ($j.margin) { $App.margin = [int]$j.margin }; if ($null -ne $j.alarm) { $App.alarm = [bool]$j.alarm }; if ($null -ne $j.fullSound) { $App.fullSound = [bool]$j.fullSound }; if ($null -ne $j.details) { $App.details = [bool]$j.details }; if ($null -ne $j.conserve) { $App.conserve = [bool]$j.conserve }; if ($j.consAsk) { $App.consAsk = [string]$j.consAsk }; if ($j.consNext) { $App.consNext = [string]$j.consNext }; if ($null -ne $j.consRestore) { $App.consRestore = [bool]$j.consRestore }; if (@(60, 70, 80) -contains [int]$j.consLevel) { $App.consLevel = [int]$j.consLevel }; if ($j.designId) { $App.designId = [string]$j.designId; $App.designWh = [double]$j.designWh }; if ($null -ne $j.chargeScan) { $App.chargeScan = [bool]$j.chargeScan }; if ($null -ne $j.curvesAtPower) { $App.curvesAtPower = [bool]$j.curvesAtPower }; if ($null -ne $j.currentScan) { $App.currentScan = [bool]$j.currentScan }; if ($null -ne $j.chargeMean) { $App.chargeMean = [bool]$j.chargeMean }; if ($null -ne $j.chargeVScan) { $App.chargeVScan = [bool]$j.chargeVScan }; if ($null -ne $j.chargeVRepair) { $App.chargeVRepair = [bool]$j.chargeVRepair }; if ($null -ne $j.topRunScan) { $App.topRunScan = [bool]$j.topRunScan }; if ($null -ne $j.updCheck) { $App.updCheck = [bool]$j.updCheck }; if ($null -ne $j.updInstall) { $App.updInstall = [bool]$j.updInstall }; if ($j.updLast) { $App.updLast = [string]$j.updLast }; if (@('en', 'fr') -contains [string]$j.lang) { $App.lang = [string]$j.lang } } catch {} }
$script:MarginMin = $App.margin
function SaveApp { (ToJson $App) | Set-Content $AppFile -Encoding UTF8 }
# Capacity of the battery when new, from the Windows battery report (WMI BatteryStaticData fails on some laptops), read once
# per battery and kept in settings.json.
function DesignWh {
  $id = BatteryId; if ($App.designId -eq $id -and $App.designWh -gt 0) { return [double]$App.designWh }
  try { $x = Join-Path $env:TEMP 'battery-monitor-report.xml'; powercfg /batteryreport /xml /output $x | Out-Null; [xml]$r = ReadText $x; Remove-Item $x
        $d = [double](@($r.BatteryReport.Batteries.Battery)[0].DesignCapacity) / 1000; if ($d -gt 0) { $App.designId = $id; $App.designWh = $d; SaveApp; return $d } } catch {}
  return 0
}

# Charge cycles, when the battery gives them (WMI BatteryCycleCount; many batteries say 0 or nothing).
function BatteryCycles { try { $n = [int](Get-WmiObject -Namespace root\wmi -Class BatteryCycleCount -ErrorAction Stop | Select-Object -First 1).CycleCount; if ($n -gt 0 -and $n -lt 100000) { return $n } } catch {}; return 0 }

# ---------------------------------------------------------------- updates
# New versions come from the releases of github.com/jolavillette/battery-monitor: tag v<commits>, assets
# BatteryMonitor-win-<version>.zip, the Mac .dmg and SHA256SUMS. Two settings, both off by default: updCheck asks GitHub
# once a day, updInstall then installs a newer version by itself; Settings also has "Check now" and "Install vN". The
# network work runs in a child process (-Update check|install), so the window never waits on it: the child writes its
# result in update\latest.json or update\install.json, the window reads them. A development build (no commit count, or
# -dirty) is never replaced, and nothing installs during a calibration.
# An install downloads the package and SHA256SUMS, checks the zip's SHA-256 and unpacks it while the window still runs,
# then asks the window to quit, runs the package's install.ps1 -Quiet (the logon shortcut kept as it was) and starts the
# monitor again: the new version, or the old one if the installer failed; in the notification area if the window was
# hidden. The child runs from a copy (update\updater.ps1): install.ps1 stops every process of the installed script.
$UpdRepo = 'jolavillette/battery-monitor'
$UpdDir = Join-Path $Dir 'update'; $UpdFile = Join-Path $UpdDir 'latest.json'; $UpdInstFile = Join-Path $UpdDir 'install.json'
$InstallDir = Join-Path $env:LOCALAPPDATA 'Programs\BatteryMonitor'
function VersionCount([string]$v) { $p = $v.Split('-'); $n = 0; if ($p.Count -ge 3 -and -not $v.EndsWith('-dirty') -and [int]::TryParse($p[1], [ref]$n)) { return $n }; return 0 }
function ErrText($e) { while ($e.InnerException) { $e = $e.InnerException }; return $e.Message }
function WriteUpd([string]$f, $h) { $t = $f + '.tmp'; (ToJson $h) | Set-Content $t -Encoding UTF8; if (Test-Path $f) { Remove-Item $f -Force }; Move-Item $t $f }
# HTTPS GET, to a file or as text. GitHub needs TLS 1.2: Windows 7 has it only with its .NET update (else the check
# fails and says why).
function WebGet([string]$url, [string]$file) {
  try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor 3072 } catch {}
  $rq = [Net.HttpWebRequest]::Create($url); $rq.UserAgent = 'BatteryMonitor/' + $AppVersion; $rq.Accept = 'application/vnd.github+json, */*'; $rq.Timeout = 30000; $rq.ReadWriteTimeout = 60000
  $rs = $rq.GetResponse()
  try { $in = $rs.GetResponseStream()
        if (-not $file) { return (New-Object IO.StreamReader($in, [Text.Encoding]::UTF8)).ReadToEnd() }
        $out = [IO.File]::Create($file); try { $buf = New-Object byte[] 65536; while (($k = $in.Read($buf, 0, $buf.Length)) -gt 0) { $out.Write($buf, 0, $k) } } finally { $out.Close() } }
  finally { $rs.Close() }
}
# Child: the latest release, written to latest.json (with the error if the check failed).
function UpdCheck {
  $r = @{ checked = (Get-Date).ToString('o'); tag = ''; num = 0; version = ''; zip = ''; sums = ''; page = "https://github.com/$UpdRepo/releases"; error = '' }
  try {
    $j = FromJson (WebGet "https://api.github.com/repos/$UpdRepo/releases/latest" '')
    $r.tag = [string]$j.tag_name; if ($j.html_url) { $r.page = [string]$j.html_url }; if ($r.tag -match '^v(\d+)$') { $r.num = [int]$matches[1] }
    foreach ($a in @($j.assets)) { $nm = [string]$a.name
      if ($nm -match '^BatteryMonitor-win-(.+)\.zip$') { $r.version = $matches[1]; $r.zip = [string]$a.browser_download_url } elseif ($nm -eq 'SHA256SUMS') { $r.sums = [string]$a.browser_download_url } }
    if (-not $r.num -or -not $r.zip -or (VersionCount $r.version) -ne $r.num) { $r.error = $r.tag + ': ' + (L 'upd_nopkg') } elseif (-not $r.sums) { $r.error = $r.tag + ': ' + (L 'upd_nosums') }
  } catch { $r.error = ErrText $_.Exception }
  WriteUpd $UpdFile $r
}
# PowerShell 2.0 (.NET 3.5) has no ZipFile: the Windows shell unpacks the zip there.
function Unzip([string]$zip, [string]$to) {
  try { Add-Type -AssemblyName System.IO.Compression.FileSystem; [IO.Compression.ZipFile]::ExtractToDirectory($zip, $to); return } catch {}
  $sh = New-Object -ComObject Shell.Application; $sh.NameSpace($to).CopyHere($sh.NameSpace($zip).Items(), 0x14)
}
# Child: download, check, unpack, then the window quits and the installer runs (see above).
function UpdInstall {
  $st = @{ step = 'download'; version = ''; error = ''; t = (Get-Date).ToString('o') }; $quit = $false; $work = Join-Path $UpdDir 'new'
  try {
    $u = $null; if (Test-Path $UpdFile) { $u = FromJson (ReadText $UpdFile) }
    if (-not $u -or $u.error -or -not $u.zip -or (VersionCount $AppVersion) -eq 0 -or [int]$u.num -le (VersionCount $AppVersion)) { throw (L 'upd_nocheck') }
    $st.version = [string]$u.version; WriteUpd $UpdInstFile $st
    if (Test-Path $work) { Remove-Item $work -Recurse -Force }; New-Item -ItemType Directory $work | Out-Null
    $name = 'BatteryMonitor-win-' + $u.version + '.zip'; $zip = Join-Path $work $name; WebGet ([string]$u.zip) $zip
    $want = ''; foreach ($line in (WebGet ([string]$u.sums) '').Split("`n")) { if ($line.Trim() -match '^([0-9a-fA-F]{64}) +\*?(\S+)$' -and $matches[2] -eq $name) { $want = $matches[1].ToLower() } }
    $fs = [IO.File]::OpenRead($zip); try { $got = [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash($fs)).Replace('-', '').ToLower() } finally { $fs.Close() }
    if (-not $want -or $got -ne $want) { throw (L 'upd_badsum') }
    Unzip $zip $work; $pkg = Join-Path $work ('BatteryMonitor-' + $u.version); $ins = Join-Path $pkg 'install.ps1'; $new = Join-Path $pkg 'battery-monitor.ps1'
    for ($i = 0; $i -lt 60 -and -not ((Test-Path $ins) -and (Test-Path $new) -and (Test-Path (Join-Path $pkg 'start.vbs'))); $i++) { Start-Sleep -Milliseconds 500 }
    if (-not (Test-Path $ins) -or -not (Test-Path $new) -or -not (ReadText $new).Contains("`$AppVersion = '" + $u.version + "'")) { throw (L 'upd_badpkg') }
    if (Test-Path $StateFile) { $st.step = 'cancelled'; throw 'cancelled' }   # a calibration started meanwhile: later
    $st.step = 'install'; WriteUpd $UpdInstFile $st
    $q = New-Object Threading.EventWaitHandle($false, [Threading.EventResetMode]::AutoReset, 'Local\BatteryMonitorQuit'); [void]$q.Set(); $quit = $true
    if ($WaitPid) { try { $p = [Diagnostics.Process]::GetProcessById($WaitPid); if (-not $p.WaitForExit(60000)) { $p.Kill(); [void]$p.WaitForExit(10000) } } catch {} }
    $boot = [Environment]::GetFolderPath('Startup'); $logon = (Test-Path (Join-Path $boot 'Battery monitor.lnk')) -or (Test-Path (Join-Path $boot 'Moniteur de batterie.lnk'))
    $global:LASTEXITCODE = 0; $out = @(& $ins -Quiet -Startup:$logon 2>&1)
    if ($LASTEXITCODE) { throw ([string]::Join(' ', @($out | ForEach-Object { [string]$_ }))) }
    $st.step = 'done'
  } catch { if ($st.step -ne 'cancelled') { $st.step = 'failed'; $st.error = ErrText $_.Exception; LogError ('update: ' + $st.error) } }
  $st.t = (Get-Date).ToString('o'); WriteUpd $UpdInstFile $st
  try { if (Test-Path $work) { Remove-Item $work -Recurse -Force } } catch {}
  if ($quit) { $vbs = Join-Path $InstallDir 'start.vbs'; if (Test-Path $vbs) { Start-Process (Join-Path $env:WINDIR 'System32\wscript.exe') ('"' + $vbs + '"' + $(if ($StartInTray) { ' -Tray' } else { '' })) } }
}

# ---------------------------------------------------------------- command-line modes
if ($Update) { if (-not (Test-Path $UpdDir)) { New-Item -ItemType Directory $UpdDir | Out-Null }; if ($Update -eq 'check') { UpdCheck } else { UpdInstall }; exit }
if ($PowerDump) { $all = PowerReadAll; foreach ($s in $Settings) { '{0,-14} AC {1,6}  DC {2,6}   {3}' -f $s.Set, $all[$s.Set].AC, $all[$s.Set].DC, (L $s.Key) }; exit }
if ($BuildCalibration) {
  $pts = @(Import-Csv $BuildCalibration | Where-Object { $_.voltage_mV -and $_.time_laptop -ne 'unreachable' } | ForEach-Object { (New-Object PSObject -Property @{ T = [datetime]::ParseExact($_.time, 'HH:mm:ss', $null); V = [double]$_.voltage_mV / 1000; Pd = [double]$_.discharge_mW / 1000 }) })
  $cal = BuildCurve $pts; if ($BuildCalibration -match '(\d{4})(\d{2})(\d{2})') { $cal.date = '{0}-{1}-{2}' -f $matches[1], $matches[2], $matches[3] }
  if ($ChargeLog) {
    # The charge right after the cut: full voltage = first reading once the charger stopped; efficiency = energy the
    # discharge gave back over the energy this charge put in.
    $c = @(ChargeCsv $ChargeLog)
    $k = -1; $ein = 0.0; for ($i = 0; $i -lt $c.Count; $i++) { if ($c[$i].Pc -ge 0.3) { $k = $i }; if ($i -gt 0) { $h = ($c[$i].T - $c[$i-1].T).TotalHours; if ($h -gt 0) { $ein += $h * $c[$i-1].Pc } } }
    if ($k -ge 0 -and $k -lt $c.Count - 1) { $cal | Add-Member -MemberType NoteProperty -Name full_V -Value ([math]::Round($c[$k + 1].V, 2)) }
    if ($ein -gt 0) { $cal | Add-Member -MemberType NoteProperty -Name charge_eff -Value ([math]::Round($cal.energy_Wh / $ein, 2)) }
    $prof = ChargeProfile $c; if ($prof) { $cal | Add-Member -MemberType NoteProperty -Name charge_W -Value ([double[]]$prof) }
  }
  $out = Join-Path $Here 'default-calibration.json'; (ToJson $cal) | Set-Content $out -Encoding UTF8
  'written {0}: {1} min, {2} Wh, {3} W, cut-off {4} V, r {5} ohm, full {6} V, charge efficiency {7}, {8} points, battery "{9}"' -f $out, $cal.minutes, $cal.energy_Wh, $cal.mean_W, $cal.cutoff_V, $cal.r_ohm, $cal.full_V, $cal.charge_eff, $cal.curve.Count, $cal.battery; exit
}
if ($ChargeLog -and $RunDate) {
  $bid = BatteryId; $prof = ChargeProfile (ChargeCsv $ChargeLog); if (-not $prof) { 'no charge profile in ' + $ChargeLog; exit 1 }
  $hist = LoadHistory; $r = @($hist | Where-Object { [string]$_.battery -eq $bid -and [string]$_.date -eq $RunDate }) | Select-Object -Last 1
  if (-not $r) { 'no history entry {0} for battery "{1}"' -f $RunDate, $bid; exit 1 }
  $r | Add-Member -MemberType NoteProperty -Name charge_W -Value ([double[]]$prof) -Force; SaveHistory $hist
  $c = CombineRuns @($hist | Where-Object { [string]$_.battery -eq $bid }); (ToJson $c) | Set-Content $CalFile -Encoding UTF8
  'charge profile added to {0}: {1}' -f $RunDate, (($prof | ForEach-Object { Inv '{0:N1}' $_ }) -join ' '); exit
}
if ($Replay) {
  $cal = LoadCalibration; $rows = @(Import-Csv $Replay | Where-Object { $_.voltage_mV -and $_.time_laptop -ne 'unreachable' }); $k = 0
  foreach ($row in $rows) {
    Remember ((New-Object PSObject -Property @{ T = [datetime]::ParseExact($row.time, 'HH:mm:ss', $null); V = [double]$row.voltage_mV / 1000; Pd = [double]$row.discharge_mW / 1000; Pc = 0; Ac = $false; Dis = $true })); $k++
    if ($k % 5 -eq 0 -or $k -eq $rows.Count) { $e = Estimate $cal; '{0}  {1:N2} V ({2:N2})  ~{3,4:N1} Wh {4,3:N0} %  {5,-9}  {6}  {7}' -f $e.Now.ToString('HH:mm'), $e.Vs, $e.Veq, $e.Wh, $e.Pct, (Fmt $e.Min), $e.Cut.ToString('HH:mm'), $e.Advice }
  }
  exit
}
if ($Once) {
  $cal = LoadCalibration; Remember (ReadBattery); Start-Sleep 2; Remember (ReadBattery); $e = Estimate $cal
  $calText = if ($cal) { '{0} ({1}, battery "{2}", {3} discharge(s))' -f $cal.File, $cal.date, $cal.battery, $(if ($cal.runs) { $cal.runs } else { 1 }) } else { 'none: Windows gauge' }
  if ($e.Ac) { '{0}  {1:N2} V  {2}  [calibration: {3}]' -f $e.Now.ToString('HH:mm:ss'), $e.V, $e.Advice, $calText }
  else { '{0}  {1:N2} V ({2:N2})  {3:N1} W  ~{4:N1} Wh  {5:N0} %  {6}  cut-off ~{7}  {8}  [calibration: {9}]' -f $e.Now.ToString('HH:mm:ss'), $e.Vs, $e.Veq, $e.Pd, $e.Wh, $e.Pct, (Fmt $e.Min), $e.Cut.ToString('HH:mm'), $e.Advice, $calText }
  exit
}

# ---------------------------------------------------------------- window
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
# One monitor per session: a second start asks the running one to show its window, then quits.
$showEvt = New-Object Threading.EventWaitHandle($false, [Threading.EventResetMode]::AutoReset, 'Local\BatteryMonitorShow')
# An update being installed asks the window to quit (the child installs, then starts the monitor again).
$quitEvt = New-Object Threading.EventWaitHandle($false, [Threading.EventResetMode]::AutoReset, 'Local\BatteryMonitorQuit')
if (-not $UiTest) { $created = $false; $script:single = New-Object Threading.Mutex($true, 'Local\BatteryMonitor', [ref]$created); if (-not $created) { [void]$showEvt.Set(); exit } }
# Own taskbar identity, set before any window exists: without it the window is grouped under powershell.exe and shows
# its icon. DestroyIcon frees the tray icons drawn at run time.
try { Add-Type -Namespace BatteryMonitor -Name Native -MemberDefinition '[DllImport("shell32.dll", CharSet = CharSet.Unicode)] public static extern int SetCurrentProcessExplicitAppUserModelID(string id); [DllImport("user32.dll")] public static extern bool DestroyIcon(System.IntPtr h);
  [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern System.IntPtr CreateFile(string n, uint a, uint s, System.IntPtr sa, uint c, uint f, System.IntPtr t);
  [DllImport("kernel32.dll", SetLastError = true)] static extern bool DeviceIoControl(System.IntPtr h, uint code, byte[] ib, int isz, byte[] ob, int osz, out int ret, System.IntPtr ov);
  [DllImport("kernel32.dll")] static extern bool CloseHandle(System.IntPtr h);
  public static long Energy(byte cmd) { System.IntPtr h = CreateFile(@"\\.\EnergyDrv", 0xC0000000, 3, System.IntPtr.Zero, 3, 0, System.IntPtr.Zero); if (h == new System.IntPtr(-1)) return -1;
    try { byte[] o = new byte[4]; int r; if (!DeviceIoControl(h, 0x831020F8, new byte[] { cmd }, 1, o, 4, out r, System.IntPtr.Zero)) return -1; return System.BitConverter.ToUInt32(o, 0); } finally { CloseHandle(h); } }'
      [void][BatteryMonitor.Native]::SetCurrentProcessExplicitAppUserModelID('BatteryMonitor') } catch {}
$IconFile = Join-Path $Here 'battery.ico'; $appIcon = $null; if (Test-Path $IconFile) { try { $appIcon = New-Object Drawing.Icon($IconFile) } catch {} }
$colors = @{ green = [Drawing.Color]::FromArgb(220, 245, 225); orange = [Drawing.Color]::FromArgb(255, 230, 190); red = [Drawing.Color]::FromArgb(255, 200, 200); grey = [Drawing.Color]::FromArgb(235, 235, 235); full = [Drawing.Color]::FromArgb(150, 220, 160) }
function NewLabel($parent, $x, $y, $w, $h, $size, $bold) {
  $l = New-Object Windows.Forms.Label; $l.AutoSize = $false; $l.Location = New-Object Drawing.Point($x, $y); $l.Size = New-Object Drawing.Size($w, $h)
  $st = if ($bold) { [Drawing.FontStyle]::Bold } else { [Drawing.FontStyle]::Regular }; $l.Font = New-Object Drawing.Font('Segoe UI', $size, $st); $parent.Controls.Add($l); return $l
}
# Escape closes a dialog like its close box does; an open drop-down list keeps Escape to close itself.
function EscHides($f) { $f.KeyPreview = $true; $f.Add_KeyDown({ param($o, $ev) if ($ev.KeyCode -ne 'Escape') { return }; $a = $o.ActiveControl; if ($a -is [Windows.Forms.ComboBox] -and $a.DroppedDown) { return }; $ev.Handled = $true; $ev.SuppressKeyPress = $true; $o.Close() }) }
function NewButton($parent, $x, $y, $w, $text) { $b = New-Object Windows.Forms.Button; $b.Location = New-Object Drawing.Point($x, $y); $b.Size = New-Object Drawing.Size($w, 26); $b.Text = $text; $parent.Controls.Add($b); return $b }

$form = New-Object Windows.Forms.Form
$form.Text = L 'title'; $form.TopMost = $true; $form.FormBorderStyle = 'FixedSingle'; $form.MaximizeBox = $false; $form.MinimizeBox = $true
if ($appIcon) { $form.Icon = $appIcon }
$form.StartPosition = 'Manual'; $form.Location = New-Object Drawing.Point(([Windows.Forms.Screen]::PrimaryScreen.WorkingArea.Right - 420), 40)
# Always shown, the same on mains and on battery: the symbol (battery at its level, a lightning bolt on mains); voltage,
# current and power; energy left, its share of the usable capacity and time left; time to full or to empty and its
# clock time (or the order to shut down). The rest (calibration step, buttons, settings) folds under "Details".
$pIco = New-Object Windows.Forms.PictureBox; $pIco.Location = New-Object Drawing.Point(10, 6); $pIco.Size = New-Object Drawing.Size(40, 68); $form.Controls.Add($pIco)
$lV = NewLabel $form 58 4 330 36 18 $true; $lW = NewLabel $form 58 40 330 36 18 $true; $lA = NewLabel $form 10 78 380 30 13 $true
$lnk = New-Object Windows.Forms.LinkLabel; $lnk.Location = New-Object Drawing.Point(10, 110); $lnk.Size = New-Object Drawing.Size(280, 18); $lnk.Font = New-Object Drawing.Font('Segoe UI', 9)
$lnk.LinkColor = [Drawing.Color]::Black; $lnk.ActiveLinkColor = [Drawing.Color]::Black; $lnk.VisitedLinkColor = [Drawing.Color]::Black; $lnk.LinkBehavior = 'HoverUnderline'; $form.Controls.Add($lnk)
# The version: date-<commits>-g<commit> of github.com/jolavillette/battery-monitor (set by make-package.sh), whole
# at the bottom of Settings; short, v<commits>, at the bottom right of the main window.
function ShortVersion { $p = $AppVersion.Split('-'); if ($p.Count -ge 3) { 'v' + $p[1] + $(if ($AppVersion.EndsWith('-dirty')) { '+' } else { '' }) } else { $AppVersion } }
$lVer = NewLabel $form 292 112 98 16 8 $false; $lVer.TextAlign = 'MiddleRight'; $lVer.ForeColor = [Drawing.Color]::DimGray; $lVer.Text = ShortVersion
$pDet = New-Object Windows.Forms.Panel; $pDet.Location = New-Object Drawing.Point(0, 132); $pDet.Size = New-Object Drawing.Size(400, 190); $form.Controls.Add($pDet)
# The advice ($lT) and the notes ($lN) are set apart but shown as one paragraph in $lInfo, so the line spacing stays the
# same from the advice to the notes.
$lT = NewLabel $pDet 10 0 380 16 9 $false; $lT.Visible = $false; $lInfo = NewLabel $pDet 10 0 380 48 9 $false
$lN = NewLabel $pDet 10 16 380 32 9 $false; $lN.Visible = $false
$bCal = NewButton $pDet 10 72 120 (L 'calibrate'); $bCur = NewButton $pDet 136 72 120 (L 'btn_curves'); $bSet = NewButton $pDet 262 72 128 (L 'btn_settings')
$script:consOk = $false; $script:consOn = $null; $script:fullOnce = $false; $script:levelPct = $null; $script:consFirst = $true   # first decision after a start or a plug-in: the exact level, no 3-point margin   # set by ConsRead once the functions exist
# Battery saver on: "Charge to 100 % this time" under the buttons (an action; the saver itself is under Settings).
$lnkOnce = New-Object Windows.Forms.LinkLabel; $lnkOnce.Location = New-Object Drawing.Point(12, 0); $lnkOnce.Size = New-Object Drawing.Size(376, 20); $lnkOnce.Font = New-Object Drawing.Font('Segoe UI', 9); $lnkOnce.Text = L 'cons_once'
$lnkOnce.LinkColor = [Drawing.Color]::Black; $lnkOnce.ActiveLinkColor = [Drawing.Color]::Black; $lnkOnce.VisitedLinkColor = [Drawing.Color]::Black; $lnkOnce.LinkBehavior = 'HoverUnderline'; $pDet.Controls.Add($lnkOnce)

# ---- settings window: language, alarm, full charge sound, start at logon, battery saver (Lenovo), power settings,
# updates, version. Each change applies at once; a new language restarts the monitor.
$sform = New-Object Windows.Forms.Form
$sform.Text = L 'set_title'; $sform.TopMost = $true; $sform.FormBorderStyle = 'FixedDialog'; $sform.MaximizeBox = $false; $sform.MinimizeBox = $false; $sform.StartPosition = 'CenterScreen'; $sform.ClientSize = New-Object Drawing.Size(420, 400)
if ($appIcon) { $sform.Icon = $appIcon }
$sform.Add_FormClosing({ param($s, $ev) if ($ev.CloseReason -eq 'UserClosing') { $ev.Cancel = $true; $sform.Hide() } }); EscHides $sform
$lLang = New-Object Windows.Forms.Label; $lLang.AutoSize = $true; $lLang.Location = New-Object Drawing.Point(12, 0); $lLang.Text = L 'set_lang'; $sform.Controls.Add($lLang)
$cmLang = New-Object Windows.Forms.ComboBox; $cmLang.DropDownStyle = 'DropDownList'; $cmLang.Size = New-Object Drawing.Size(220, 24); [void]$cmLang.Items.AddRange(@((L 'lang_auto'), 'English', 'Français'))
$cmLang.SelectedIndex = [math]::Max(0, [array]::IndexOf(@('', 'en', 'fr'), [string]$App.lang)); $sform.Controls.Add($cmLang)
# One alarm row: [x] Alarm [10] min before the estimated cut. The box turns the whole alarm (window and sound) on or
# off; the minutes also set when the advice turns to shutting down now, alarm or not.
$cbAlarm = New-Object Windows.Forms.CheckBox; $cbAlarm.Location = New-Object Drawing.Point(10, 0); $cbAlarm.AutoSize = $true; $cbAlarm.Text = L 'set_alarm'; $cbAlarm.Checked = $App.alarm; $sform.Controls.Add($cbAlarm)
$nMargin = New-Object Windows.Forms.NumericUpDown; $nMargin.Size = New-Object Drawing.Size(46, 24); $nMargin.Minimum = 1; $nMargin.Maximum = 60; $nMargin.Value = $App.margin; $sform.Controls.Add($nMargin)
$lMargin = New-Object Windows.Forms.Label; $lMargin.AutoSize = $true; $lMargin.Font = $cbAlarm.Font; $lMargin.Text = L 'set_margin'; $sform.Controls.Add($lMargin)
$cbFull = New-Object Windows.Forms.CheckBox; $cbFull.Location = New-Object Drawing.Point(10, 0); $cbFull.Size = New-Object Drawing.Size(396, 24); $cbFull.Text = L 'set_full_sound'; $cbFull.Checked = $App.fullSound; $sform.Controls.Add($cbFull)
$cbLogon = New-Object Windows.Forms.CheckBox; $cbLogon.Location = New-Object Drawing.Point(10, 0); $cbLogon.Size = New-Object Drawing.Size(396, 24); $cbLogon.Text = L 'set_logon'; $sform.Controls.Add($cbLogon)
$cbCons = New-Object Windows.Forms.CheckBox; $cbCons.Location = New-Object Drawing.Point(10, 0); $cbCons.AutoSize = $true; $cbCons.Text = L 'cons_set'; $cbCons.Checked = $App.conserve; $sform.Controls.Add($cbCons)
$cmLevel = New-Object Windows.Forms.ComboBox; $cmLevel.DropDownStyle = 'DropDownList'; $cmLevel.Size = New-Object Drawing.Size(64, 24); [void]$cmLevel.Items.AddRange(@('60 %', '70 %', '80 %')); $cmLevel.SelectedIndex = ($App.consLevel - 60) / 10; $sform.Controls.Add($cmLevel)
$bPow = NewButton $sform 10 0 200 (L 'btn_power')
# Updates (see "updates"): [x] check every day; [x] install automatically; [Check now] [Install vN] (when a newer
# version is out); the state.
$cbUpd = New-Object Windows.Forms.CheckBox; $cbUpd.Location = New-Object Drawing.Point(10, 0); $cbUpd.AutoSize = $true; $cbUpd.Text = L 'upd_check'; $cbUpd.Checked = $App.updCheck; $sform.Controls.Add($cbUpd)
$cbUpdAuto = New-Object Windows.Forms.CheckBox; $cbUpdAuto.Location = New-Object Drawing.Point(28, 0); $cbUpdAuto.AutoSize = $true; $cbUpdAuto.Text = L 'upd_auto'; $cbUpdAuto.Checked = $App.updInstall; $sform.Controls.Add($cbUpdAuto)
$bUpdChk = NewButton $sform 10 0 120 (L 'upd_now'); $bUpdInst = NewButton $sform 136 0 120 ''; $bUpdInst.Visible = $false
$lUpd = NewLabel $sform 12 0 396 34 9 $false; $lUpd.AutoEllipsis = $true
$lVerFull = NewLabel $sform 12 0 396 18 8 $false; $lVerFull.ForeColor = [Drawing.Color]::DimGray; $lVerFull.Text = L 'ver_full' $AppVersion
function SetLayout {
  $y = 14; $lLang.Top = $y + 4; $cmLang.Left = $lLang.Right + 8; $cmLang.Top = $y; $y += 38
  $cbAlarm.Top = $y + 2; $nMargin.Left = $cbAlarm.Right; $nMargin.Top = $y; $lMargin.Left = $nMargin.Right + 2; $lMargin.Top = $y + 4; $y += 30
  $cbFull.Top = $y; $y += 26; $cbLogon.Top = $y; $y += 26
  $cbCons.Visible = $script:consOk; $cmLevel.Visible = $script:consOk
  if ($script:consOk) { $cbCons.Top = $y; $cmLevel.Left = $cbCons.Right + 2; $cmLevel.Top = $y - 1; $y += 28 }
  $bPow.Top = $y + 4; $y += 44
  $cbUpd.Top = $y; $y += 24; $cbUpdAuto.Top = $y; $y += 26; $bUpdChk.Top = $y; $bUpdInst.Top = $y; $y += 32; $lUpd.Top = $y; $y += 38
  $lVerFull.Top = $y; $y += 26
  if ($sform.ClientSize.Height -ne $y) { $sform.ClientSize = New-Object Drawing.Size(420, $y) }
}
# Start at logon: the shortcut in the Startup folder, as the installer makes it (window hidden in the notification area).
function LogonLinks { $b = [Environment]::GetFolderPath('Startup'); return @((Join-Path $b 'Battery monitor.lnk'), (Join-Path $b 'Moniteur de batterie.lnk')) }
function LogonOn { foreach ($l in LogonLinks) { if (Test-Path $l) { return $true } }; return $false }
function SetLogon([bool]$on) {
  foreach ($l in LogonLinks) { if (Test-Path $l) { Remove-Item $l -Force } }
  if (-not $on) { return }
  $sh = New-Object -ComObject WScript.Shell; $l = $sh.CreateShortcut((Join-Path ([Environment]::GetFolderPath('Startup')) ((L 'title') + '.lnk')))
  $l.TargetPath = Join-Path $env:WINDIR 'System32\wscript.exe'; $l.Arguments = '"' + (Join-Path $Here 'start.vbs') + '" -Tray'; $l.WorkingDirectory = $Here
  $l.IconLocation = (Join-Path $Here 'battery.ico') + ',0'; $l.Description = L 'title'; $l.Save()
}
$cbLogon.Checked = LogonOn
# A new language: a hidden PowerShell waits for this monitor to end, then starts it again through start.vbs.
function RestartMonitor {
  $w = (Join-Path $env:WINDIR 'System32\wscript.exe').Replace("'", "''"); $v = (Join-Path $Here 'start.vbs').Replace("'", "''")
  $c = "try { [void][Diagnostics.Process]::GetProcessById($PID).WaitForExit(30000) } catch {}; Start-Process '$w' '`"$v`"'"
  $psi = New-Object Diagnostics.ProcessStartInfo((Join-Path $PSHOME 'powershell.exe'), ('-NoProfile -WindowStyle Hidden -EncodedCommand ' + [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($c))))
  $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; [void][Diagnostics.Process]::Start($psi); $form.Close()
}
$script:updChild = $null; $script:updMode = ''; $script:upd = $null; $script:updT = [datetime]::MinValue; $script:updInst = $null; $script:updInstT = [datetime]::MinValue; $script:updTried = ''
# A check made before this monitor started whose newest release is below the running version: the monitor was installed
# since (by hand, or by an installer), so that result says nothing about this version. Checked again at once when the
# daily check is on (once: the request time, updLast, is then newer than the start), otherwise shown as not checked.
$script:updStart = Get-Date
function UpdStale {
  $n = VersionCount $AppVersion; $u = $script:upd
  if (-not $u -or $u.error -or $n -le 0 -or [int]$u.num -ge $n) { return $false }
  $c = [datetime]::MinValue; try { $c = [datetime]$u.checked } catch {}; return [bool]($c -lt $script:updStart)
}
function UpdBusy { return [bool]($script:updChild -and -not $script:updChild.HasExited) }
function UpdNewer { $n = VersionCount $AppVersion; return [bool]($script:upd -and -not $script:upd.error -and $n -gt 0 -and [int]$script:upd.num -gt $n) }
function UpdStart([string]$mode) {
  if (UpdBusy) { return }; if (-not (Test-Path $UpdDir)) { New-Item -ItemType Directory $UpdDir | Out-Null }
  $f = $Self; if ($mode -eq 'install') { $f = Join-Path $UpdDir 'updater.ps1'; Copy-Item $Self $f -Force }
  $a = '-Sta -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $f + '" -Update ' + $mode + ' -Lang ' + $Lang
  if ($mode -eq 'install') { $a += ' -WaitPid ' + $PID; if (-not $form.Visible) { $a += ' -Tray' } }
  $psi = New-Object Diagnostics.ProcessStartInfo((Join-Path $PSHOME 'powershell.exe'), $a); $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
  $script:updChild = [Diagnostics.Process]::Start($psi); $script:updMode = $mode
}
# At each sample: the children's results, the daily check, the automatic install (one try per version and run, none
# after a failed install of that version, again after a calibration that cancelled it), then the state shown.
function UpdTick {
  if (Test-Path $UpdFile) { $t = (Get-Item $UpdFile).LastWriteTimeUtc; if ($t -ne $script:updT) { try { $script:upd = FromJson (ReadText $UpdFile); $script:updT = $t } catch {} } }
  if (Test-Path $UpdInstFile) { $t = (Get-Item $UpdInstFile).LastWriteTimeUtc; if ($t -ne $script:updInstT) { try { $script:updInst = FromJson (ReadText $UpdInstFile); $script:updInstT = $t } catch {} } }
  $busy = UpdBusy; $cal = [bool](GetState); $u = $script:upd; $i = $script:updInst
  if (-not $busy -and $i -and $i.step -eq 'cancelled') { $script:updTried = '' }   # tried again after the calibration
  if ($App.updCheck -and -not $busy -and -not $UiTest) {
    $last = [datetime]::MinValue; if ($App.updLast) { try { $last = [datetime]$App.updLast } catch {} }
    if ((Get-Date) -lt $last -or ((Get-Date) - $last).TotalHours -ge 24 -or ((UpdStale) -and $last -lt $script:updStart)) { $App.updLast = (Get-Date).ToString('o'); SaveApp; UpdStart 'check'; $busy = $true }
  }
  $new = UpdNewer; $failed = [bool]($new -and $i -and $i.step -eq 'failed' -and [string]$i.version -eq [string]$u.version)
  if ($App.updCheck -and $App.updInstall -and $new -and -not $busy -and -not $cal -and -not $failed -and -not $UiTest -and $script:updTried -ne [string]$u.version) { $script:updTried = [string]$u.version; UpdStart 'install'; $busy = $true }
  $mine = VersionCount $AppVersion
  $lUpd.Text = if ($busy -and $script:updMode -eq 'install') { L 'upd_dl' $u.num } elseif ($busy) { L 'upd_checking' } elseif ($failed) { L 'upd_fail' $i.error }
    elseif ($i -and $i.step -eq 'done' -and $mine -gt 0 -and (VersionCount ([string]$i.version)) -eq $mine -and (-not $u -or [datetime]$i.t -gt [datetime]$u.checked)) { L 'upd_done' $mine }
    elseif (-not $u -or (UpdStale)) { L 'upd_never' } elseif ($u.error) { L 'upd_err' $u.error } elseif ($mine -eq 0) { L 'upd_dev' $u.num }
    elseif ($new -and $cal) { L 'upd_cal' $u.num } elseif ($new) { L 'upd_avail' $u.num } else { L 'upd_latest' ([math]::Max([int]$u.num, $mine)) ([datetime]$u.checked).ToString('g') }
  $bUpdInst.Visible = $new; $bUpdInst.Enabled = -not $busy -and -not $cal; if ($new) { $bUpdInst.Text = L 'upd_install' $u.num }
  $bUpdChk.Enabled = -not $busy; $cbUpdAuto.Enabled = $App.updCheck
}
# The rows under the paragraph follow its height (the advice and the notes wrap, 2 to 5 lines): the window grows or
# shrinks with them.
function DetLayout {
  $w = New-Object Drawing.Size(380, 0)
  $t = @($lT.Text, $lN.Text | Where-Object { $_ }) -join "`n`n"; if ($lInfo.Text -ne $t) { $lInfo.Text = $t }; $lInfo.Height = if ($t) { $lInfo.GetPreferredSize($w).Height } else { 0 }
  $y = $lInfo.Bottom + 6; foreach ($b in $bCal, $bCur, $bSet) { $b.Top = $y }; $y += 34
  $once = $script:consOk -and $App.conserve; if ($lnkOnce.Visible -ne $once) { $lnkOnce.Visible = $once }; if ($once) { $lnkOnce.Top = $y - 2; $y += 22 }
  if ($pDet.Height -ne $y) { $pDet.Height = $y }
  $h = if ($App.details) { 132 + $y } else { 132 }; if ($form.ClientSize.Height -ne $h) { $form.ClientSize = New-Object Drawing.Size(400, $h) }
}
function ShowDetails { $pDet.Visible = $App.details; $lnk.Text = if ($App.details) { L 'details_hide' } else { L 'details_show' }; DetLayout; SetLayout }
$lnk.Add_LinkClicked({ $App.details = -not $App.details; SaveApp; ShowDetails })
ShowDetails
$cbAlarm.Add_CheckedChanged({ $App.alarm = $cbAlarm.Checked; SaveApp; Tick })
$cbFull.Add_CheckedChanged({ $App.fullSound = $cbFull.Checked; SaveApp })
# Unticking gives normal charging back at once; ticking turns the conservation on (unless a full charge is needed now).
$cbCons.Add_CheckedChanged({ $App.conserve = $cbCons.Checked; if (-not $App.conserve) { $App.consRestore = $false; $script:fullOnce = $false; if ($script:consOn) { ConsSet $false } }; SaveApp; ApplyCons; Tick })
$lnkOnce.Add_LinkClicked({ $script:fullOnce = $true; ApplyCons; Tick })
$cmLevel.Add_SelectedIndexChanged({ $App.consLevel = 60 + 10 * $cmLevel.SelectedIndex; SaveApp; ApplyCons; Tick })
$nMargin.Add_ValueChanged({ $App.margin = [int]$nMargin.Value; $script:MarginMin = $App.margin; SaveApp; Tick })
$cbUpd.Add_CheckedChanged({ $App.updCheck = $cbUpd.Checked; SaveApp; UpdTick })
$cbUpdAuto.Add_CheckedChanged({ $App.updInstall = $cbUpdAuto.Checked; SaveApp; UpdTick })
$bUpdChk.Add_Click({ $App.updLast = (Get-Date).ToString('o'); SaveApp; UpdStart 'check'; UpdTick })
$bUpdInst.Add_Click({ if (-not (GetState) -and (UpdNewer)) { UpdStart 'install'; UpdTick } })
$cbLogon.Add_CheckedChanged({ try { SetLogon $cbLogon.Checked } catch { LogError ('logon shortcut: ' + $_.Exception.Message) }; $cbLogon.Checked = LogonOn })
$cmLang.Add_SelectedIndexChanged({ $v = @('', 'en', 'fr')[$cmLang.SelectedIndex]; if ($v -ne $App.lang) { $App.lang = $v; SaveApp; RestartMonitor } })
$bSet.Add_Click({ SetLayout; $cbLogon.Checked = LogonOn; $sform.Show(); $sform.Activate() })

$cform = New-Object Windows.Forms.Form
$cform.Text = L 'cal_title'; if ($appIcon) { $cform.Icon = $appIcon }; $cform.TopMost = $false; $cform.MaximizeBox = $false; $cform.MinimizeBox = $true; $cform.FormBorderStyle = 'FixedDialog'; $cform.ClientSize = New-Object Drawing.Size(560, 342); $cform.StartPosition = 'CenterScreen'
# PowerShell names are case-blind and a function sees its caller's locals: a local $ct or $ch in Tick (or anything it
# calls) would hide these labels from CalStep. Locals there must not reuse $cH, $cT, $cL.
$cH = NewLabel $cform 12 10 536 28 13 $true; $cT = NewLabel $cform 12 42 536 176 10 $false; $cL = NewLabel $cform 12 222 536 78 10 $false
$cApply = NewButton $cform 12 306 170 (L 'btn_apply'); $cSkip = NewButton $cform 190 306 160 (L 'btn_skip'); $cCancel = NewButton $cform 358 306 190 (L 'btn_cancel'); $cStart = NewButton $cform 12 306 240 (L 'btn_start')
$cNow = NewButton $cform 12 306 240 (L 'btn_now'); $cNow.Visible = $false
# Closing the calibration window, however it is closed (close box, Escape, Cancel, Windows shutting down), cancels the calibration.
$cform.Add_FormClosing({ param($s, $ev)
  $st = GetState; $running = [bool]$st; if ($running) { ClearState; LearnCancelled $st }; $script:resultText = $null
  if ($ev.CloseReason -eq 'UserClosing') { $ev.Cancel = $true; $cform.Hide(); if ($running) { [Windows.Forms.MessageBox]::Show((L 'cancelled'), (L 'cal_title')) | Out-Null } }
}); EscHides $cform
$script:designWh = DesignWh; $script:cycles = BatteryCycles; $script:cal = LoadCalibration; $script:batId = BatteryId; $script:acWh = $null; $script:countWh = $null; $script:unplugT = $null; $script:lastChargeT = $null; $script:settleMin = 8; $script:fullLearned = $false; $script:prevT = $null; $script:learn = $null; $script:lastRun = $null; $script:lastBeep = [datetime]::MinValue; $script:acIdle = 0; $script:charged = $false; $script:lastPc = 0.0; $script:maxPc = 0.0; $script:fullDone = $false; $script:acState = ''; $script:skipPower = $false; $script:resultText = $null

# ---- power settings window
$pform = New-Object Windows.Forms.Form
$pform.Text = L 'pw_title'; $pform.TopMost = $true; $pform.FormBorderStyle = 'FixedDialog'; $pform.ClientSize = New-Object Drawing.Size(620, 430); $pform.StartPosition = 'CenterScreen'
$pform.Add_FormClosing({ param($s, $ev) if ($ev.CloseReason -eq 'UserClosing') { $ev.Cancel = $true; $pform.Hide() } }); EscHides $pform
$h1 = NewLabel $pform 12 10 300 20 9 $true; $h1.Text = L 'pw_col_set'; $h2 = NewLabel $pform 330 10 130 20 9 $true; $h2.Text = L 'pw_col_ac'; $h3 = NewLabel $pform 470 10 130 20 9 $true; $h3.Text = L 'pw_col_dc'
$script:pctl = @{}; $y = 36
foreach ($s in $Settings) {
  $lab = NewLabel $pform 12 ($y + 3) 312 22 9 $false; $lab.Text = L $s.Key
  $pair = @()
  foreach ($x in 330, 470) {
    if ($s.Kind -eq 'act') { $c = New-Object Windows.Forms.ComboBox; $c.DropDownStyle = 'DropDownList'; [void]$c.Items.AddRange(@((L 'act0'), (L 'act1'), (L 'act2'), (L 'act3'))) }
    else { $c = New-Object Windows.Forms.NumericUpDown; $c.Minimum = 0; $c.Maximum = $(if ($s.Kind -eq 'pct') { 100 } else { 1440 }) }
    $c.Location = New-Object Drawing.Point($x, $y); $c.Size = New-Object Drawing.Size(130, 22); $pform.Controls.Add($c); $pair += $c
  }
  $script:pctl[$s.Set] = $pair; $y += 30
}
$pNote = NewLabel $pform 12 ($y + 4) 596 34 8 $false; $pNote.Text = L 'pw_off_note'
$pMsg = NewLabel $pform 12 ($y + 40) 596 20 9 $true
$pApply = NewButton $pform 12 ($y + 66) 110 (L 'pw_apply'); $pReload = NewButton $pform 128 ($y + 66) 90 (L 'pw_reload')
$pOff = NewButton $pform 224 ($y + 66) 230 (L 'pw_off'); $pOff.Size = New-Object Drawing.Size(384, 26); $pOff.Location = New-Object Drawing.Point(224, ($y + 66))
$pRestore = NewButton $pform 224 ($y + 96) 384 (L 'pw_restore'); $pRestore.Size = New-Object Drawing.Size(384, 26)
function PowerToForm {
  $all = PowerReadAll
  foreach ($s in $Settings) {
    $v = $all[$s.Set]; $c = $script:pctl[$s.Set]
    for ($i = 0; $i -lt 2; $i++) {
      $val = if ($i -eq 0) { $v.AC } else { $v.DC }; if ($null -eq $val) { $c[$i].Enabled = $false; continue }
      if ($s.Kind -eq 'act') { $c[$i].SelectedIndex = [math]::Min(3, [int]$val) }
      elseif ($s.Kind -eq 'min') { $c[$i].Value = [math]::Min(1440, [math]::Round($val / 60)) }
      else { $c[$i].Value = [math]::Min(100, [int]$val) }
    }
  }
}
function FormToPower {
  foreach ($s in $Settings) {
    $c = $script:pctl[$s.Set]; $vals = @()
    for ($i = 0; $i -lt 2; $i++) {
      if (-not $c[$i].Enabled) { $vals += $null; continue }
      if ($s.Kind -eq 'act') { $vals += [int]$c[$i].SelectedIndex } elseif ($s.Kind -eq 'min') { $vals += [int]$c[$i].Value * 60 } else { $vals += [int]$c[$i].Value }
    }
    PowerWrite $s.Sub $s.Set $vals[0] $vals[1]
  }
  PowerActivate
}
function EnsureBackup { if (-not (Test-Path $PowerFile)) { return (L 'pw_saved' (PowerBackup)) }; return '' }
$bPow.Add_Click({ try { PowerToForm; $pMsg.Text = '' } catch { $pMsg.Text = $_.Exception.Message }; $pform.Show(); $pform.Activate() })
# ---- curves window: one day of the app's log (voltage, discharge and charge power), and the battery by energy stored
# (the discharge voltage of each calibration and the combined one; the charge power learned, each and combined), with a
# few lines under the chart that say how to read it. A series without a name has no legend entry.
# The curves window is built the first time it opens: its chart class compiles then, not at every start. The chart is
# drawn here with GDI+ rather than with the Chart control, which .NET 3.5 (Windows 7, PowerShell 2.0) does not have.
$gform = $null
function CurvesForm {
  if ($script:gform) { return }
  Add-Type -ReferencedAssemblies System.Windows.Forms, System.Drawing -TypeDefinition @'
using System; using System.Collections.Generic; using System.Drawing; using System.Drawing.Drawing2D; using System.Windows.Forms;
namespace BatteryMonitor {
  // Dash: the line's dash pattern in pen widths (null: solid). Third: on a third value axis, right of the second.
  public class MiniSeries { public string Name; public double[] X; public double[] Y; public Color Color; public int Width; public bool Right, Third; public float[] Dash; }
  // Line chart: legend on top, grid, round axis steps, a second value axis on the right, time axis in HH:mm (X as OADate).
  public class MiniChart : Control {
    public List<MiniSeries> Series = new List<MiniSeries>();
    public bool XIsTime, YFromZero, Y2FromZero, Y3FromZero; public double XMin = double.NaN, XMax = double.NaN, YMinSpan;   // YMinSpan: least span of the left axis
    public string XTitle = "", YTitle = "", Y2Title = "", Y3Title = "", Message = "";
    // The present state: a vertical line at NowX with its label, and a dot per value (axis 0 left, 1 right, 2 third).
    public double NowX = double.NaN; public string NowText = ""; List<double> dotY = new List<double>(); List<int> dotAxis = new List<int>(); List<Color> dotColor = new List<Color>();
    public void SetNow(double x, string text) { NowX = x; NowText = text; dotY.Clear(); dotAxis.Clear(); dotColor.Clear(); Invalidate(); }
    public void AddDot(int axis, double y, Color c) { dotAxis.Add(axis); dotY.Add(y); dotColor.Add(c); Invalidate(); }
    public MiniChart() { SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true); BackColor = Color.White; }
    public void Clear() { Series.Clear(); SetNow(double.NaN, ""); XIsTime = false; YFromZero = false; Y2FromZero = false; Y3FromZero = false; XMin = double.NaN; XMax = double.NaN; YMinSpan = 0; XTitle = ""; YTitle = ""; Y2Title = ""; Y3Title = ""; Message = ""; Invalidate(); }
    public void Add(string name, double[] x, double[] y, Color c, int w, bool right, float[] dash, bool third) { MiniSeries s = new MiniSeries(); s.Name = name; s.X = x; s.Y = y; s.Color = c; s.Width = w; s.Right = right && !third; s.Third = third; s.Dash = dash; Series.Add(s); Invalidate(); }
    static double Step(double span, int n) { if (span <= 0) return 1; double raw = span / n, mag = Math.Pow(10, Math.Floor(Math.Log10(raw))), f = raw / mag; return (f < 1.5 ? 1 : f < 3 ? 2 : f < 7 ? 5 : 10) * mag; }
    static double TimeStep(double days, int n) { double[] m = { 5, 10, 15, 30, 60, 120, 180, 360, 720 }; double raw = days * 1440 / n; foreach (double x in m) if (x >= raw) return x / 1440; return 1; }
    static string Fmt(double step) { if (step >= 1) return "0"; int d = (int)Math.Ceiling(-Math.Log10(step) - 1e-9); return "0." + new string('0', Math.Min(6, Math.Max(1, d))); }
    // Value range of an axis: 0 left, 1 right, 2 third.
    void Range(int axis, out double lo, out double hi) {
      lo = double.MaxValue; hi = double.MinValue;
      foreach (MiniSeries s in Series) if ((s.Third ? 2 : s.Right ? 1 : 0) == axis) foreach (double v in s.Y) if (!double.IsNaN(v)) { if (v < lo) lo = v; if (v > hi) hi = v; }
      if (lo <= hi) for (int i = 0; i < dotY.Count; i++) if (dotAxis[i] == axis) { if (dotY[i] < lo) lo = dotY[i]; if (dotY[i] > hi) hi = dotY[i]; }
      bool z = axis == 0 ? YFromZero : axis == 1 ? Y2FromZero : Y3FromZero;
      if (lo > hi) { lo = 0; hi = 1; } if (z && lo > 0) lo = 0;
      if (axis == 0 && hi - lo < YMinSpan) { double m = (lo + hi) / 2; lo = m - YMinSpan / 2; hi = m + YMinSpan / 2; }
      if (hi - lo < 1e-9) hi = lo + 1;
    }
    static void Snap(ref double lo, ref double hi, double st) { lo = Math.Floor(lo / st + 1e-9) * st; hi = Math.Ceiling(hi / st - 1e-9) * st; if (hi <= lo) hi = lo + st; }
    protected override void OnPaint(PaintEventArgs e) {
      Graphics g = e.Graphics; g.Clear(BackColor); Font f = Font; float lh = f.Height; Brush ink = Brushes.Black;
      if (Series.Count == 0) { if (Message.Length > 0) { SizeF m = g.MeasureString(Message, f); g.DrawString(Message, f, ink, (Width - m.Width) / 2, 12); } return; }
      g.SmoothingMode = SmoothingMode.AntiAlias;
      float lx = 10, ly = 6; bool hasRight = false, hasThird = false;
      foreach (MiniSeries s in Series) {
        if (s.Right) hasRight = true; if (s.Third) hasThird = true; if (s.Name.Length == 0) continue;
        float tw = g.MeasureString(s.Name, f).Width; if (lx > 10 && lx + 24 + tw > Width - 10) { lx = 10; ly += lh + 2; }
        using (Pen p = new Pen(s.Color, Math.Max(2, s.Width))) { if (s.Dash != null) p.DashPattern = s.Dash; g.DrawLine(p, lx, ly + lh / 2, lx + 18, ly + lh / 2); }
        g.DrawString(s.Name, f, ink, lx + 22, ly); lx += 22 + tw + 14;
      }
      double x0 = double.MaxValue, x1 = double.MinValue;
      foreach (MiniSeries s in Series) foreach (double v in s.X) { if (v < x0) x0 = v; if (v > x1) x1 = v; }
      if (!double.IsNaN(XMin)) x0 = XMin; if (!double.IsNaN(XMax)) x1 = XMax; if (x1 - x0 < 1e-9) x1 = x0 + 1;
      double xs = XIsTime ? TimeStep(x1 - x0, 8) : Step(x1 - x0, 8);
      if (!XIsTime) { double a = x0, b = x1; Snap(ref a, ref b, xs); if (double.IsNaN(XMin)) x0 = a; if (double.IsNaN(XMax)) x1 = b; }
      double y0, y1, r0 = 0, r1 = 1, t0 = 0, t1 = 1; Range(0, out y0, out y1); double ys = Step(y1 - y0, 6); Snap(ref y0, ref y1, ys);
      double rs = 1; if (hasRight) { Range(1, out r0, out r1); rs = Step(r1 - r0, 6); Snap(ref r0, ref r1, rs); }
      double ts = 1; if (hasThird) { Range(2, out t0, out t1); ts = Step(t1 - t0, 6); Snap(ref t0, ref t1, ts); }
      string fy = Fmt(ys), fr = Fmt(rs), ft = Fmt(ts), fx = Fmt(xs);
      float yl = Math.Max(g.MeasureString(y0.ToString(fy), f).Width, g.MeasureString(y1.ToString(fy), f).Width);
      float rl = hasRight ? Math.Max(g.MeasureString(r0.ToString(fr), f).Width, g.MeasureString(r1.ToString(fr), f).Width) : 0;
      float tl = hasThird ? Math.Max(g.MeasureString(t0.ToString(ft), f).Width, g.MeasureString(t1.ToString(ft), f).Width) : 0;
      // Right of the plot: the second axis (labels, then its title), then the third.
      float r1w = hasRight ? 6 + rl + (Y2Title.Length > 0 ? lh + 4 : 0) : 0, r3w = hasThird ? 6 + tl + (Y3Title.Length > 0 ? lh + 4 : 0) : 0;
      float left = 8 + (YTitle.Length > 0 ? lh + 4 : 0) + yl + 6, right = Width - 10 - (hasRight || hasThird ? r1w + r3w : 6);
      float top = ly + lh + 12, bottom = Height - 8 - lh - 4 - (XTitle.Length > 0 ? lh + 4 : 0);
      if (right - left < 40 || bottom - top < 40) return;
      float W = right - left, H = bottom - top;
      using (Pen grid = new Pen(Color.Gainsboro)) {
        for (int k = 0; y0 + k * ys <= y1 + ys / 2; k++) { double v = y0 + k * ys; float y = bottom - (float)((v - y0) / (y1 - y0) * H); g.DrawLine(grid, left, y, right, y); string s = v.ToString(fy); SizeF m = g.MeasureString(s, f); g.DrawString(s, f, ink, left - 4 - m.Width, y - m.Height / 2); }
        if (hasRight) for (int k = 0; r0 + k * rs <= r1 + rs / 2; k++) { double v = r0 + k * rs; float y = bottom - (float)((v - r0) / (r1 - r0) * H); string s = v.ToString(fr); SizeF m = g.MeasureString(s, f); g.DrawString(s, f, ink, right + 4, y - m.Height / 2); }
        if (hasThird) for (int k = 0; t0 + k * ts <= t1 + ts / 2; k++) { double v = t0 + k * ts; float y = bottom - (float)((v - t0) / (t1 - t0) * H); string s = v.ToString(ft); SizeF m = g.MeasureString(s, f); g.DrawString(s, f, ink, right + r1w + 4, y - m.Height / 2); }
        double xa = Math.Ceiling(x0 / xs - 1e-9) * xs;
        for (int k = 0; xa + k * xs <= x1 + xs * 1e-6; k++) { double v = xa + k * xs; float x = left + (float)((v - x0) / (x1 - x0) * W); g.DrawLine(grid, x, top, x, bottom); string s = XIsTime ? DateTime.FromOADate(v).ToString("HH:mm") : v.ToString(fx); SizeF m = g.MeasureString(s, f); g.DrawString(s, f, ink, x - m.Width / 2, bottom + 3); }
      }
      g.DrawRectangle(Pens.Gray, left, top, W, H);
      if (XTitle.Length > 0) { SizeF m = g.MeasureString(XTitle, f); g.DrawString(XTitle, f, ink, left + (W - m.Width) / 2, bottom + 4 + lh + 2); }
      if (YTitle.Length > 0) { SizeF m = g.MeasureString(YTitle, f); g.TranslateTransform(8, top + (H + m.Width) / 2); g.RotateTransform(-90); g.DrawString(YTitle, f, ink, 0, 0); g.ResetTransform(); }
      if (hasRight && Y2Title.Length > 0) { SizeF m = g.MeasureString(Y2Title, f); g.TranslateTransform(right + r1w + 2, top + (H - m.Width) / 2); g.RotateTransform(90); g.DrawString(Y2Title, f, ink, 0, 0); g.ResetTransform(); }
      if (hasThird && Y3Title.Length > 0) { SizeF m = g.MeasureString(Y3Title, f); g.TranslateTransform(right + r1w + r3w + 2, top + (H - m.Width) / 2); g.RotateTransform(90); g.DrawString(Y3Title, f, ink, 0, 0); g.ResetTransform(); }
      g.SetClip(new RectangleF(left, top, W + 1, H + 1));
      foreach (MiniSeries s in Series) {
        double lo = s.Third ? t0 : s.Right ? r0 : y0, hi = s.Third ? t1 : s.Right ? r1 : y1; List<PointF> pts = new List<PointF>();
        using (Pen p = new Pen(s.Color, s.Width)) {
          p.LineJoin = LineJoin.Round; if (s.Dash != null) p.DashPattern = s.Dash;
          for (int i = 0; i <= s.X.Length; i++) {
            if (i == s.X.Length || double.IsNaN(s.Y[i])) { if (pts.Count > 1) g.DrawLines(p, pts.ToArray()); pts.Clear(); continue; }
            pts.Add(new PointF(left + (float)((s.X[i] - x0) / (x1 - x0) * W), bottom - (float)((s.Y[i] - lo) / (hi - lo) * H)));
          }
        }
      }
      g.ResetClip();
      if (!double.IsNaN(NowX) && NowX >= x0 && NowX <= x1) {
        float nx = left + (float)((NowX - x0) / (x1 - x0) * W); using (Pen p = new Pen(Color.FromArgb(110, 110, 110), 1)) g.DrawLine(p, nx, top, nx, bottom);
        SizeF m = g.MeasureString(NowText, f); float tx = nx + 6 + m.Width > right ? nx - 6 - m.Width : nx + 6, ty = bottom - m.Height - 6;
        using (Brush b = new SolidBrush(Color.FromArgb(225, 255, 255, 255))) g.FillRectangle(b, tx, ty, m.Width, m.Height); g.DrawString(NowText, f, ink, tx, ty);
        for (int i = 0; i < dotY.Count; i++) {
          if (dotAxis[i] == 1 && !hasRight || dotAxis[i] == 2 && !hasThird) continue;
          double lo = dotAxis[i] == 2 ? t0 : dotAxis[i] == 1 ? r0 : y0, hi = dotAxis[i] == 2 ? t1 : dotAxis[i] == 1 ? r1 : y1; float dy = bottom - (float)((dotY[i] - lo) / (hi - lo) * H);
          g.FillEllipse(Brushes.White, nx - 7, dy - 7, 14, 14); using (Brush b = new SolidBrush(dotColor[i])) g.FillEllipse(b, nx - 5, dy - 5, 10, 10);
        }
      }
    }
  }
}
'@
  $script:gform = New-Object Windows.Forms.Form; $gform.Text = L 'cur_title'; if ($appIcon) { $gform.Icon = $appIcon }; $gform.ClientSize = New-Object Drawing.Size(900, 560); $gform.MinimumSize = New-Object Drawing.Size(520, 320); $gform.StartPosition = 'CenterScreen'
  $script:gSel = New-Object Windows.Forms.ComboBox; $gSel.DropDownStyle = 'DropDownList'; $gSel.Location = New-Object Drawing.Point(10, 10); $gSel.Size = New-Object Drawing.Size(440, 24); $gform.Controls.Add($gSel)
  $script:chart = New-Object BatteryMonitor.MiniChart; $chart.Location = New-Object Drawing.Point(10, 42); $chart.Size = New-Object Drawing.Size(880, 404); $chart.Anchor = 'Top, Bottom, Left, Right'; $chart.Font = New-Object Drawing.Font('Segoe UI', 9); $gform.Controls.Add($chart)
  $script:gExpl = New-Object Windows.Forms.Label; $gExpl.Location = New-Object Drawing.Point(14, 452); $gExpl.Size = New-Object Drawing.Size(872, 102); $gExpl.Anchor = 'Bottom, Left, Right'; $gExpl.Font = New-Object Drawing.Font('Segoe UI', 9); $gform.Controls.Add($gExpl)
  $gform.Add_FormClosing({ param($s, $ev) if ($ev.CloseReason -eq 'UserClosing') { $ev.Cancel = $true; $gform.Hide() } }); EscHides $gform
  $gSel.Add_SelectedIndexChanged({ if ($gSel.SelectedIndex -ge 0) { try { ShowCurves } catch { $chart.Clear(); $chart.Message = $_.Exception.Message; $chart.Invalidate() } } })
}
# One day of the app's log: T, V, Pd, Pc. Lines written with decimal commas (before 2026-12-06 10:46) have 8 fields.
function DayPoints([string]$file, [datetime]$day) {
  $ic = [Globalization.CultureInfo]::InvariantCulture; $pts = New-Object System.Collections.Generic.List[object]
  foreach ($line in @(Get-Content $file | Select-Object -Skip 1)) { $a = $line.Split(',')
    if ($a.Count -eq 5) { $v = $a[1]; $pd = $a[2]; $pc = $a[3] } elseif ($a.Count -eq 8) { $v = $a[1] + '.' + $a[2]; $pd = $a[3] + '.' + $a[4]; $pc = $a[5] + '.' + $a[6] } else { continue }
    try { $o = (New-Object PSObject -Property @{ T = $day.Add([timespan]::Parse($a[0])); V = [double]::Parse($v, $ic); Pd = [double]::Parse($pd, $ic); Pc = [double]::Parse($pc, $ic) }); if ($o.Pd -le 150 -and $o.Pc -le 150) { $pts.Add($o) } } catch {} }
  return ,$pts
}
function AddCurve([string]$name, $xs, $ys, [Drawing.Color]$color, [int]$width, [bool]$right, [float[]]$dash = $null, [bool]$third = $false) {
  $n = @($xs).Count; $x = New-Object double[] $n; $y = New-Object double[] $n
  for ($i = 0; $i -lt $n; $i++) { $x[$i] = if ($xs[$i] -is [datetime]) { $xs[$i].ToOADate() } else { [double]$xs[$i] }; $y[$i] = [double]$ys[$i] }
  $chart.Add($name, $x, $y, $color, $width, $right, $dash, $third)
}
# A charge profile (steps of the share of the usable capacity) as Wh of capacity $cap: power in dashes on the right
# scale, current ($amps) in dots on the third; the charger-limited power steps (-1) and the steps never seen (-2) are not
# drawn. Dash lengths are in pen widths: the thick combined line gets shorter ones.
function AddProfile([string]$name, $p, [Drawing.Color]$color, [int]$width, [double]$cap, [bool]$amps = $false) {
  $n = @($p).Count; $ks = @(for ($k = 0; $k -lt $n; $k++) { if ([double]$p[$k] -ge 0) { $k } }); if (-not $ks.Count -or $cap -le 0) { return }
  $dash = if ($amps) { [float[]]@((2.0 / $width), (3.0 / $width)) } else { [float[]]@((6.0 / $width), (4.0 / $width)) }
  AddCurve $name @($ks | ForEach-Object { ($_ + 0.5) / $n * $cap }) @($ks | ForEach-Object { [double]$p[$_] }) $color $width $true $dash $amps
}
# The battery now on the battery chart: a line at the energy left and a dot at each value measured (the voltage; in charge
# the power and the current too), beside the means and not placed on them. $script:nowV, nowPc: set by Tick at each sample.
function ShowNow {
  if (-not $script:gform -or $gSel.SelectedIndex -lt 0 -or $script:curItems[$gSel.SelectedIndex][0] -ne 'bat') { return }
  if (-not $script:cal -or $null -eq $script:acWh -or -not $script:nowV) { $chart.SetNow([double]::NaN, ''); return }
  $v = [double]$script:nowV; $w = [double]$script:nowPc
  if ($w -ge 0.3) {
    $chart.SetNow([double]$script:acWh, (L 'cur_now_ch' $script:acWh $v $w ($w / $v)))
    $chart.AddDot(1, $w, [Drawing.Color]::FromArgb(60, 140, 235)); $chart.AddDot(2, $w / $v, [Drawing.Color]::FromArgb(0, 150, 136)); $chart.AddDot(0, $v, [Drawing.Color]::FromArgb(200, 60, 60))
  } else { $chart.SetNow([double]$script:acWh, (L 'cur_now' $script:acWh $v)); $chart.AddDot(0, $v, [Drawing.Color]::FromArgb(45, 45, 45)) }
}
function ShowCurves {
  $chart.Clear()
  $dark = [Drawing.Color]::FromArgb(45, 45, 45); $it = $script:curItems[$gSel.SelectedIndex]
  if ($it[0] -eq 'day') {
    $p = DayPoints $it[1] $it[2]
    if ($p.Count) {
      # No line across a gap in the log (the laptop asleep or off): the battery's state meanwhile is unknown.
      $xs = New-Object Collections.ArrayList; $vs = New-Object Collections.ArrayList; $pds = New-Object Collections.ArrayList; $pcs = New-Object Collections.ArrayList
      for ($i = 0; $i -lt $p.Count; $i++) {
        if ($i -gt 0 -and ($p[$i].T - $p[$i-1].T).TotalSeconds -gt 120) { [void]$xs.Add($p[$i].T); [void]$vs.Add([double]::NaN); [void]$pds.Add([double]::NaN); [void]$pcs.Add([double]::NaN) }
        [void]$xs.Add($p[$i].T); [void]$vs.Add($p[$i].V); [void]$pds.Add($p[$i].Pd); [void]$pcs.Add($p[$i].Pc) }
      AddCurve (L 'cur_v') $xs $vs $dark 2 $false
      AddCurve (L 'cur_pd') $xs $pds ([Drawing.Color]::FromArgb(240, 150, 30)) 1 $true
      AddCurve (L 'cur_pc') $xs $pcs ([Drawing.Color]::FromArgb(60, 140, 235)) 1 $true
      # A day on mains with the battery at rest moves by a few mV: the voltage axis spans 1 V at least, so such a day
      # reads flat instead of magnifying the reading's noise.
      $chart.XIsTime = $true; $chart.YMinSpan = 1.0; $chart.XTitle = L 'cur_time'; $chart.YTitle = L 'cur_v'; $chart.Y2Title = L 'cur_w' }
  } else {
    # The curves in use, each the mean of the app's measurements: discharge and charge voltage, charge power and current.
    # The charge power drawn is the current times the voltage, step by step, so the three charge curves come from the
    # same charges. charge_W, the power profile of the time to full, is not drawn: it keeps only the steps where the
    # battery sets the power, made non-increasing, and the charges it averages are not the same ones.
    $cap = if ($script:cal) { [double]$script:cal.energy_Wh } else { 0.0 }
    if ($script:cal) { AddCurve (L 'cur_vdis') @($script:cal.curve | ForEach-Object { [double]$_[1] }) @($script:cal.curve | ForEach-Object { [double]$_[0] }) $dark 3 $false }
    if ($script:cal -and $script:cal.charge_V -and $cap -gt 0) { $cvp = @($script:cal.charge_V | ForEach-Object { [double]$_ }); $n = $cvp.Count; $ks = @(for ($k = 0; $k -lt $n; $k++) { if ($cvp[$k] -ge 0) { $k } })
      if ($ks.Count) { AddCurve (L 'cur_vchg') @($ks | ForEach-Object { ($_ + 0.5) / $n * $cap }) @($ks | ForEach-Object { $cvp[$_] }) ([Drawing.Color]::FromArgb(200, 60, 60)) 3 $false } }
    if ($script:cal -and $script:cal.charge_A -and $script:cal.charge_V -and @($script:cal.charge_A).Count -eq @($script:cal.charge_V).Count) {
      $cap0 = @($script:cal.charge_A | ForEach-Object { [double]$_ }); $cvp0 = @($script:cal.charge_V | ForEach-Object { [double]$_ })
      $cwp = @(for ($k = 0; $k -lt $cap0.Count; $k++) { if ($cap0[$k] -ge 0 -and $cvp0[$k] -ge 0) { [math]::Round($cap0[$k] * $cvp0[$k], 2) } else { -2.0 } })
      AddProfile (L 'cur_wchg') $cwp ([Drawing.Color]::FromArgb(60, 140, 235)) 3 $cap }
    if ($script:cal -and $script:cal.charge_A) { AddProfile (L 'cur_achg') @($script:cal.charge_A) ([Drawing.Color]::FromArgb(0, 150, 136)) 3 $cap $true }
    $chart.XMin = 0; $chart.Y2FromZero = $true; $chart.Y3FromZero = $true; $chart.XTitle = L 'cur_ewh'; $chart.YTitle = L 'cur_v'; $chart.Y2Title = L 'cur_w'; $chart.Y3Title = L 'cur_a'
    if ($chart.Series.Count) { ShowNow }
  }
  $gExpl.Text = if ($chart.Series.Count) { L $(if ($it[0] -eq 'day') { 'cur_x_day' } else { 'cur_x_bat' }) } else { '' }
  if (-not $chart.Series.Count) { $chart.Message = L 'cur_none' }; $chart.Invalidate()
}
function CurvesOpen {
  CurvesForm
  # The battery chart first (the one opened), then the days, newest first.
  $script:curItems = New-Object System.Collections.Generic.List[object]; $names = New-Object System.Collections.Generic.List[string]
  $script:curItems.Add(@('bat', '', $null)); $names.Add((L 'cur_bat'))
  foreach ($f in @(Get-ChildItem $LogDir -Filter 'battery-*.csv' | Sort-Object Name -Descending)) { if ($f.Name -match '(\d{8})') { $d = [datetime]::ParseExact($matches[1], 'yyyyMMdd', $null); $script:curItems.Add(@('day', $f.FullName, $d)); $names.Add((L 'cur_day' $d.ToString('d'))) } }
  $gSel.Items.Clear(); $gSel.Items.AddRange([object[]]$names.ToArray()); $gSel.SelectedIndex = 0
  if ($gform.WindowState -eq 'Minimized') { $gform.WindowState = 'Normal' }; $gform.Show(); $gform.Activate()
}
$bCur.Add_Click({ CurvesOpen })
$pReload.Add_Click({ try { PowerToForm; $pMsg.Text = '' } catch { $pMsg.Text = $_.Exception.Message } })
$pApply.Add_Click({ try { $m = EnsureBackup; FormToPower; PowerToForm; $pMsg.Text = ($m + ' ' + (L 'pw_done')).Trim() } catch { $pMsg.Text = L 'pw_err' $_.Exception.Message }; CalRefresh })
$pOff.Add_Click({ try { $m = EnsureBackup; PowerDisableAll; PowerToForm; $pMsg.Text = ($m + ' ' + (L 'pw_done')).Trim() } catch { $pMsg.Text = L 'pw_err' $_.Exception.Message }; CalRefresh })
$pRestore.Add_Click({ try { $d = PowerRestore; PowerToForm; if ($d) { $pMsg.Text = L 'pw_restored' $d } else { $pMsg.Text = L 'pw_nobackup' } } catch { $pMsg.Text = L 'pw_err' $_.Exception.Message }; CalRefresh })

# ---- alarm window
$aform = New-Object Windows.Forms.Form
$aform.Text = L 'alarm_title'; $aform.TopMost = $true; $aform.FormBorderStyle = 'FixedDialog'; $aform.ClientSize = New-Object Drawing.Size(520, 200); $aform.StartPosition = 'CenterScreen'; $aform.ControlBox = $false
$aBig = NewLabel $aform 12 12 496 50 26 $true; $aBig.Text = L 'alarm_big'; $aBig.TextAlign = 'MiddleCenter'
$aSmall = NewLabel $aform 12 70 496 50 11 $false; $aSmall.TextAlign = 'MiddleCenter'
$aSnooze = NewButton $aform 12 150 160 (L 'alarm_snooze'); $aOk = NewButton $aform 180 150 130 (L 'alarm_ok'); $aShut = NewButton $aform 318 150 190 (L 'alarm_shutdown')
$script:snoozeUntil = [datetime]::MinValue; $script:alarmAck = $false; $script:flash = $false
$atimer = New-Object Windows.Forms.Timer; $atimer.Interval = 700
$atimer.Add_Tick({
  $script:flash = -not $script:flash; $aform.BackColor = if ($script:flash) { [Drawing.Color]::FromArgb(230, 40, 40) } else { [Drawing.Color]::FromArgb(255, 210, 210) }
  $aBig.ForeColor = if ($script:flash) { [Drawing.Color]::White } else { [Drawing.Color]::DarkRed }
  if (((Get-Date) - $script:lastBeep).TotalSeconds -ge 4) { [Media.SystemSounds]::Hand.Play(); $script:lastBeep = Get-Date }
})
function AlarmShow($e) { $aSmall.Text = L 'alarm_small' $e.Cut.ToString('HH:mm') (Fmt $e.Min); if (-not $aform.Visible) { $aform.Show(); $atimer.Start() }; $aform.Activate() }
function AlarmHide { $atimer.Stop(); $aform.Hide() }
# ---- battery saver question: asked once the battery has stayed full on mains for 2 hours (Lenovo conservation mode
# available, not on yet). Yes: on. No: never asked again (the setting stays in Settings). Later or closed: a day later.
$qform = New-Object Windows.Forms.Form; $qform.Text = L 'cons_title'; if ($appIcon) { $qform.Icon = $appIcon }; $qform.TopMost = $true; $qform.FormBorderStyle = 'FixedDialog'; $qform.MaximizeBox = $false; $qform.MinimizeBox = $false
$qform.ClientSize = New-Object Drawing.Size(520, 262); $qform.StartPosition = 'CenterScreen'
$qT = NewLabel $qform 12 12 496 196 10 $false; $qT.Text = L 'cons_q' $App.consLevel
$qYes = NewButton $qform 12 222 200 (L 'cons_yes' $App.consLevel); $qNo = NewButton $qform 218 222 180 (L 'cons_no'); $qLater = NewButton $qform 404 222 104 (L 'cons_later')
$qYes.Add_Click({ $qform.Hide(); $cbCons.Checked = $true })
$qNo.Add_Click({ $App.consAsk = 'never'; SaveApp; $qform.Hide() })
$qLater.Add_Click({ $qform.Close() })
$qform.Add_FormClosing({ param($s, $ev) if ($ev.CloseReason -eq 'UserClosing') { $ev.Cancel = $true; $App.consNext = (Get-Date).AddDays(1).ToString('o'); SaveApp; $qform.Hide() } }); EscHides $qform
$aSnooze.Add_Click({ $script:snoozeUntil = (Get-Date).AddMinutes(5); AlarmHide })
$aOk.Add_Click({ $script:alarmAck = $true; AlarmHide })
$aShut.Add_Click({ if ([Windows.Forms.MessageBox]::Show((L 'alarm_confirm'), (L 'alarm_title'), 'YesNo', 'Warning') -eq 'Yes') { AlarmHide; Stop-Computer -Force } })

function NoteText {
  $st = GetState; if ($st) { $n = @{ charge = 1; power = 2; ready = 3; recording = 4 }[[string]$st.step]; if ($n) { return L 'note_calrun' $n } }
  if (-not $script:cal) { if ($script:calOther) { return L 'note_changed' }; return L 'note_none' }
  $cap = L 'note_cap0' $script:cal.energy_Wh
  if ($script:cal.cap_est) { $cap += L 'note_est' }
  if ($null -ne $script:cal.seg_base) { $n = [int]$script:cal.seg_n; $nc = [int]$script:cal.seg_nc; $parts = @()
    if ($n -eq 1) { $parts += L 'seg_d1' } elseif ($n -gt 1) { $parts += L 'seg_dn' $n }; if ($nc -eq 1) { $parts += L 'seg_c1' } elseif ($nc -gt 1) { $parts += L 'seg_cn' $nc }
    $cap += L 'note_seg' ($parts -join (L 'seg_and')) $script:cal.seg_base }
  $d = DayShort ([string]$script:cal.date)
  $how = if ($script:cal.File -ne $CalFile) { L 'note_builtin' $d } elseif ($script:cal.runs -gt 1) { L 'note_caln' $d $script:cal.runs $script:cal.cutoff_V } else { L 'note_cal' $d $script:cal.cutoff_V }
  $t = $cap + ' ' + $how; if ($script:healthStr) { $t += "`n`n" + $script:healthStr }; return $t
}
function CalIntro { $cH.Text = L 's0'; $cT.Text = L 's0_txt'; $cL.Text = ''; $cNow.Visible = $false; $cStart.Visible = $true; $cApply.Visible = $false; $cSkip.Visible = $false; $cCancel.Text = L 'btn_close' }
function CalStep($s) {
  $st = GetState
  if ($script:resultText) { $cH.Text = L 's5'; $cT.Text = $script:resultText; $cL.Text = ''; $cNow.Visible = $false; $cStart.Visible = $false; $cApply.Visible = $false; $cSkip.Visible = $false; $cCancel.Text = L 'btn_close'; return }
  if (-not $st) { CalIntro; return }
  $cNow.Visible = $false; $cStart.Visible = $false; $cApply.Visible = $false; $cSkip.Visible = $false; $cCancel.Text = L 'btn_cancel'
  switch ($st.step) {
    'charge' {
      $cH.Text = L 's1'; $cT.Text = L 's1_txt'; $cL.Text = L 's1_live' $(if ($s.Ac) { 'OK' } else { '-' }) $s.Pc; $cNow.Visible = $true
      if ($script:acState -eq 'full') { SetState 'power' @{ full_V = [math]::Round($s.V, 2) }; CalStep $s; return }   # same test as the green main window; its voltage is learned
    }
    'power' {
      $cH.Text = L 's2'; $chk = @(PowerCheck); $cL.Text = (($chk | ForEach-Object { L 's2_item' (L $_.Key) $(if ($_.Ok) { L 'ok' } else { L 'todo' }) }) -join "`n"); $cT.Text = L 's2_txt'
      $cApply.Visible = $true; $cSkip.Visible = $true
      if ($script:skipPower -or -not ($chk | Where-Object { -not $_.Ok })) { SetState 'ready' $null; CalStep $s; return }
    }
    'ready' { $cH.Text = L 's3'; $cT.Text = L 's3_txt'; $cL.Text = ''; if (-not $s.Ac -and $s.Dis) { 'time,voltage_V,discharge_W,rem_Wh' | Set-Content $RunFile -Encoding ASCII; SetState 'recording' @{ start = (Get-Date).ToString('o'); start_pct = $(if ($st.partial) { BatteryPct } else { $null }) }; CalStep $s; return } }
    'recording' {
      $cH.Text = L 's4'; $cT.Text = L 's4_txt'
      if (-not $s.Ac) { (Inv '{0},{1:F3},{2:F2},{3:F3}' $s.T.ToString('yyyy-MM-dd HH:mm:ss') $s.V $s.Pd $s.Rem) | Add-Content $RunFile -Encoding ASCII }
      $pts = @(RunPoints); $wh = 0.0; if ($pts.Count) { $ce = CumEnergy $pts; $wh = $ce[$pts.Count - 1] }
      $since = if ($pts.Count) { Fmt (($s.T - $pts[0].T).TotalMinutes) } else { Fmt 0 }
      $cL.Text = L 's4_live' $since $s.V $s.Pd $wh
      if ($s.Ac) { $cL.Text = (L 's4_plugged') }
    }
  }
}
$bCal.Add_Click({ if ($cform.WindowState -eq 'Minimized') { $cform.WindowState = 'Normal' }; $cform.Show(); $cform.Activate(); if ((GetState) -or $script:resultText) { try { CalStep (ReadBattery) } catch {} } else { CalIntro } })
$cStart.Add_Click({ $script:skipPower = $false; SetState 'charge' $null; try { CalStep (ReadBattery) } catch {} })
# Not waiting for the full charge (one that never ends, a charge limit that cannot be turned off): the user is told what
# a calibration from a lower level changes, and the run is marked partial.
$cNow.Add_Click({ if ([Windows.Forms.MessageBox]::Show((L 'now_q' (BatteryPct)), (L 'cal_title'), 'YesNo', 'Warning') -ne 'Yes') { return }
  SetState 'power' @{ partial = $true }; CalRefresh })
$cApply.Add_Click({ try { PowerApply } catch { LogError ('powercfg: ' + $_.Exception.Message); [Windows.Forms.MessageBox]::Show((L 's2_fail' $_.Exception.Message), (L 'cal_title')) | Out-Null }; if ($pform.Visible) { try { PowerToForm; $pMsg.Text = '' } catch {} }; CalRefresh })
$cSkip.Add_Click({ $script:skipPower = $true; CalRefresh })
function CalRefresh { if ($cform.Visible -and ((GetState) -or $script:resultText)) { try { CalStep (ReadBattery) } catch {} } }
$cCancel.Add_Click({ $cform.Close() })

# ---- notification area: minimising hides the window there. The icon is a battery filled to the level, in the window's
# colour (blue while charging, grey when the level is unknown); its tooltip repeats the two big lines. Click: window back.
$tray = New-Object Windows.Forms.NotifyIcon; $tray.Text = L 'title'; if ($appIcon) { $tray.Icon = $appIcon }
$tmenu = New-Object Windows.Forms.ContextMenuStrip; $miVer = $tmenu.Items.Add(((L 'title') + ' ' + $AppVersion)); $miVer.Enabled = $false; [void]$tmenu.Items.Add((New-Object Windows.Forms.ToolStripSeparator))
$miShow = $tmenu.Items.Add((L 'tray_show')); $miShow.Font = New-Object Drawing.Font($miShow.Font, [Drawing.FontStyle]::Bold)
$miQuit = $tmenu.Items.Add((L 'tray_quit')); $tray.ContextMenuStrip = $tmenu; $tray.Visible = $true
function ShowMain { $form.Show(); if ($form.WindowState -eq 'Minimized') { $form.WindowState = 'Normal' }; $form.Activate() }
$miShow.Add_Click({ ShowMain }); $miQuit.Add_Click({ $form.Close() })
$tray.Add_MouseClick({ param($o, $ev) if ($ev.Button -ne 'Left') { return }; if ($form.Visible -and $form.WindowState -ne 'Minimized') { $form.Hide() } else { ShowMain } })
$form.Add_FormClosed({ $tray.Visible = $false; $tray.Dispose() })
$trayRgb = @{ green = @(52, 178, 82); orange = @(240, 150, 30); red = @(225, 45, 45); blue = @(60, 140, 235); grey = @(150, 150, 150) }
$script:trayKey = ''; $script:trayHandle = [IntPtr]::Zero
function TrayShow([string]$tip, $pct, [string]$color) {
  $key = '{0}|{1}' -f $color, $(if ($null -eq $pct) { 'x' } else { [int][math]::Round($pct / 5) })
  if ($key -ne $script:trayKey) {
    $script:trayKey = $key; $n = [Windows.Forms.SystemInformation]::SmallIconSize.Width
    $bmp = New-Object Drawing.Bitmap($n, $n); $g = [Drawing.Graphics]::FromImage($bmp); $g.Clear([Drawing.Color]::Transparent)
    $dark = New-Object Drawing.SolidBrush([Drawing.Color]::FromArgb(45, 45, 45)); $light = New-Object Drawing.SolidBrush([Drawing.Color]::FromArgb(245, 245, 245))
    $c = $trayRgb[$color]; $fill = New-Object Drawing.SolidBrush([Drawing.Color]::FromArgb($c[0], $c[1], $c[2]))
    $bw = [int][math]::Round($n * 0.56); $bw += ($n - $bw) % 2; $x0 = [int](($n - $bw) / 2); $capH = [math]::Max(2, [int][math]::Round($n * 0.1))
    $cw = [int][math]::Round($bw * 0.46); $cw += ($bw - $cw) % 2
    $g.FillRectangle($dark, $x0 + ($bw - $cw) / 2, 0, $cw, $capH); $g.FillRectangle($dark, $x0, $capH, $bw, $n - $capH)
    $ih = $n - $capH - 2; $g.FillRectangle($light, $x0 + 1, $capH + 1, $bw - 2, $ih)
    $fh = if ($null -eq $pct) { $ih } else { [int][math]::Round($ih * $pct / 100) }; if ($null -ne $pct -and $pct -gt 0 -and $fh -lt 1) { $fh = 1 }
    if ($fh -gt 0) { $g.FillRectangle($fill, $x0 + 1, $capH + 1 + $ih - $fh, $bw - 2, $fh) }
    $h = $bmp.GetHicon(); $tray.Icon = [Drawing.Icon]::FromHandle($h); $old = $script:trayHandle; $script:trayHandle = $h
    if ($old -ne [IntPtr]::Zero) { try { [void][BatteryMonitor.Native]::DestroyIcon($old) } catch {} }
    $g.Dispose(); $bmp.Dispose(); $dark.Dispose(); $light.Dispose(); $fill.Dispose()
  }
  if ($tip.Length -gt 63) { $tip = $tip.Substring(0, 63) }; $tray.Text = $tip
}
# The main window's symbol: the battery filled to its level in the tray icon's colour, with a lightning bolt while on
# mains (charging, full or not), none on battery.
function BigIcon($pct, [string]$color, [bool]$ac) {
  $key = '{0}|{1}|{2}' -f $color, $ac, $(if ($null -eq $pct) { 'x' } else { [int][math]::Round($pct / 2) })
  if ($key -eq $script:bigKey) { return }; $script:bigKey = $key
  $bmp = New-Object Drawing.Bitmap(40, 68); $g = [Drawing.Graphics]::FromImage($bmp); $g.Clear([Drawing.Color]::Transparent)
  $dark = New-Object Drawing.SolidBrush([Drawing.Color]::FromArgb(45, 45, 45)); $light = New-Object Drawing.SolidBrush([Drawing.Color]::FromArgb(245, 245, 245))
  $c = $trayRgb[$color]; $fill = New-Object Drawing.SolidBrush([Drawing.Color]::FromArgb($c[0], $c[1], $c[2]))
  $g.FillRectangle($dark, 12, 0, 16, 6); $g.FillRectangle($dark, 0, 6, 40, 62); $g.FillRectangle($light, 3, 9, 34, 56)
  $fh = if ($null -eq $pct) { 52 } else { [int][math]::Round(52 * [math]::Max(0.0, [math]::Min(100.0, [double]$pct)) / 100) }
  if ($fh -gt 0) { $g.FillRectangle($fill, 5, 63 - $fh, 30, $fh) }
  if ($ac) {
    $g.SmoothingMode = 'AntiAlias'; $pts = [Drawing.Point[]]@(@(23, 13), @(9, 40), @(19, 40), @(16, 62), @(31, 32), @(21, 32), @(26, 13) | ForEach-Object { New-Object Drawing.Point($_[0], $_[1]) })
    $bolt = New-Object Drawing.SolidBrush([Drawing.Color]::FromArgb(255, 205, 0)); $pen = New-Object Drawing.Pen([Drawing.Color]::FromArgb(45, 45, 45), 2)
    $g.FillPolygon($bolt, $pts); $g.DrawPolygon($pen, $pts); $bolt.Dispose(); $pen.Dispose()
  }
  $old = $pIco.Image; $pIco.Image = $bmp; if ($old) { $old.Dispose() }
  $g.Dispose(); $dark.Dispose(); $light.Dispose(); $fill.Dispose()
}

# Battery full = the charger has stopped (charge power under 0.3 W for 3 samples) and the battery voltage is at the full
# voltage the calibration learned (step 1, about 12.2 V on a 3-cell battery), less 0.15 V: a charge stopped early (charge limit, charger too
# weak) leaves it lower. Not learned yet: a charge seen ending in a taper (last charge power under 40 % of the stay's
# highest) counts as full; with no charge seen, the Windows gauge at 95 % or more is the only hint left.
# The charge power, not the gauge, marks the real end: a Lenovo gauge was seen at 100 % some 50 min before the charger stopped.
# The sound plays once per stay on mains, and only after a charge was seen: plugging in a full battery stays silent.
function FullSound { $t = New-Object Windows.Forms.Timer; $t.Interval = 1500; $t.Tag = 0; $t.Add_Tick({ param($o, $a) [Media.SystemSounds]::Asterisk.Play(); $o.Tag = $o.Tag + 1; if ($o.Tag -ge 3) { $o.Stop(); $o.Dispose() } }); [Media.SystemSounds]::Asterisk.Play(); $t.Start() }
# The charge after a calibration's cut starts from an empty battery: the energy it puts in, against the energy that
# discharge gave back, is the charge efficiency; its end gives the full voltage; the app's log of it gives the charge
# profile (ChargeProfile). All three go into that discharge's history
# entry and the calibration is combined again. The tracking (energy in the battery, learning) is saved every sample on
# mains, so an app restart during the charge goes on from it. Energy charged while the laptop was off is not seen.
function SaveCharge { if ($null -eq $script:acWh) { return }; (ToJson @{ saved = (Get-Date).ToString('o'); battery = $script:batId; wh = $script:acWh; learn = $script:learn }) | Set-Content $ChargeFile -Encoding UTF8 }
# End of a charge learning. $v: the battery voltage when the charge ended full. $null: the charge stopped before (the
# battery saver's level, the charger unplugged): the profile up to the level reached only, and the learning goes on in
# case the charge resumes (a later stop or the full end replace it). A recharge (any plug-in with at least 10 % of the
# usable capacity to fill, from the level the calibration gave on battery) goes into the latest calibration of this
# battery: its efficiency only when it started under 10 % and that calibration has none yet (the charge from empty after
# a calibration measures it better), no full voltage (it would creep down by the 0.15 V margin).
function LearnCharge($v) {
  $l = $script:learn; $c = $script:cal; if (-not $l -or -not $c) { return }; if ($null -ne $v) { $script:learn = $null }
  $rech = [bool]$l.recharge; $eff = $null
  $out = if ($l.outWh) { [double]$l.outWh } else { 0.0 }   # drawn during short unplugs, charged again
  # A partial run did not give the whole battery's energy: its charge teaches the full voltage and the profile, not the efficiency.
  if ($null -ne $v) { if ($l.inWh -lt 1) { return }; $e = ([double]$l.runWh + $out) / [double]$l.inWh; if (-not $l.partial -and [double]$l.x0 -lt 0.1) { if ($e -lt 0.5 -or $e -gt 0.98) { return }; $eff = $e } }
  $hist = LoadHistory
  $r = if ($rech) { @($hist | Where-Object { [string]$_.battery -eq $script:batId -and -not $_.top }) | Select-Object -Last 1 } else { @($hist | Where-Object { [string]$_.battery -eq $script:batId -and -not $_.top -and [string]$_.date -eq [string]$l.date }) | Select-Object -Last 1 }
  if (-not $r) { return }
  $since = if ($l.since) { [datetime]$l.since } else { (BootTime) }
  $x0 = if ($l.x0) { [double]$l.x0 } else { 0.0 }; $x1 = if ($null -ne $v) { 1.0 } else { [math]::Min(1.0, [double]$script:acWh / [double]$c.energy_Wh) }
  $prof = ChargeProfile (LogPoints $since (Get-Date)) $x0 $x1
  if ($prof) { $r | Add-Member -MemberType NoteProperty -Name charge_W -Value ([double[]](MergeProfile $l.base $prof ($null -ne $v))) -Force } elseif ($null -eq $v -or $rech) { return }
  $ls = LogSamples $since (Get-Date); $cur = ChargeCurrent $ls $x0 $x1; $cv = ChargeCurrent $ls $x0 $x1 $true
  if ($cur) { $r | Add-Member -MemberType NoteProperty -Name charge_A -Value ([double[]](MergeCurrent $l.baseA $cur)) -Force }
  if ($cv) { $r | Add-Member -MemberType NoteProperty -Name charge_V -Value ([double[]](MergeCurrent $l.baseV $cv)) -Force }
  if ($null -ne $eff -and (-not $rech -or -not $r.charge_eff)) { $r | Add-Member -MemberType NoteProperty -Name charge_eff -Value ([math]::Round($eff, 2)) -Force }
  if ($null -ne $v -and -not $rech) { $r | Add-Member -MemberType NoteProperty -Name full_V -Value ([math]::Round([double]$v, 2)) -Force }
  SaveHistory $hist; $c2 = CombineRuns @($hist | Where-Object { [string]$_.battery -eq $script:batId }); (ToJson $c2) | Set-Content $CalFile -Encoding UTF8
  $script:cal = LoadCalibration; ShowNote
}
# The line under the figures on mains about the time to full: what is missing and what teaches it. $tgt: the battery
# saver's level, when it decides.
function ChargeNote($tgt) {
  if (GetState) { return '' }
  if ($script:learn) { if ($tgt) { return L 'ch_learning_t' $tgt }; return L 'ch_learning' }
  if (-not $script:cal) { return L 'ac_nocal' }
  $t = if ($tgt) { $tgt / 100.0 } else { 1.0 }
  if ($script:cal.charge_W -and (ProfileReaches $script:cal.charge_W $t)) { return '' }
  if ($tgt) { return L 'ch_unlearned_t' $tgt }; return L 'ch_unlearned'
}
# Time to full while charging. The energy still to put in (the share of the usable capacity not stored yet, over the
# charge efficiency) goes through the steps of the learned charge profile, each at its learned power but never above
# the power now (a charge only slows down); unknown steps (the charger's limit then) at the power now. The power does not
# tell the level: a battery charged again from half takes far more than the profile at the same level (a worn battery: 26 W at
# 50 %, 14 W in the charge from empty). No profile learned yet, or level unknown: no time. $target: share of the usable
# capacity to reach (0.6 with the battery saver on). A profile that does not reach the target: no time.
function ChargeTime([double]$pNow, [double]$target = 1.0) {
  $c = $script:cal; if (-not $c -or -not $c.charge_W -or $pNow -lt 0.3 -or $null -eq $script:acWh -or -not (ProfileReaches $c.charge_W $target)) { return $null }
  $prof = @($c.charge_W | ForEach-Object { [double]$_ }); $n = $prof.Count
  $eff = if ($c.charge_eff) { [double]$c.charge_eff } else { 0.8 }; $ein = [double]$c.energy_Wh / $eff
  $x = [math]::Min(0.999, [math]::Max(0.0, $script:acWh / [double]$c.energy_Wh)); if ($x -ge $target) { return 0.0 }; $k = [int][math]::Floor($x * $n); $h = 0.0
  # The learned profile gives the shape of the charge, not its power: the same battery took 14 W at half charge when
  # charged from empty and 21 W when recharged from half. The profile is scaled so its step at the present level matches
  # the present power.
  # Still at the charger's limit (no learned power at the present level): the taper ahead is not scaled up.
  $j = $k; while ($j -lt $n -and $prof[$j] -lt 0) { $j++ }; $r = if ($j -lt $n) { $pNow / $prof[$j] } else { 1.0 }; if ($j -gt $k) { $r = [math]::Min(1.0, $r) }
  while ([double]$k / $n -lt $target -and $k -lt $n) { $w = [math]::Min($target, [double]($k + 1) / $n) - [math]::Max($x, [double]$k / $n); $p = if ($prof[$k] -ge 0) { $r * $prof[$k] } else { $pNow }; $h += $w * $ein / $p; $k++ }
  return 60 * $h
}
# Lenovo battery conservation (IdeaPad, Legion): on mains the laptop runs from the charger and the battery stops charging
# at about 60 %; above that level, turning it on holds the battery where it is. For 70 or 80 % the app lets the battery
# charge with conservation off and turns it on at that level, and off again under the level less 3 points. Through Lenovo's energy driver, the one Lenovo Vantage uses (\\.\EnergyDrv, request 0x831020F8, one
# byte): 0xFF reads the state (bit 5 set: on), 3 turns it on, 5 off. Any user may send it. Other laptops: no driver, no
# setting shown. A full charge is needed during a calibration, for the charge after its cut, and when asked for once
# (until the charger is unplugged): conservation is off then and back on after, also when Lenovo Vantage had set it.
# The charge after a calibration's cut, being learned (a recharge being learned keeps the battery saver).
function PostLearn { return [bool]($script:learn -and -not $script:learn.recharge) }
function ConsRead { try { $v = [BatteryMonitor.Native]::Energy(0xFF); if ($v -lt 0) { return $null }; return (($v -band 32) -ne 0) } catch { return $null } }
function ConsSet([bool]$on) { try { [void][BatteryMonitor.Native]::Energy([byte]$(if ($on) { 3 } else { 5 })) } catch {}; $script:consOn = ConsRead }
function ApplyCons {
  if (-not $script:consOk) { return }
  $script:consOn = ConsRead; if ($null -eq $script:consOn) { return }
  if ((GetState) -or (PostLearn) -or $script:fullOnce) { if ($script:consOn) { if (-not $App.conserve) { $App.consRestore = $true; SaveApp }; ConsSet $false } }
  elseif ($App.conserve -or $App.consRestore) {
    $want = $true
    if ($App.conserve -and $App.consLevel -gt 60 -and [Windows.Forms.SystemInformation]::PowerStatus.PowerLineStatus -eq 'Online') {
      $pct = if ($null -ne $script:levelPct) { $script:levelPct } else { BatteryPct }
      if ($pct -ge 0) { $want = if ($script:consOn -and -not $script:consFirst) { $pct -ge $App.consLevel - 3 } else { $pct -ge $App.consLevel } }; $script:consFirst = $false
    }
    if ($want -ne $script:consOn) { ConsSet $want }; if ($App.consRestore) { $App.consRestore = $false; SaveApp }
  }
}
# The level the saver works towards, while it decides (no calibration, no full charge asked).
function ConsTarget { if ($script:consOk -and ($App.conserve -or $App.consRestore) -and -not ((GetState) -or (PostLearn) -or $script:fullOnce)) { if ($App.conserve) { return $App.consLevel }; return 60 }; return $null }
function AcState($e) {
  if ($e.Pc -ge 0.3) { $script:acIdle = 0; $script:charged = $true; $script:lastPc = $e.Pc; $script:maxPc = [math]::Max($script:maxPc, $e.Pc); return 'charging' }
  $script:acIdle++
  if ($script:acIdle -lt 3) { return 'idle' }
  if ($script:cal -and $script:cal.full_V) { if ($e.V -ge [double]$script:cal.full_V - 0.15) { return 'full' }; return 'idle' }
  if ($script:charged) { if ($script:lastPc -le 0.4 * $script:maxPc) { return 'full' }; return 'idle' }
  if ((BatteryPct) -ge 95) { return 'full' }
  return 'idle'
}
function Tick {
  try {
    $s = ReadBattery; Remember $s
    $f = Join-Path $LogDir ('battery-' + $s.T.ToString('yyyyMMdd') + '.csv')
    if (-not (Test-Path $f)) { 'time,voltage_V,discharge_W,charge_W,ac' | Set-Content $f -Encoding ASCII }
    (Inv '{0},{1:F3},{2:F2},{3:F2},{4}' $s.T.ToString('HH:mm:ss') $s.V $s.Pd $s.Pc ([int]$s.Ac)) | Add-Content $f -Encoding ASCII
    # Once unplugged, the voltage needs minutes under load to settle (8; 30 after a charge, held high meanwhile): until
    # then the level is the one counted on the charger less the energy drawn since, also when the charger comes back.
    if ($s.Ac -or -not $s.Dis) { $script:countWh = $null; $script:unplugT = $null; if ($s.Pc -ge 0.3) { $script:lastChargeT = $s.T } }
    elseif ($null -eq $script:unplugT) {
      $script:unplugT = $s.T; $script:settleMin = if ($script:lastChargeT -and ($s.T - $script:lastChargeT).TotalMinutes -le 10) { 30 } else { 8 }
      $script:countWh = if ($script:acState -and $script:acState -ne 'battery' -and $null -ne $script:acWh) { [double]$script:acWh } else { $null } }
    elseif ($null -ne $script:countWh) {
      $h = if ($script:prevT) { ($s.T - $script:prevT).TotalHours } else { 0 }; if ($h -gt 0 -and $h -lt 0.1) { $script:countWh = [math]::Max(0.0, $script:countWh - $s.Pd * $h) }
      if (($s.T - $script:unplugT).TotalMinutes -ge $script:settleMin) { $script:countWh = $null } }
    $e = Estimate $script:cal; ApplyCons
    $form.BackColor = $colors[$e.Level]; $lN.Text = NoteText
    $dt = if ($script:prevT) { ($s.T - $script:prevT).TotalHours } else { 0 }; $script:prevT = $s.T
    if ($e.Ac) {
      $lV.Text = '{0:N2} V   {1:N2} A   {2:N1} W' -f $e.V, $(if ($e.V -gt 0) { $s.Pc / $e.V } else { 0 }), $s.Pc; $lT.Text = $e.Advice; $lA.Text = ''; $form.Text = L 'title'; $script:alarmAck = $false; $script:snoozeUntil = [datetime]::MinValue; if ($aform.Visible) { AlarmHide }
      # The stay on battery that just ended teaches the resistance and the wear (a calibration that records goes on).
      if ($script:acState -eq 'battery') { $st1 = GetState; if (-not ($st1 -and $st1.step -eq 'recording')) { try { LearnDischarges $null (Get-Date) } catch { LogError ('learn discharges: ' + $_.Exception.Message) } } }
      # Plugged in with at least 10 % of the usable capacity to fill: this recharge is learned, from the level the
      # calibration gave on battery (the profiles start at that share).
      if ($script:acState -eq 'battery' -and -not $script:learn -and -not (GetState) -and $script:cal -and $null -ne $script:acWh -and $script:acWh -lt 0.9 * [double]$script:cal.energy_Wh) {
        $hh = LoadHistory; $r = @($hh | Where-Object { [string]$_.battery -eq $script:batId -and -not $_.top }) | Select-Object -Last 1
        if ($r) { $script:learn = New-Object PSObject -Property @{ date = [string]$r.date; runWh = [double]$script:cal.energy_Wh - $script:acWh; partial = $false; inWh = 0.0; outWh = 0.0; since = $s.T.ToString('o'); recharge = $true; x0 = [math]::Max(0.0, $script:acWh / [double]$script:cal.energy_Wh); base = $r.charge_W; baseA = $r.charge_A; baseV = $r.charge_V; partDone = $false } }
      }
      # A stay that started full teaches the top of the curve.
      if ($script:acState -eq 'battery' -and -not (GetState)) { try { [void](LearnTopRuns $null (Get-Date)) } catch { LogError ('learn top runs: ' + $_.Exception.Message) } }
      $script:acState = AcState $e
      # On mains Windows gives the battery's charge only, not what the laptop draws: while the battery neither charges nor
      # discharges, only its voltage (0 A, 0 W would read as if the laptop drew nothing); the details say what is shown.
      if ($script:acState -ne 'charging') { $lV.Text = '{0:N2} V   {1}' -f $e.V, (L 'bat_rest') }
      # On the charger the voltage says little about the charge: the energy left when the charger was plugged in goes on
      # from the charge power times the charge efficiency the calibration learned (0.8 when unknown), under the full
      # energy until the charger stops.
      $full = if ($script:cal) { [double]$script:cal.energy_Wh } else { $null }; $eff = if ($script:cal -and $script:cal.charge_eff) { [double]$script:cal.charge_eff } else { 0.8 }
      if ($null -ne $script:acWh -and $full -and $dt -gt 0 -and $dt -lt 0.1) { $script:acWh = [math]::Min(0.99 * $full, $script:acWh + $eff * $s.Pc * $dt) }
      if ($script:learn -and $dt -gt 0 -and $dt -lt 0.1) { $script:learn.inWh += $s.Pc * $dt }
      if ($script:acState -eq 'full' -and $full) { $script:acWh = $full; if ($script:learn) { LearnCharge $s.V } }
      # The first "full" of this stay on mains: where the charge slowed down, and the wear check.
      if ($script:acState -eq 'full' -and -not $script:fullLearned) { $script:fullLearned = $true; try { LearnCharges $null (Get-Date) } catch { LogError ('learn charges: ' + $_.Exception.Message) } }
      # The charge stopped before full (the battery saver's level, a charger that stops): learn up to there, once per stop.
      if ($script:learn) { if ($script:acState -eq 'charging') { $script:learn | Add-Member -MemberType NoteProperty -Name partDone -Value $false -Force }
        elseif ($script:acState -eq 'idle' -and $script:acIdle -ge 3 -and $script:charged -and -not $script:learn.partDone) { $script:learn | Add-Member -MemberType NoteProperty -Name partDone -Value $true -Force; LearnCharge $null } }
      # Started on mains with nothing saved: the Windows gauge's share of the usable capacity as a starting point, the
      # count goes on from it. The charge power: median of the last samples on mains (the first ones after plugging in read 0).
      if ($null -eq $script:acWh -and $full -and $s.Rem -gt 0) { if (-not $script:winFull) { $script:winFull = WinFullWh }; if ($script:winFull -gt 0) { $script:acWh = $full * [math]::Min(1.0, $s.Rem / $script:winFull) } }
      $consTgt = ConsTarget; $m = $null; if ($script:acState -eq 'charging') { $m = ChargeTime (Median @($script:hist | Where-Object { $_.Ac -and $_.Pc -ge 0.3 } | Select-Object -Last 5 | ForEach-Object { $_.Pc })) $(if ($consTgt) { $consTgt / 100.0 } else { 1.0 }) }
      SaveCharge
      # Not calibrated: the Windows gauge, as on battery.
      if (-not $script:cal) { if (-not $script:winFull) { $script:winFull = WinFullWh }; if ($script:winFull -gt 0 -and $s.Rem -gt 0) { $full = $script:winFull; $script:acWh = [math]::Min($full, $s.Rem) } }
      # On mains the battery gives no power, so the time left is what the stored energy lasts at the calibration's mean
      # power; the line below says so. The state goes on the big advice line.
      $pctNow = if ($null -ne $script:acWh -and $full) { 100 * $script:acWh / $full } else { $null }; $script:levelPct = $pctNow
      if ($null -ne $pctNow) {
        $pm = if ($script:cal) { [double]$script:cal.mean_W } else { 0 }
        $lW.Text = '{0:N1} Wh   {1:N0} %' -f $script:acWh, $pctNow; if ($pm -gt 0) { $lW.Text += '   ' + (Fmt (60 * $script:acWh / $pm)); $lT.Text = L $(if ($script:cal.runs -gt 1) { 'ac_atn' } else { 'ac_at' }) $pm }
        $form.Text = '{0} - {1:N0} %' -f (L 'title'), $pctNow
      } else { $lW.Text = '' }
      # Battery saver on: charging goes to the chosen level, then the charge is held there.
      $lA.Text = L 'big_idle'
      if ($script:acState -eq 'charging') { $lA.Text = if ($null -eq $m -or $m -lt 1) { L 'big_charging' } elseif ($consTgt) { L 'to_level' (Fmt $m) (Get-Date).AddMinutes($m).ToString('HH:mm') $consTgt } else { L 'full_in' (Fmt $m) (Get-Date).AddMinutes($m).ToString('HH:mm') } }
      elseif ($script:consOn -and $script:acState -eq 'idle') { $lA.Text = if ($null -ne $pctNow) { L 'held' $pctNow } else { L 'held_x' $(if ($consTgt) { $consTgt } else { 60 }) } }
      if ($script:acState -eq 'full') { if (-not $script:fullSince) { $script:fullSince = Get-Date } } else { $script:fullSince = $null }
      if ($script:consOk -and -not $App.conserve -and -not $script:consOn -and $App.consAsk -ne 'never' -and $script:fullSince -and ((Get-Date) - $script:fullSince).TotalHours -ge 2 -and -not (GetState) -and -not $qform.Visible -and (-not $App.consNext -or (Get-Date) -ge [datetime]$App.consNext)) { $qform.Show(); $qform.Activate() }
      $tipColor = if ($script:acState -eq 'charging') { 'blue' } elseif ($null -eq $pctNow) { 'grey' } else { 'green' }
      if ($script:acState -eq 'full') {
        $form.BackColor = $colors.full; if ($null -eq $pctNow) { $lT.Text = L 'onac_full' }; $lA.Text = L 'full_big'; $form.Text = (L 'title') + ' - ' + (L 'full_big')
        if ($script:charged -and -not $script:fullDone) { $script:fullDone = $true; if ($App.fullSound) { FullSound }; if ($form.Visible) { $form.Activate() } else { $tray.ShowBalloonTip(8000, (L 'title'), (L 'full_big'), 'Info') } }
      }
      TrayShow ($lV.Text + "`n" + $(if ($lW.Text) { $lW.Text } else { $lT.Text })) $pctNow $tipColor; BigIcon $pctNow $tipColor $true
      $lT.Text += ' ' + $(if ($script:acState -eq 'charging') { L 'ac_draw_ch' } else { L 'ac_draw' })
      $cn = ChargeNote $consTgt; if ($cn) { $lT.Text += "`n" + $cn }
    }
    else {
      # Unplugged during a charge being learned: what was charged so far is learned (up to the level the count reached).
      if ($script:learn -and $script:acState -ne 'battery' -and $script:charged -and -not $script:learn.partDone) { $script:learn | Add-Member -MemberType NoteProperty -Name partDone -Value $true -Force; LearnCharge $null }
      $script:acIdle = 0; $script:charged = $false; $script:lastPc = 0.0; $script:maxPc = 0.0; $script:fullDone = $false; $script:fullSince = $null; $script:fullOnce = $false; $script:fullLearned = $false; $script:acState = 'battery'; $script:acWh = $e.Wh; $script:levelPct = $e.Pct; $script:consFirst = $true
      # A short unplug during the charge after a calibration's cut does not spoil its learning: the energy drawn meanwhile
      # is charged again, so it is counted (outWh). A real discharge (over 20 % of that run's energy) ends the learning.
      if ($script:learn) { if ($dt -gt 0 -and $dt -lt 0.1) { $o = if ($script:learn.outWh) { [double]$script:learn.outWh } else { 0.0 }; $script:learn | Add-Member -MemberType NoteProperty -Name outWh -Value ($o + $s.Pd * $dt) -Force }
        if ([double]$script:learn.outWh -gt 0.2 * [double]$script:learn.runWh) { $script:learn = $null } }
      if ($script:learn) { SaveCharge } elseif (Test-Path $ChargeFile) { Remove-Item $ChargeFile }
      $lV.Text = '{0:N2} V   {1:N2} A   {2:N1} W' -f $e.Vs, ($e.Pd / $e.Vs), $e.Pd; $lW.Text = '{0:N1} Wh   {1:N0} %   {2}' -f $e.Wh, $e.Pct, (Fmt $e.Min)
      # Time to empty on the big line, as the time to full on mains; the shutdown advice under Details, unless it is time.
      if ($e.Level -eq 'red') { $lA.Text = $e.Advice; $lT.Text = L 'left' $e.Cut.ToString('HH:mm') } else { $lA.Text = L 'empty_in' (Fmt $e.Min) $e.Cut.ToString('HH:mm'); $lT.Text = $e.Advice }
      $form.Text = '{0} - {1:N0} % - {2}' -f (L 'title'), $e.Pct, (Fmt $e.Min)
      TrayShow ($lV.Text + "`n" + $lW.Text) $e.Pct $e.Level; BigIcon $e.Pct $e.Level $false
      $cs = GetState; if ($e.Level -eq 'red' -and $App.alarm -and -not ($cs -and $cs.step -eq 'recording')) { if (-not $script:alarmAck -and (Get-Date) -ge $script:snoozeUntil) { AlarmShow $e } elseif ($aform.Visible) { $aSmall.Text = L 'alarm_small' $e.Cut.ToString('HH:mm') (Fmt $e.Min) } } else { $script:alarmAck = $false; if ($aform.Visible) { AlarmHide } }
    }
    $script:nowV = if ($e.Ac) { $e.V } else { $e.Vs }; $script:nowPc = $s.Pc; if ($script:gform -and $gform.Visible) { ShowNow }
    $lnkOnce.Enabled = $App.conserve -and -not $script:fullOnce; $lnkOnce.Text = if ($script:fullOnce) { L 'cons_once_on' } else { L 'cons_once' }
    if ((GetState) -or $script:resultText) { CalStep $s }
  } catch { $form.BackColor = $colors.grey; $lV.Text = L 'read_error'; $lW.Text = ''; $err = '{0} [L{1}]' -f $_.Exception.Message, $_.InvocationInfo.ScriptLineNumber; $lT.Text = $err
    # Each new error once in errors.log (version, line): enough to find it on a PC out of reach.
    if ($err -ne $script:lastErr) { $script:lastErr = $err; LogError $err }; $lA.Text = ''; try { TrayShow (L 'read_error') $null 'grey'; BigIcon $null 'grey' $false } catch {} }
  try { UpdTick } catch { $ue = 'update: ' + $_.Exception.Message; if ($ue -ne $script:lastUpdErr) { $script:lastUpdErr = $ue; LogError $ue } }
  DetLayout
}
# At start-up, a calibration still "recording" with Windows booted since its last point means the battery cut the power:
# finish it and show the result. Any other calibration left over (the app was killed, so its window closed) is cancelled.
$st0 = GetState
if ($st0) {
  $done = $false
  if ($st0.step -eq 'recording') {
    try { $pts = @(RunPoints); $boot = (BootTime)
          if ($pts.Count -and $boot -gt $pts[$pts.Count - 1].T) { $script:resultText = FinishCalibration; $script:cal = LoadCalibration; $form.Add_Shown({ $cform.Show(); CalStep $null }); $done = $true } } catch {}
  }
  if (-not $done) { ClearState; LearnCancelled $st0 }
}
# Once: the curves recorded before they were built at the mean power.
if (-not $App.curvesAtPower) { try { [void](RebuildCurves) } catch { LogError ('rebuild curves: ' + $_.Exception.Message) }; $App.curvesAtPower = $true; SaveApp }
# Once: the calibration in use recombined, its charge curves now the mean of the charges (before: the latest per step).
if (-not $App.chargeMean) {
  try { $id = BatteryId; $hall = LoadHistory; $hb = @($hall | Where-Object { [string]$_.battery -eq $id })
    if ($hb.Count -and (Test-Path $CalFile) -and [string](FromJson (ReadText $CalFile)).battery -eq $id) { (ToJson (CombineRuns $hb)) | Set-Content $CalFile -Encoding UTF8; $script:cal = LoadCalibration } }
  catch { LogError ('charge mean: ' + $_.Exception.Message) }; $App.chargeMean = $true; SaveApp }
# Once: the discharges from full already in the logs teach the top of the curve.
if (-not $App.topRunScan) { try { $trN = LearnTopRuns ((Get-Date).AddDays(-30)) (Get-Date); if ($env:BM_REPLAYLOG) { 'top runs learned: {0}' -f $trN } } catch { LogError ('learn top runs: ' + $_.Exception.Message) }; $App.topRunScan = $true; SaveApp }
# Once: the charge current and voltage of the recharges already in the logs.
if (-not $App.chargeVScan) { try { $lcN = LearnCurrents; if ($env:BM_REPLAYLOG) { 'charge currents learned: {0}' -f $lcN } } catch { LogError ('learn currents: ' + $_.Exception.Message) }; $App.chargeVScan = $true; $App.currentScan = $true; SaveApp }
# Once: the current and voltage profiles learned by earlier versions from a charge that began unseen are dropped.
if (-not $App.chargeVRepair) { try { $lcN = LearnCurrents $true; if ($env:BM_REPLAYLOG) { 'charge currents dropped: {0}' -f $lcN } } catch { LogError ('repair currents: ' + $_.Exception.Message) }; $App.chargeVRepair = $true; SaveApp }
# Once: the charges of the last 10 days in the logs (the app learned none before this version).
if (-not $App.chargeScan) { try { LearnCharges ((Get-Date).AddDays(-10)) (Get-Date) } catch { LogError ('learn charges: ' + $_.Exception.Message) }; $App.chargeScan = $true; SaveApp }
if ($script:lastRun) {
  $boot = (BootTime); $script:acWh = 0.0; $script:prevT = $boot   # the charge since boot counts too
  $script:learn = (New-Object PSObject -Property @{ date = [string]$script:lastRun.date; runWh = [double]$script:lastRun.energy_Wh; partial = [bool]$script:lastRun.partial; inWh = 0.0; outWh = 0.0; since = $boot.ToString('o') })
}
elseif (Test-Path $ChargeFile) {
  try { $j = FromJson (ReadText $ChargeFile)
        if ([string]$j.battery -eq $script:batId -and [datetime]$j.saved -le (Get-Date) -and ((Get-Date) - [datetime]$j.saved).TotalMinutes -lt 10) { $script:acWh = [double]$j.wh; $script:prevT = [datetime]$j.saved; $script:learn = $j.learn
          if ($script:cal) { $script:levelPct = 100 * $script:acWh / [double]$script:cal.energy_Wh } } } catch {}   # levelPct: the saver's first decision uses the app's count, not the Windows gauge
}
# Quitting the app closes the calibration window too, so it cancels the calibration.
# Quitting with the saver wanted but off (charging towards 70 or 80 %) turns it on: closed, the app would no longer stop
# the charge. Not during a full charge for a calibration's learning: the next start goes on with it.
$form.Add_FormClosing({ if (GetState) { ClearState }; if ($script:consOk -and ($App.conserve -or $App.consRestore) -and -not (PostLearn) -and $script:consOn -eq $false) { ConsSet $true } })
$script:consOk = $null -ne (ConsRead); ShowDetails
$timer = New-Object Windows.Forms.Timer; $timer.Interval = $SampleSec * 1000; $timer.Add_Tick({ Tick })
# Plugging or unplugging the charger refreshes both windows within a second, not at the next 15 s sample. The cheap
# line-status check runs every second; on a change a full sample is taken at once and again 3 s later, in case WMI lags.
$script:lineStatus = [Windows.Forms.SystemInformation]::PowerStatus.PowerLineStatus; $script:recheck = 0
$acTimer = New-Object Windows.Forms.Timer; $acTimer.Interval = 1000
$acTimer.Add_Tick({
  if ($showEvt.WaitOne(0)) { ShowMain }
  if ($quitEvt.WaitOne(0)) { $form.Close(); return }
  if ($script:updChild -and $script:updChild.HasExited) { $script:updChild = $null; try { UpdTick } catch {}; DetLayout }   # a check or a failed install just ended
  $ls = [Windows.Forms.SystemInformation]::PowerStatus.PowerLineStatus
  if ($ls -ne $script:lineStatus) { $script:lineStatus = $ls; $script:recheck = 3; Tick }
  elseif ($script:recheck -gt 0) { $script:recheck--; if ($script:recheck -eq 0) { Tick } }
})
if ($StartInTray) { $form.Opacity = 0 }
$form.Add_Shown({ if ($StartInTray) { $form.Hide(); $form.Opacity = 1 }; Tick; $timer.Start(); $acTimer.Start() })
if ($UiTest) { PowerToForm; Tick; 'ui ok: main {0}, calibration {1}, power {2} rows, alarm {3}; main text: {4} / {5} / {6} / {7}; tray: {8}; note: {9}; link: {10}, height {11}, saver driver {12} on {13}' -f $form.Controls.Count, $cform.Controls.Count, $script:pctl.Count, $aform.Controls.Count, $lV.Text, $lW.Text, $lT.Text, $lA.Text, ($tray.Text -replace "`n", ' | '), ($lN.Text -replace "`n", ' | '), $lnk.Text, $form.ClientSize.Height, $script:consOk, $script:consOn; if ($script:resultText) { 'result: ' + ($script:resultText -replace "`n", ' | ') }; $tray.Dispose(); exit }
# Application.Run, not ShowDialog: hiding a modal window ends ShowDialog, and the window hides when minimised.
[Windows.Forms.Application]::Run($form)
