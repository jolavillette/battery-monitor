// BatteryMonitor.swift - battery monitor for macOS, the Mac version of battery-monitor.ps1: battery voltage, current and
// power, energy left, time left before the battery runs out, an alarm before the end. Same estimate, same calibration and
// same files as the Windows version (calibration.json, calibration-history.json, logs/battery-yyyyMMdd.csv).
// What differs on a Mac:
// - The battery is read from IOKit (AppleSmartBattery): voltage, signed current (negative while discharging), the gauge.
// - The end of a discharge is not a power cut: macOS puts the Mac to sleep at about 1 % ("Low Power Sleep") and the app
//   goes on after the wake. The battery records the time of that event (BatteryShutdownReason.ShutDownTimestamp), and
//   pmset's log names it: either tells a calibration that its discharge reached the end.
// - No power settings to change for a calibration: the app keeps the Mac from sleeping when idle while it runs
//   (IOPMAssertion, no administrator rights). A sleep with the lid closed during the recording leaves a gap, counted
//   from the gauge's drop rather than from the power.
// - No battery saver (the Lenovo driver); macOS has its own optimised charging.
// - The window hides in the menu bar (status item) instead of the notification area.
// English or French, following the macOS language (--lang en|fr to force it).
// Files: ~/Library/Application Support/BatteryMonitor (BM_DIR overrides it, for tests).
// Test options: --once (one reading, console), --dump (battery keys), --shot <dir> (draws every window into PNG files
// and quits), --icons <dir> (the app icon as an iconset), --replay <logs/battery-yyyyMMdd.csv> (feeds a day of the
// app's own log through the monitor, at its times, and prints what it shows and learns; use it with BM_DIR).
// BM_FAKE="V,I,ac,pct[,min[,W]]" replaces the battery (I in A, negative on battery; min: macOS's time to full; W: what
// the Mac itself draws on mains, the charger then gives W plus the charge).
// Updates: Details > "Check for updates every day" and "Install them automatically", both off by default (see "updates").
// Developer guide (build, install, data files, design, tests): DEVELOPMENT.md next to battery-monitor.ps1.
import AppKit
import CryptoKit
import IOKit
import IOKit.ps
import IOKit.pwr_mgt

let AppVersion = "dev"   // set by make-app.sh

// ---------------------------------------------------------------- options, files
var argv = Array(CommandLine.arguments.dropFirst())
func flag(_ n: String) -> Bool { if let i = argv.firstIndex(of: n) { argv.remove(at: i); return true }; return false }
func opt(_ n: String) -> String? { if let i = argv.firstIndex(of: n), i + 1 < argv.count { let v = argv[i + 1]; argv.removeSubrange(i...(i + 1)); return v }; return nil }
let OptOnce = flag("--once"), OptDump = flag("--dump"), OptTray = flag("--tray")
let OptShot = opt("--shot"), OptIcons = opt("--icons"), OptReplay = opt("--replay")
var lang = opt("--lang") ?? ""
let env = ProcessInfo.processInfo.environment
let fm = FileManager.default
let Dir = env["BM_DIR"] ?? (NSHomeDirectory() + "/Library/Application Support/BatteryMonitor")
func P(_ n: String) -> String { (Dir as NSString).appendingPathComponent(n) }
let CalFile = P("calibration.json"), StateFile = P("calibration-state.json"), RunFile = P("calibration-run.csv")
let HistFile = P("calibration-history.json"), ChargeFile = P("charge-state.json"), LogDir = P("logs"), AppFile = P("settings.json")
let AgentLabel = "net.batterymonitor.app"
let AgentFile = NSHomeDirectory() + "/Library/LaunchAgents/\(AgentLabel).plist"
let SampleSec = 15.0
let EstWin = 12        // samples behind the energy estimate (3 min): voltage and power are not read at the same instant
let GapSec = 120.0     // a longer gap between two samples: the Mac slept (or the app was not running)
try? fm.createDirectory(atPath: LogDir, withIntermediateDirectories: true)
func exists(_ p: String) -> Bool { fm.fileExists(atPath: p) }
func readText(_ p: String) -> String? { guard var s = try? String(contentsOfFile: p, encoding: .utf8) else { return nil }; if s.hasPrefix("\u{FEFF}") { s.removeFirst() }; return s }
func writeText(_ p: String, _ s: String) { try? s.write(toFile: p, atomically: true, encoding: .utf8) }
func appendText(_ p: String, _ s: String) { if let h = FileHandle(forWritingAtPath: p) { h.seekToEndOfFile(); h.write(s.data(using: .utf8)!); h.closeFile() } else { writeText(p, s) } }
func removeFile(_ p: String) { try? fm.removeItem(atPath: p) }
// errors.log in the data folder: date, version, text. Enough to find an error on a Mac out of reach.
func logError(_ text: String) { appendText(P("errors.log"), "\(stamp(Date(), "yyyy-MM-dd HH:mm:ss")) \(AppVersion) \(text)\n") }

// ---------------------------------------------------------------- dates, numbers
let posix = Locale(identifier: "en_US_POSIX")
var dfCache: [String: DateFormatter] = [:]
func dfmt(_ f: String) -> DateFormatter { if let d = dfCache[f] { return d }; let d = DateFormatter(); d.locale = posix; d.dateFormat = f; dfCache[f] = d; return d }
func stamp(_ d: Date, _ f: String) -> String { dfmt(f).string(from: d) }
func hhmm(_ d: Date) -> String { stamp(d, "HH:mm") }
func dayStr(_ d: Date) -> String { stamp(d, "yyyy-MM-dd") }
func parseDay(_ s: String) -> Date { dfmt("yyyy-MM-dd").date(from: s) ?? Date.distantPast }
let isoOut: ISO8601DateFormatter = { let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]; return f }()
let isoFrac: ISO8601DateFormatter = { let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f }()
func iso(_ d: Date) -> String { isoOut.string(from: d) }
func parseIso(_ s: String?) -> Date? { guard let s = s else { return nil }; return isoOut.date(from: s) ?? isoFrac.date(from: s) }
func r2(_ x: Double) -> Double { (x * 100).rounded() / 100 }
func median(_ a: [Double]) -> Double? { if a.isEmpty { return nil }; let s = a.sorted(); let n = s.count; return n % 2 == 1 ? s[(n - 1) / 2] : (s[n / 2 - 1] + s[n / 2]) / 2 }
func bootTime() -> Date { var tv = timeval(); var size = MemoryLayout<timeval>.stride; var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]; sysctl(&mib, 2, &tv, &size, nil, 0); return Date(timeIntervalSince1970: Double(tv.tv_sec)) }

// ---------------------------------------------------------------- language
// --lang, else the setting chosen under Settings (settings.json "lang"), else the macOS language.
if lang != "en" && lang != "fr", let s = readJsonDict(AppFile)?["lang"] as? String { lang = s }
if lang != "en" && lang != "fr" { lang = (Locale.preferredLanguages.first ?? "en").hasPrefix("fr") ? "fr" : "en" }
let Texts: [String: [String: String]] = [
 "en": [
  "title": "Battery monitor", "onac_charging": "On mains, charging", "onac_full": "On mains, battery full", "onac_idle": "On mains, not charging", "full_big": "Charge complete",
  "ac_at": "Time left worked out for {0:N1} W (the calibration's mean).", "ac_atn": "Time left worked out for {0:N1} W (the calibrations' mean).",
  "big_charging": "Charging", "big_idle": "Not charging", "full_in": "Full in {0}, at {1}", "full_in_os": "Full in {0}, at {1} (macOS)", "ac_nocal": "Time left on mains: available after the calibration. Time to full: macOS's until then.", "ch_unlearned": "Time to full: macOS's, until a recharge started under 10 % and run to the end teaches it.", "ch_learning": "Time to full: being learned, let the charge run to the end without unplugging.", "empty_in": "Empty in {0}, at {1}",
  "details_show": "Details ▼", "details_hide": "Hide details ▲", "ver_full": "Version {0}", "bat_rest": "battery at rest", "mac_draw": "Mac: {0:N1} W", "ac_split": "Charger {0:N0} W: it gives {1:N1} W ({2:N2} V, {3:N2} A), of which {4:N1} W for the Mac and {5:N1} W for the battery.", "ac_split0": "The charger gives {0:N1} W ({1:N2} V, {2:N2} A), of which {3:N1} W for the Mac and {4:N1} W for the battery.",
  "left": "Battery empty around {0}", "shutdown_before": "Plug the charger in before {0}", "shutdown_now": "PLUG THE CHARGER IN NOW",
  "note_cal": "Calibrated {0}, end at {1:N2} V.", "note_caln": "Calibrated {1} times, last on {0}, end at {2:N2} V.", "note_builtin": "Built-in calibration for this battery ({0}).",
  "note_cap0": "Usable capacity {0:N1} Wh.", "note_seg": " From {0} since the calibration, which gave {1:N1} Wh.", "seg_d1": "one discharge", "seg_dn": "{0} discharges", "seg_c1": "one charge", "seg_cn": "{0} charges", "seg_and": " and ",
  "h_head": "Health: {0}", "h_good": "good", "h_fair": "tired", "h_worn": "worn", "h_none": "not assessed yet (a charge run to full is needed)",
  "h_cap": "Capacity: {0:N0} % of new, {1}", "h_cap_ok": "(good shape: 80 % or more)", "h_eff": "Charge efficiency: {0:N0} %, {1}", "h_eff_ok": "(good shape: 90 % or more)",
  "h_slow": "Fast charge up to {0:N0} %, {1}", "h_slow_ok": "(good shape: 70 to 85 %)", "h_gf0": "good", "h_gf1": "fair", "h_gf2": "worn", "h_gm0": "good", "h_gm1": "fair", "h_gm2": "low",
  "h_r": "Resistance: {0:N2} ohm, followed over time", "h_cyc": "Cycles: {0}", "h_cyc_of": "Cycles: {0} of {1} planned",
  "h_evo": "Since {0}: {1}", "h_evo_cap": "capacity {0:N1} → {1:N1} Wh", "h_evo_r": "resistance {0:N2} → {1:N2} ohm", "h_evo_slow": "fast charge up to {0:N0} → {1:N0} %", "h_evo_wait": "Trend: shown after a month of measurements",
  "tray_show": "Show", "tray_quit": "Quit", "tray_hidden": "The monitor keeps running in the menu bar: click the battery icon to bring the window back.",
  "note_none": "Not calibrated: the figures come from the macOS gauge. Click Calibrate.", "note_changed": "Battery changed since the calibration: figures from the macOS gauge. Click Calibrate.",
  "note_calrun": "Calibration in progress, step {0} of 4 (its window must stay open).",
  "read_error": "Cannot read the battery", "calibrate": "Calibrate...", "cal_title": "Battery calibration",
  "btn_cancel": "Cancel calibration", "btn_close": "Close", "btn_min": "Minimise",
  "s0": "Calibrate the battery?", "btn_start": "Start the calibration",
  "s0_txt": "The calibration measures how much energy this battery really holds and the voltage at which it runs out, so that the time left is estimated right.\nIt takes several hours: a full charge, then a full discharge until macOS puts the Mac to sleep by itself, battery empty. This window must stay open the whole time (it can go behind the others).\nYou can stop it at any time: close this window. Nothing is saved and the current calibration stays as it is.",
  "s1": "Step 1 of 4: charge to full",
  "s1_txt": "Plug the charger in and leave the Mac on.\nThe step ends by itself when the battery stops charging.\nIf the Mac holds the charge at 80 % (optimised battery charging, charge limit), use the full charge option of the battery menu in the menu bar, or turn the limit off for the calibration.\nIf the charge never ends, 'Start now' goes on without waiting (a less precise calibration).",
  "btn_now": "Start now",
  "now_q": "The battery is not full (macOS says {0} %). The calibration can start anyway, but it will only measure the battery from the level it has when you unplug down to the end.\n\nWhat it changes:\nThe usable capacity is worked out from the macOS percentage at the unplug, so it is less sure.\nAbove that level the monitor cannot tell the levels apart: until the battery has come back down to it, it shows that level at most and a time left that is too short. Below it the estimate is right.\nThe charge efficiency is not learned from this calibration.\nA later calibration from a full battery corrects all this.\n\nStart now?",
  "s1_live": "Charger: {0}.  Charging: {1:N1} W.",
  "s2": "Step 2 of 4: unplug",
  "s2_txt": "Close games and heavy programs. Keep the lid and this window open: until the end the monitor keeps the Mac from going to sleep when idle.\nWhen you are ready, unplug the charger: the recording starts at once.",
  "s3": "Step 3 of 4: use the Mac until it goes to sleep by itself",
  "s3_txt": "Use the Mac normally and lightly (web, office). Do not plug the charger back in and do not close the lid.\nAt the end, battery empty, macOS puts the Mac to sleep: save your work before. Then plug the charger in and wake the Mac: the monitor finishes the calibration by itself.",
  "s3_live": "Recording for {0}.  {1:N2} V, {2:N1} W, {3:N1} Wh used so far.",
  "s3_plugged": "The charger was plugged in before the end: this calibration is incomplete.\nCancel it, or unplug again to go on.",
  "s4": "Step 4 of 4: done",
  "s5_txt": "Calibration complete: {0} on battery at {1:N1} W on average, {2:N1} Wh, end at {3:N2} V.\nNow let the Mac charge to full without unplugging it: that charge learns the charge efficiency.",
  "s5_nocut": "The discharge stopped with about {0:N1} Wh ({1:N0} %) still left: the Mac was shut down or put to sleep rather than running out of battery?\nCalibration not saved.",
  "s5_nopower": "This battery does not report its discharge power: it cannot be calibrated.",
  "s5_more1": "Combined with the earlier discharge of this battery: usable capacity {1:N1} Wh, internal resistance {2:N2} ohm.",
  "s5_more": "Combined with the {0} earlier discharges of this battery: usable capacity {1:N1} Wh, internal resistance {2:N2} ohm.",
  "s5_err": "On this discharge the estimate used until now was off by {0:N1} Wh on average ({1:N0} %), {2:N1} Wh at worst.",
  "s5_partial": "Partial calibration, started at {0:N0} % (macOS): usable capacity estimated at {1:N1} Wh.", "note_est": " Estimated (partial calibration).",
  "auto_cal": "The full discharge of {0}, {1} to {2}, counts as a calibration: {3:N1} Wh.",
  "s5_bad": "The recording is too short or the voltage hardly moved ({0}, {1:N2} V drop): calibration not saved. Start again.",
  "cancelled": "Calibration cancelled.",
  "btn_curves": "Curves...", "cur_title": "Battery curves", "cur_day": "Day {0}: voltage and power", "cur_bat": "Battery: voltage, power and current by energy stored",
  "cur_vdis": "Discharge voltage (mean)", "cur_vchg": "Charge voltage (mean)", "cur_wchg": "Charge power (mean)", "cur_achg": "Charge current (mean)", "cur_a": "Current (A)", "cur_v": "Voltage (V)", "cur_w": "Power (W)", "cur_pd": "Discharge (W)", "cur_pc": "Charge (W)",
  "cur_time": "Time", "cur_ewh": "Energy in the battery (Wh)", "cur_none": "No data",
  "cur_x_day": "The day as the app measured it: horizontally the time; vertically on the left the voltage; vertically on the right the power drawn from the battery and the charge power. No line while the machine slept or was off: nothing is known meanwhile.",
  "cur_x_bat": "Horizontally: the energy in the battery, from 0 at the cut-off to full. Vertically on the left, solid: the voltage during a discharge (black), at the mean power, and during a charge (red), at the mean current; the app reads the voltage and deduces the energy left. The gap between the two comes from the internal resistance: energy lost as heat. At the end of a charge macOS holds the voltage at its maximum and the current falls. Vertically on the right, dashed: the charge power, current times voltage. Vertically on the far right, dotted: the charge current; flat while the charger gives all it can (fast charge), it falls as the battery fills. Each curve is the mean of what the app measured. The vertical line and its dots: the battery now.",
  "cur_now": "now: {0:N1} Wh, {1:N2} V", "cur_now_ch": "now: {0:N1} Wh, {1:N2} V, {2:N1} W, {3:N2} A",
  "alarm_title": "Battery alarm", "alarm_big": "Plug the charger in", "alarm_small": "Battery empty around {0} ({1} left): the Mac will then go to sleep. Save your work.",
  "alarm_snooze": "Remind me in 5 min", "alarm_ok": "Got it",
  "set_alarm": "Alarm", "set_margin": "min before the estimated end", "set_full_sound": "Sound when the battery is full",
  "set_login": "Open at login (in the menu bar)", "login_q": "Open the monitor at each login? (it goes to the menu bar, next to the clock)", "yes": "Yes", "no": "No",
  "set_title": "Settings", "btn_settings": "Settings...", "set_lang": "Language", "lang_auto": "Automatic (macOS language)",
  "upd_check": "Check for updates every day (GitHub)", "upd_auto": "Install them automatically", "upd_now": "Check now", "upd_install": "Install v{0}",
  "upd_download": "Download v{0}", "upd_never": "Updates: not checked yet", "upd_checking": "Checking for updates...",
  "upd_latest": "Up to date: v{0} is the latest (checked {1})", "upd_avail": "Version v{0} is available",
  "upd_cal": "Version v{0} is available: it installs after the calibration", "upd_dev": "Development build: the latest release is v{0}",
  "upd_err": "Update check failed: {0}", "upd_dl": "Downloading and installing v{0}...", "upd_fail": "Update failed: {0}", "upd_done": "Updated to v{0}",
  "upd_nopkg": "no Mac package in this release", "upd_nosums": "no SHA256SUMS in this release", "upd_badsum": "the download does not match SHA256SUMS",
  "upd_badpkg": "the package is not the expected version", "upd_badjson": "unexpected answer from GitHub",
 ],
 "fr": [
  "title": "Moniteur de batterie", "onac_charging": "Sur secteur, en charge", "onac_full": "Sur secteur, batterie pleine", "onac_idle": "Sur secteur, pas en charge", "full_big": "Charge terminée",
  "ac_at": "Autonomie calculée pour {0:N1} W (moyenne de l'étalonnage).", "ac_atn": "Autonomie calculée pour {0:N1} W (moyenne des étalonnages).",
  "big_charging": "En charge", "big_idle": "Pas en charge", "full_in": "Pleine dans {0}, à {1}", "full_in_os": "Pleine dans {0}, à {1} (macOS)", "ac_nocal": "Autonomie sur secteur : disponible après l'étalonnage. Durée de charge : celle de macOS d'ici là.", "ch_unlearned": "Durée de charge : celle de macOS, jusqu'à ce qu'une recharge partie de moins de 10 % et menée jusqu'au bout l'apprenne.", "ch_learning": "Durée de charge : en cours d'apprentissage, laisse la charge aller jusqu'au bout sans débrancher.", "empty_in": "Vide dans {0}, à {1}",
  "details_show": "Détails ▼", "details_hide": "Masquer les détails ▲", "ver_full": "Version {0}", "bat_rest": "batterie au repos", "mac_draw": "Mac : {0:N1} W", "ac_split": "Chargeur {0:N0} W : il fournit {1:N1} W ({2:N2} V, {3:N2} A), dont {4:N1} W pour le Mac et {5:N1} W pour la batterie.", "ac_split0": "Le chargeur fournit {0:N1} W ({1:N2} V, {2:N2} A), dont {3:N1} W pour le Mac et {4:N1} W pour la batterie.",
  "left": "Batterie vide vers {0}", "shutdown_before": "Brancher le chargeur avant {0}", "shutdown_now": "BRANCHE LE CHARGEUR",
  "note_cal": "Étalonnée le {0}, fin à {1:N2} V.", "note_caln": "Étalonnée {1} fois, la dernière le {0}, fin à {2:N2} V.", "note_builtin": "Étalonnage fourni pour cette batterie ({0}).",
  "note_cap0": "Capacité utile {0:N1} Wh.", "note_seg": " D'après {0} depuis l'étalonnage, qui donnait {1:N1} Wh.", "seg_d1": "une décharge", "seg_dn": "{0} décharges", "seg_c1": "une charge", "seg_cn": "{0} charges", "seg_and": " et ",
  "h_head": "Santé : {0}", "h_good": "bonne", "h_fair": "fatiguée", "h_worn": "usée", "h_none": "pas encore évaluée (il faut une charge menée jusqu'au bout)",
  "h_cap": "Capacité : {0:N0} % de la neuve, {1}", "h_cap_ok": "(bon état : 80 % et plus)", "h_eff": "Rendement de charge : {0:N0} %, {1}", "h_eff_ok": "(bon état : 90 % et plus)",
  "h_slow": "Charge rapide jusqu'à {0:N0} %, {1}", "h_slow_ok": "(bon état : 70 à 85 %)", "h_gf0": "bonne", "h_gf1": "moyenne", "h_gf2": "usée", "h_gm0": "bon", "h_gm1": "moyen", "h_gm2": "faible",
  "h_r": "Résistance : {0:N2} ohm, suivie dans le temps", "h_cyc": "Cycles : {0}", "h_cyc_of": "Cycles : {0} sur {1} prévus",
  "h_evo": "Depuis le {0} : {1}", "h_evo_cap": "capacité {0:N1} → {1:N1} Wh", "h_evo_r": "résistance {0:N2} → {1:N2} ohm", "h_evo_slow": "charge rapide jusqu'à {0:N0} → {1:N0} %", "h_evo_wait": "Évolution : visible après un mois de mesures",
  "tray_show": "Afficher", "tray_quit": "Quitter", "tray_hidden": "Le moniteur continue dans la barre des menus : clique sur l'icône de batterie pour rouvrir la fenêtre.",
  "note_none": "Pas étalonné : chiffres de la jauge de macOS. Clique sur Étalonner.", "note_changed": "Batterie changée depuis l'étalonnage : chiffres de la jauge de macOS. Clique sur Étalonner.",
  "note_calrun": "Étalonnage en cours, étape {0} sur 4 (sa fenêtre doit rester ouverte).",
  "read_error": "Lecture de la batterie impossible", "calibrate": "Étalonner...", "cal_title": "Étalonnage de la batterie",
  "btn_cancel": "Annuler l'étalonnage", "btn_close": "Fermer", "btn_min": "Réduire",
  "s0": "Étalonner la batterie ?", "btn_start": "Démarrer l'étalonnage",
  "s0_txt": "L'étalonnage mesure l'énergie que cette batterie contient vraiment et la tension à laquelle elle s'épuise, pour que le temps restant soit bien estimé.\nIl prend plusieurs heures : une charge complète, puis une décharge complète jusqu'à ce que macOS mette le Mac en veille tout seul, batterie vide. Cette fenêtre doit rester ouverte tout du long (elle peut passer derrière les autres).\nTu peux l'interrompre à tout moment : ferme cette fenêtre. Rien n'est enregistré et l'étalonnage actuel reste tel quel.",
  "s1": "Étape 1 sur 4 : charger à fond",
  "s1_txt": "Branche le chargeur et laisse le Mac allumé.\nL'étape se termine toute seule quand la batterie cesse de charger.\nSi le Mac garde la charge à 80 % (recharge optimisée, limite de charge), utilise l'option de charge complète du menu de la batterie, dans la barre des menus, ou désactive la limite pendant l'étalonnage.\nSi la charge n'en finit pas, « Commencer maintenant » continue sans attendre (étalonnage moins précis).",
  "btn_now": "Commencer maintenant",
  "now_q": "La batterie n'est pas pleine (macOS indique {0} %). L'étalonnage peut commencer quand même, mais il ne mesurera la batterie que du niveau qu'elle aura au débranchement jusqu'à la fin.\n\nCe que ça change :\nLa capacité utile est déduite du pourcentage de macOS au débranchement, donc moins sûre.\nAu-dessus de ce niveau, le moniteur ne sait pas distinguer les niveaux : tant que la batterie n'y est pas redescendue, il affiche au plus ce niveau et un temps restant trop court. En dessous, l'estimation est juste.\nLe rendement de charge n'est pas appris par cet étalonnage.\nUn étalonnage plus tard, batterie pleine, corrige tout cela.\n\nCommencer maintenant ?",
  "s1_live": "Chargeur : {0}.  Charge : {1:N1} W.",
  "s2": "Étape 2 sur 4 : débrancher",
  "s2_txt": "Ferme les jeux et les programmes lourds. Laisse le capot et cette fenêtre ouverts : jusqu'à la fin, le moniteur empêche la mise en veille du Mac par inactivité.\nQuand tu es prêt, débranche le chargeur : l'enregistrement démarre aussitôt.",
  "s3": "Étape 3 sur 4 : utiliser le Mac jusqu'à ce qu'il se mette en veille tout seul",
  "s3_txt": "Utilise le Mac normalement et légèrement (web, bureautique). Ne rebranche pas le chargeur et ne ferme pas le capot.\nÀ la fin, batterie vide, macOS met le Mac en veille d'office : enregistre ton travail avant. Ensuite, branche le chargeur et réveille le Mac : le moniteur termine l'étalonnage tout seul.",
  "s3_live": "Enregistrement depuis {0}.  {1:N2} V, {2:N1} W, {3:N1} Wh consommés.",
  "s3_plugged": "Le chargeur a été rebranché avant la fin : cet étalonnage est incomplet.\nAnnule-le, ou débranche de nouveau pour continuer.",
  "s4": "Étape 4 sur 4 : terminé",
  "s5_txt": "Étalonnage terminé : {0} sur batterie à {1:N1} W en moyenne, {2:N1} Wh, fin à {3:N2} V.\nLaisse ensuite le Mac charger jusqu'au bout sans débrancher : cette recharge apprend le rendement de charge.",
  "s5_nocut": "La décharge s'est arrêtée alors qu'il restait environ {0:N1} Wh ({1:N0} %) : arrêt ou mise en veille du Mac plutôt que batterie vide ?\nÉtalonnage non enregistré.",
  "s5_nopower": "Cette batterie n'indique pas sa puissance de décharge : elle ne peut pas être étalonnée.",
  "s5_more1": "Combiné avec la décharge précédente de cette batterie : capacité utile {1:N1} Wh, résistance interne {2:N2} ohm.",
  "s5_more": "Combiné avec les {0} décharges précédentes de cette batterie : capacité utile {1:N1} Wh, résistance interne {2:N2} ohm.",
  "s5_err": "Sur cette décharge, l'estimation utilisée jusqu'ici se trompait de {0:N1} Wh en moyenne ({1:N0} %), {2:N1} Wh au pire.",
  "s5_partial": "Étalonnage partiel, commencé à {0:N0} % (macOS) : capacité utile estimée à {1:N1} Wh.", "note_est": " Estimée (étalonnage partiel).",
  "auto_cal": "La décharge complète du {0}, de {1} à {2}, compte comme un étalonnage : {3:N1} Wh.",
  "s5_bad": "Enregistrement trop court ou tension presque inchangée ({0}, {1:N2} V de baisse) : étalonnage non enregistré. Recommence.",
  "cancelled": "Étalonnage annulé.",
  "btn_curves": "Courbes...", "cur_title": "Courbes de la batterie", "cur_day": "Journée du {0} : tension et puissance", "cur_bat": "Batterie : tension, puissance et courant selon l'énergie stockée",
  "cur_vdis": "Tension en décharge (moyenne)", "cur_vchg": "Tension en charge (moyenne)", "cur_wchg": "Puissance de charge (moyenne)", "cur_achg": "Courant de charge (moyen)", "cur_a": "Courant (A)", "cur_v": "Tension (V)", "cur_w": "Puissance (W)", "cur_pd": "Décharge (W)", "cur_pc": "Charge (W)",
  "cur_time": "Heure", "cur_ewh": "Énergie dans la batterie (Wh)", "cur_none": "Pas de données",
  "cur_x_day": "La journée telle que l'app l'a mesurée : horizontalement l'heure ; verticalement à gauche la tension ; verticalement à droite la puissance prise sur la batterie et la puissance de charge. Pas de trait quand la machine dormait ou était éteinte : on ne sait rien pendant ce temps.",
  "cur_x_bat": "Horizontalement : l'énergie dans la batterie, de 0 à la coupure jusqu'à pleine. Verticalement à gauche, en trait plein : la tension pendant une décharge (noir), à la puissance moyenne, et pendant une charge (rouge), au courant moyen ; l'app lit la tension et en déduit l'énergie qui reste. L'écart entre les deux vient de la résistance interne : c'est de l'énergie perdue en chaleur. En fin de charge, macOS tient la tension à son maximum et le courant baisse. Verticalement à droite, en tirets : la puissance de charge, courant fois tension. Verticalement tout à droite, en points : le courant de charge ; constant tant que le chargeur donne tout ce qu'il peut (charge rapide), il baisse quand la batterie se remplit. Chaque courbe est la moyenne de ce que l'app a mesuré. Le trait vertical et ses points : la batterie en ce moment.",
  "cur_now": "maintenant : {0:N1} Wh, {1:N2} V", "cur_now_ch": "maintenant : {0:N1} Wh, {1:N2} V, {2:N1} W, {3:N2} A",
  "alarm_title": "Alarme batterie", "alarm_big": "Branche le chargeur", "alarm_small": "Batterie vide vers {0} (reste {1}) : le Mac se mettra alors en veille. Enregistre ton travail.",
  "alarm_snooze": "Rappelle-moi dans 5 min", "alarm_ok": "J'ai compris",
  "set_alarm": "Alarme", "set_margin": "min avant la fin estimée", "set_full_sound": "Son quand la batterie est pleine",
  "set_login": "Ouvrir à l'ouverture de session (dans la barre des menus)", "login_q": "Ouvrir le moniteur à chaque ouverture de session ? (il se met dans la barre des menus, à côté de l'horloge)", "yes": "Oui", "no": "Non",
  "set_title": "Réglages", "btn_settings": "Réglages...", "set_lang": "Langue", "lang_auto": "Automatique (langue de macOS)",
  "upd_check": "Chercher les mises à jour chaque jour (GitHub)", "upd_auto": "Les installer automatiquement", "upd_now": "Vérifier", "upd_install": "Installer v{0}",
  "upd_download": "Télécharger v{0}", "upd_never": "Mises à jour : pas encore vérifié", "upd_checking": "Recherche de mise à jour...",
  "upd_latest": "À jour : v{0} est la dernière (vérifié {1})", "upd_avail": "La version v{0} est disponible",
  "upd_cal": "La version v{0} est disponible : elle s'installera après l'étalonnage", "upd_dev": "Version de développement : la dernière publiée est v{0}",
  "upd_err": "Échec de la recherche de mise à jour : {0}", "upd_dl": "Téléchargement et installation de v{0}...", "upd_fail": "Échec de la mise à jour : {0}",
  "upd_done": "Mis à jour en v{0}", "upd_nopkg": "pas de paquet Mac dans cette version", "upd_nosums": "pas de SHA256SUMS dans cette version", "upd_badsum": "le téléchargement ne correspond pas à SHA256SUMS",
  "upd_badpkg": "le paquet n'est pas la version attendue", "upd_badjson": "réponse inattendue de GitHub",
 ],
]
var nfCache: [Int: NumberFormatter] = [:]
func num(_ x: Double, _ d: Int) -> String {
  let f: NumberFormatter
  if let c = nfCache[d] { f = c } else { f = NumberFormatter(); f.locale = Locale(identifier: lang == "fr" ? "fr_FR" : "en_US"); f.numberStyle = .decimal; f.minimumFractionDigits = d; f.maximumFractionDigits = d; nfCache[d] = f }
  return f.string(from: NSNumber(value: x)) ?? String(x)
}
func dbl(_ a: Any) -> Double { if let d = a as? Double { return d }; if let i = a as? Int { return Double(i) }; return Double("\(a)") ?? 0 }
// Placeholders as in the Windows texts: {0}, {1:N2} (number with 2 decimals, in the language's own format).
func format(_ s: String, _ args: [Any]) -> String {
  var out = ""; var i = s.startIndex
  while i < s.endIndex {
    if s[i] == "{", let close = s[i...].firstIndex(of: "}") {
      let parts = s[s.index(after: i)..<close].split(separator: ":", maxSplits: 1)
      if let p0 = parts.first, let k = Int(p0), k < args.count {
        let isNum = parts.count == 2 && parts[1].hasPrefix("N")
        if isNum, let d = Int(parts[1].dropFirst()) { out += num(dbl(args[k]), d) } else { out += "\(args[k])" }
        i = s.index(after: close)
        // A number and its unit stay on the same line: the space after a number does not break.
        if isNum && i < s.endIndex && s[i] == " " { out += "\u{00A0}"; i = s.index(after: i) }
        continue
      }
    }
    out.append(s[i]); i = s.index(after: i)
  }
  return out
}
func L(_ k: String, _ args: Any...) -> String { let s = Texts[lang]?[k] ?? Texts["en"]?[k] ?? k; return args.isEmpty ? s : format(s, args) }
func Fmt(_ m: Double) -> String { m >= 60 ? "\(Int((m / 60).rounded(.down))) h " + String(format: "%02ld", Int(m.truncatingRemainder(dividingBy: 60))) : "\(Int(m)) min" }

// ---------------------------------------------------------------- battery
// One reading of the IOKit battery. Voltage in mV, current in mA (negative while discharging), capacities in mAh: the
// energies are mAh x the pack's nominal voltage (3.8 V a cell, the cells counted from their voltages). toFull: macOS's
// own time to full in minutes while charging (AvgTimeToFull; 65535 while it has none). On mains, from PowerTelemetryData:
// inW / inV / inA what the Mac draws from the charger (SystemPowerIn, SystemVoltageIn, SystemCurrentIn); adapterW the
// charger's rating (AdapterDetails.Watts). cycles: the battery's charge cycles (CycleCount), cyclesMax the cycles it was
// designed for (DesignCycleCount9C), when it gives them.
struct Bat { var V: Double; var I: Double; var ac: Bool; var full: Bool; var pct: Double; var remWh: Double; var fullWh: Double; var designWh: Double; var id: String; var endTime: Date?; var toFull: Double?
  var inW: Double? = nil; var inV: Double? = nil; var inA: Double? = nil; var adapterW: Double? = nil; var cycles: Double? = nil; var cyclesMax: Double? = nil }
func batProps() -> [String: Any]? {
  let svc = IOServiceGetMatchingService(0, IOServiceMatching("AppleSmartBattery"))
  if svc == 0 { return nil }
  defer { IOObjectRelease(svc) }
  var props: Unmanaged<CFMutableDictionary>?
  guard IORegistryEntryCreateCFProperties(svc, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS, let d = props?.takeRetainedValue() as? [String: Any] else { return nil }
  return d
}
func nk(_ d: [String: Any], _ k: String) -> Double? { (d[k] as? NSNumber).map { Double($0.int64Value) } }
// --replay: the sample being replayed and its time.
var replayBat: Bat? = nil, replayClock: Date? = nil
func now() -> Date { replayClock ?? Date() }
func readBat() -> Bat? {
  if let b = replayBat { return b }
  if let f = env["BM_FAKE"] {
    let a = f.split(separator: ",").map { Double($0.trimmingCharacters(in: .whitespaces)) ?? 0 }; if a.count < 4 { return nil }
    var b = Bat(V: a[0], I: a[1], ac: a[2] != 0, full: a[2] != 0 && a[3] >= 100 && a[1] <= 0, pct: a[3], remWh: 41.7 * a[3] / 100, fullWh: 41.7, designWh: 49.9, id: "FAKE", endTime: nil,
                toFull: a.count > 4 && a[4] > 0 ? a[4] : nil)
    if a.count > 5 && b.ac { b.inW = a[5] + max(0, a[0] * a[1]); b.inV = 20; b.inA = b.inW! / 20; b.adapterW = 45 }
    b.cycles = 276; b.cyclesMax = 1000
    return b
  }
  guard let d = batProps(), let mv = nk(d, "Voltage"), mv > 0 else { return nil }
  let V = mv / 1000, I = (nk(d, "Amperage") ?? 0) / 1000
  var cells = ((d["BatteryData"] as? [String: Any])?["CellVoltage"] as? [Any])?.count ?? (d["CellVoltage"] as? [Any])?.count ?? 0
  if cells == 0 { cells = V >= 13.2 ? 4 : V >= 8.8 ? 3 : V >= 4.4 ? 2 : 1 }
  let nom = 3.8 * Double(cells)
  let cur = nk(d, "CurrentCapacity") ?? 0, mx = nk(d, "MaxCapacity") ?? 0   // Apple silicon: percent; older Intel: mAh
  let rawCur = nk(d, "AppleRawCurrentCapacity") ?? (mx > 100 ? cur : 0)
  let rawMax = nk(d, "AppleRawMaxCapacity") ?? (mx > 100 ? mx : (nk(d, "NominalChargeCapacity") ?? 0))
  var end: Date? = nil
  if let sr = d["BatteryShutdownReason"] as? [String: Any], let ts = nk(sr, "ShutDownTimestamp"), ts > 1_000_000_000 { end = Date(timeIntervalSince1970: ts) }
  let ttf = nk(d, "AvgTimeToFull") ?? 0
  let id = ((d["Serial"] as? String) ?? (d["BatterySerialNumber"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
  var b = Bat(V: V, I: I, ac: (d["ExternalConnected"] as? Bool) ?? false, full: (d["FullyCharged"] as? Bool) ?? false, pct: mx > 0 ? min(100, 100 * cur / mx) : -1,
              remWh: rawCur * nom / 1000, fullWh: rawMax * nom / 1000, designWh: (nk(d, "DesignCapacity") ?? 0) * nom / 1000, id: id, endTime: end,
              toFull: ttf > 0 && ttf < 65535 ? ttf : nil)
  // What the Mac draws from the charger (Apple silicon; older Macs have no PowerTelemetryData). Kept only when it makes sense.
  if b.ac, let t = d["PowerTelemetryData"] as? [String: Any], let pw = nk(t, "SystemPowerIn"), let pv = nk(t, "SystemVoltageIn"), pw > 0, pw < 300_000, pv > 0, pv < 60_000 {
    b.inW = pw / 1000; b.inV = pv / 1000; let pa = nk(t, "SystemCurrentIn") ?? 0; b.inA = pa > 0 && pa < 10_000 ? pa / 1000 : b.inW! / b.inV!
  }
  if b.ac, let ad = d["AdapterDetails"] as? [String: Any], let w = nk(ad, "Watts"), w > 0, w < 1000 { b.adapterW = w }
  if let n = nk(d, "CycleCount"), n > 0, n < 100_000 { b.cycles = n; if let m = nk(d, "DesignCycleCount9C"), m > 0, m < 100_000 { b.cyclesMax = m } }
  return b
}
struct Sample { var T: Date; var V: Double; var Pd: Double; var Pc: Double; var Ac: Bool; var Dis: Bool; var Rem: Double; var Pct: Double; var Full: Bool }
var lastBat: Bat? = nil
// Charge rates over 150 W are glitches (Windows saw them right after plugging in): read as 0.
func readBattery() -> Sample? {
  guard let b = readBat() else { return nil }; lastBat = b
  var pd = b.I < 0 ? -b.I * b.V : 0.0, pc = b.I > 0 ? b.I * b.V : 0.0
  if pd > 150 { pd = 0 }; if pc > 150 { pc = 0 }
  return Sample(T: now(), V: b.V, Pd: pd, Pc: pc, Ac: b.ac, Dis: !b.ac, Rem: b.remWh, Pct: b.pct, Full: b.full)
}
func batteryPct() -> Double { lastBat?.pct ?? readBat()?.pct ?? -1 }
func batteryId() -> String { lastBat?.id ?? readBat()?.id ?? "" }

// ---------------------------------------------------------------- calibration (same file format as Windows)
struct Cal: Codable {
  var battery: String; var date: String; var minutes: Double; var energy_Wh: Double; var mean_W: Double; var cutoff_V: Double
  var r_ohm: Double?; var r_steps: Double?; var runs: Double?; var curve: [[Double]]
  var full_V: Double?; var charge_eff: Double?; var charge_W: [Double]?; var charge_A: [Double]?; var charge_V: [Double]?; var top: Bool?; var e_ref: Double?; var start: String?; var partial: Bool?; var start_pct: Double?; var cap_est: Bool?
  // Set only on the calibration in use, never saved: the capacity before the discharges and charges since the calibration
  // moved it, and how many of each.
  var seg_base: Double?; var seg_n: Double?; var seg_nc: Double?
}
func decodeCal(_ s: String?) -> Cal? { guard let s = s, let d = s.data(using: .utf8) else { return nil }; return try? JSONDecoder().decode(Cal.self, from: d) }
func encodeJson<T: Encodable>(_ v: T) -> String { let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]; return (try? String(data: e.encode(v), encoding: .utf8) ?? "") ?? "" }
func loadHistory() -> [Cal] { guard let s = readText(HistFile), let d = s.data(using: .utf8) else { return [] }; return (try? JSONDecoder().decode([Cal].self, from: d)) ?? [] }
func saveHistory(_ h: [Cal]) { writeText(HistFile, encodeJson(h)) }
var calOther = false
var calSource = ""
// Only a calibration of the battery in the Mac is used: calibration.json, else the earlier discharges of this battery in
// the history (a battery put back in), else the built-in file if it was made for it. In use: that calibration (calRaw)
// adjusted by what the discharges since taught (applySegs).
var calRaw: Cal? = nil
func loadCalibration() -> Cal? { calRaw = loadCalibrationRaw(); let c = calRaw.map(applySegs); healthStr = healthText(c); return c }
func loadCalibrationRaw() -> Cal? {
  let id = batteryId(); calOther = false
  if let c = decodeCal(readText(CalFile)) { if c.battery == id { calSource = CalFile; return c }; calOther = true }
  let runs = loadHistory().filter { $0.battery == id }
  if !runs.isEmpty { calOther = false; calSource = CalFile; return combineRuns(runs) }
  if let res = Bundle.main.resourcePath, let c = decodeCal(readText(res + "/default-calibration.json")), c.battery == id { calSource = res + "/default-calibration.json"; return c }
  return nil
}
struct RunPt { var T: Date; var V: Double; var Pd: Double; var Rem: Double; var Pct: Double }
// Energy given since the first point. A gap (the Mac slept with the lid closed, or the charger was plugged in a while)
// counts the gauge's change, not the power: its drop, or less when the charger put energy back meanwhile.
func cumEnergy(_ p: [RunPt]) -> [Double] {
  var E = [Double](repeating: 0, count: p.count); if p.count < 2 { return E }
  for i in 1..<p.count { let dt = p[i].T.timeIntervalSince(p[i - 1].T)
    E[i] = E[i - 1] + (dt > GapSec ? (p[i - 1].Rem > 0 && p[i].Rem > 0 ? p[i - 1].Rem - p[i].Rem : 0) : dt / 3600 * max(0, p[i - 1].Pd)) }
  return E
}
// Energy over the samples close in time only (no gap): with activeMinutes, the mean power while the Mac was awake.
func activeEnergy(_ p: [RunPt]) -> Double { var e = 0.0; if p.count < 2 { return 0 }; for i in 1..<p.count { let dt = p[i].T.timeIntervalSince(p[i - 1].T); if dt <= GapSec { e += dt / 3600 * max(0, p[i - 1].Pd) } }; return e }
func activeMinutes(_ p: [RunPt]) -> Double { var m = 0.0; if p.count < 2 { return 0 }; for i in 1..<p.count { let dt = p[i].T.timeIntervalSince(p[i - 1].T); if dt <= GapSec { m += dt / 60 } }; return m }
func buildCurve(_ pts0: [RunPt]) -> Cal {
  // Readings taken before the gauge saw the discharge (under 1 W just after unplugging) still show the resting voltage.
  var pts = pts0; var k0 = 0; while k0 < pts.count - 1 && pts[k0].Pd < 1 { k0 += 1 }; if k0 > 0 { pts = Array(pts[k0...]) }
  let E = cumEnergy(pts); let tot = E[pts.count - 1]; let t0 = pts[0].T
  let mins = activeMinutes(pts), pm = mins > 0 ? activeEnergy(pts) / (mins / 60) : 0
  // Internal resistance: voltage change over current change across the record's load steps.
  var rs: [Double] = []
  if pts.count > 1 { for i in 1..<pts.count { let di = pts[i].Pd / pts[i].V - pts[i - 1].Pd / pts[i - 1].V; if abs(pts[i].Pd - pts[i - 1].Pd) > 3 && abs(di) > 0.2 { rs.append(-(pts[i].V - pts[i - 1].V) / di) } } }
  let ro = rs.count >= 4 ? r2(max(0.1, min(0.8, median(rs)!))) : 0.5
  // Each reading moved to the record's mean power, as veq does for the estimate: under a heavy load the voltage sags, and
  // a raw reading would put a low voltage where much energy is still left (the curve then kept flat steps).
  let vq = pts.map { $0.V + max(-0.8, min(0.8, ro * ($0.Pd - pm) / $0.V)) }
  let skip = pts.indices.filter { pts[$0].T.timeIntervalSince(t0) >= 8 * 60 }
  var pairs: [(V: Double, E: Double)] = []
  for i in skip { let lo = max(skip[0], i - 5), hi = min(pts.count - 1, i + 5); pairs.append((median(Array(vq[lo...hi]))!, tot - E[i])) }
  var curve: [[Double]] = []
  if let vmax = pairs.map({ $0.V }).max(), let vmin = pairs.map({ $0.V }).min() {
    var v = (vmax * 20).rounded(.down) / 20
    while v >= vmin - 0.001 { let b = pairs.filter { abs($0.V - v) <= 0.03 }.map { $0.E }; if let m = median(b) { curve.append([r2(v), r2(m)]) }; v -= 0.05 }
  }
  if curve.count >= 2 { for k in stride(from: curve.count - 2, through: 0, by: -1) where curve[k][1] < curve[k + 1][1] { curve[k][1] = curve[k + 1][1] } }
  let vfull = r2(pts.prefix(3).map { $0.V }.max()!)
  if curve.isEmpty || vfull > curve[0][0] { curve.insert([vfull, r2(tot)], at: 0) }
  curve.append([r2(pts[pts.count - 1].V), 0])
  return Cal(battery: batteryId(), date: dayStr(t0), minutes: mins.rounded(), energy_Wh: r2(tot), mean_W: r2(pm), cutoff_V: r2(pts[pts.count - 1].V),
             r_ohm: ro, r_steps: Double(rs.count), runs: nil, curve: curve)
}
func energyLeft(_ cal: Cal, _ v: Double) -> Double {
  let c = cal.curve; if c.isEmpty { return 0 }
  if v >= c[0][0] { return c[0][1] }
  for i in 0..<(c.count - 1) { let a = c[i], b = c[i + 1]; if v <= a[0] && v >= b[0] { if a[0] == b[0] { return b[1] }; return b[1] + (a[1] - b[1]) * (v - b[0]) / (a[0] - b[0]) } }
  return 0
}
// The curve holds the voltage at the calibration's mean power; at another power the battery reads lower (more current)
// or higher, by r_ohm x the current difference. Moving the reading back to the mean power keeps the energy left steady.
func veq(_ cal: Cal, _ vs: Double, _ pw: Double) -> Double { let ro = cal.r_ohm ?? 0.5; return vs + max(-0.8, min(0.8, (ro == 0 ? 0.5 : ro) * (pw - cal.mean_W) / vs)) }
func runError(_ cal: Cal, _ pts: [RunPt]) -> (mean: Double, max: Double)? {
  let E = cumEnergy(pts); let tot = E[pts.count - 1]; var sum = 0.0, mx = 0.0, k = 0
  if pts.count < EstWin { return nil }
  for i in (EstWin - 1)..<pts.count {
    if pts[i].T.timeIntervalSince(pts[0].T) < 8 * 60 { continue }
    let win = pts[(i - EstWin + 1)...i]; let d = abs(energyLeft(cal, veq(cal, median(win.map { $0.V })!, median(win.map { $0.Pd })!)) - (tot - E[i]))
    sum += d; mx = max(mx, d); k += 1
  }
  return k == 0 ? nil : (sum / Double(k), mx)
}
// One calibration from all the recorded discharges of a battery. Weights halve every 60 days before the latest one.
// Each discharge's curve is first moved to the common mean power (with the pooled internal resistance), then the energy
// left is averaged as a share of each discharge's own total and scaled to the weighted usable capacity. A partial run
// counts for the capacity only when no full run exists, and not for the curve above its own top. A top run (a discharge
// that started full and stopped before the end, learnTopRuns) counts at half weight for the curve's shape above its
// lowest voltage, as a share of the capacity it was measured against (e_ref), and never for the capacity, the cut-off,
// the date or the number of calibrations.
func runCap(_ r: Cal) -> Double { if r.partial != true { return r.energy_Wh }; if let sp = r.start_pct, sp > 5 { return r.energy_Wh * 100 / sp }; return r.energy_Wh }
func combineRuns(_ runs0: [Cal]) -> Cal {
  let runs = runs0.sorted { parseDay($0.date) < parseDay($1.date) }; let n = runs.count
  let cals = runs.filter { $0.top != true }; var last = cals.last ?? runs[n - 1]; last.runs = nil; last.cap_est = nil
  last.top = nil; last.e_ref = nil; last.start = nil
  if n == 1 { last.runs = 1; if last.partial == true { last.energy_Wh = r2(runCap(last)); last.cap_est = true }; return last }
  let nfull = cals.filter { $0.partial != true }.count
  let d0 = runs.map { parseDay($0.date) }.max()!
  let w = runs.map { pow(0.5, d0.timeIntervalSince(parseDay($0.date)) / 86400 / 60) * ($0.top == true ? 0.5 : 1) }; let sw = w.reduce(0, +)
  var E = 0.0, ew = 0.0, Pm = 0.0, cut = 0.0, cutw = 0.0, rn = 0.0, rd = 0.0, fv = 0.0, fw = 0.0, ce = 0.0, cw = 0.0, steps = 0.0
  for i in 0..<n { let r = runs[i]
    if r.top != true { if nfull == 0 || r.partial != true { E += w[i] * runCap(r); ew += w[i] }; cut += w[i] * r.cutoff_V; cutw += w[i] }
    Pm += w[i] * r.mean_W
    if let ro = r.r_ohm, let st = r.r_steps, ro != 0, st != 0 { rn += w[i] * st * ro; rd += w[i] * st; steps += st }
    if let f = r.full_V, f != 0 { fv += w[i] * f; fw += w[i] }
    if let c = r.charge_eff, c != 0 { ce += w[i] * c; cw += w[i] } }
  E /= ew; Pm /= sw; cut /= cutw; let ro = rd > 0 ? rn / rd : 0.5
  let vtop = runs.map { $0.curve[0][0] - ro * (Pm - $0.mean_W) / $0.curve[0][0] }.max()!
  func share(_ v: Double) -> Double? {
    var f = 0.0, sw2 = 0.0
    for i in 0..<n { let r = runs[i]; let vr = v + ro * (Pm - r.mean_W) / v; if r.partial == true && vr > r.curve[0][0] + 0.01 { continue }
      if r.top == true { if vr < r.curve[r.curve.count - 1][0] { continue }; f += w[i] * energyLeft(r, vr) / (r.e_ref ?? E); sw2 += w[i]; continue }
      f += w[i] * energyLeft(r, vr) / runCap(r); sw2 += w[i] }
    return sw2 > 0 ? f / sw2 : nil
  }
  var curve: [[Double]] = [[r2(vtop), r2(E * min(1.0, share(vtop) ?? 1.0))]]
  var v = (vtop * 20).rounded(.down) / 20
  while v > cut + 0.001 { if v < r2(vtop), let f = share(v) { curve.append([r2(v), r2(E * f)]) }; v -= 0.05 }
  curve.append([r2(cut), 0])
  for k in stride(from: curve.count - 2, through: 0, by: -1) where curve[k][1] < curve[k + 1][1] { curve[k][1] = curve[k + 1][1] }
  var c = Cal(battery: last.battery, date: last.date, minutes: last.minutes, energy_Wh: r2(E), mean_W: r2(Pm), cutoff_V: r2(cut), r_ohm: r2(ro), r_steps: steps, runs: Double(cals.count), curve: curve)
  if nfull == 0 { c.cap_est = true }; if fw > 0 { c.full_V = r2(fv / fw) }; if cw > 0 { c.charge_eff = r2(ce / cw) }
  // Charge power and current: each step, the mean of the charges that measured it, weighted as the discharges.
  c.charge_W = meanProfile(runs.indices.compactMap { i in runs[i].charge_W.flatMap { $0.isEmpty ? nil : ($0, w[i]) } })
  c.charge_A = meanProfile(runs.indices.compactMap { i in runs[i].charge_A.flatMap { $0.isEmpty ? nil : ($0, w[i]) } })
  c.charge_V = meanProfile(runs.indices.compactMap { i in runs[i].charge_V.flatMap { $0.isEmpty ? nil : ($0, w[i]) } })
  return c
}
// Profiles of several charges (steps of the share of the usable capacity) as one: each step, the weighted mean of the
// values the charges measured there; a step only seen at the charger's limit stays -1, a step never seen -2.
func meanProfile(_ ps: [([Double], Double)]) -> [Double]? {
  guard let n = ps.first?.0.count else { return nil }; if !ps.allSatisfy({ $0.0.count == n }) { return ps.last!.0 }
  return (0..<n).map { k in
    var sum = 0.0, sw = 0.0, lim = false
    for (p, w) in ps { if p[k] >= 0 { sum += w * p[k]; sw += w } else if p[k] > -1.5 { lim = true } }
    return sw > 0 ? r2(sum / sw) : lim ? -1 : -2 }
}
// Charge profile: the charge power along the share of the usable capacity, 40 steps of 2.5 %, the median of each step.
// The charge went from share x0 to x1 (0 to 1: from empty after a calibration's end, to full); each point sits at x0 plus
// its share of the energy put in. Steps outside x0..x1: -2, not seen. While the power stays within 5 % of the charge's
// highest, the charger sets it, not the battery: -1, the power of the moment. A gap of 15 min or more with the battery charging on both sides
// (Mac asleep on the charger) hides energy put in: no profile. Points: T, Pc (W), on mains.
func chargeProfile(_ pts: [(T: Date, Pc: Double)], _ x0: Double = 0, _ x1: Double = 1) -> [Double]? {
  let n = 40; var e = 0.0; var xs: [(Double, Double)] = []
  for i in 0..<pts.count {
    if i > 0 { let h = pts[i].T.timeIntervalSince(pts[i - 1].T) / 3600
      if h >= 0.25 && pts[i - 1].Pc >= 0.3 && pts[i].Pc >= 0.3 { return nil }
      if h > 0 && h < 0.25 { e += h * pts[i - 1].Pc } }
    if pts[i].Pc >= 0.3 { xs.append((e, pts[i].Pc)) } }
  if xs.count < 20 || e < 5 || x1 - x0 < 0.05 { return nil }
  let k0 = min(n - 1, Int((Double(n) * x0).rounded(.down))), k1 = max(k0, min(n - 1, Int((Double(n) * x1).rounded(.up)) - 1))
  var b: [Int: [Double]] = [:]
  for x in xs { let k = min(k1, max(k0, Int((Double(n) * (x0 + (x1 - x0) * x.0 / e)).rounded(.down)))); b[k, default: []].append(x.1) }
  var p = (0..<n).map { b[$0].flatMap { median($0) } ?? -1 }
  let known = (k0...k1).filter { p[$0] >= 0 }
  for k in k0...k1 where p[k] < 0 {
    let lo = known.last { $0 < k }, hi = known.first { $0 > k }
    if let lo = lo, let hi = hi { p[k] = p[lo] + (p[hi] - p[lo]) * Double(k - lo) / Double(hi - lo) } else if let hi = hi { p[k] = p[hi] } else if let lo = lo { p[k] = p[lo] } }
  guard let mx = (k0...k1).map({ p[$0] }).max(), mx > 0, let km = (k0...k1).first(where: { p[$0] == mx }) else { return nil }
  var prev = mx; var out = [Double](repeating: -2, count: n)
  for k in k0...k1 { if k <= km || p[k] >= 0.95 * mx { out[k] = -1; continue }; prev = min(prev, p[k]); out[k] = r2(prev) }
  return out
}
// Charge current and voltage along the share of the usable capacity, 40 steps, the median of each step, over the whole
// charge: the start too, where the charger gives all its current (flat), then the fall as the battery fills. Same
// placing and gap rule as chargeProfile; steps without a sample between two seen ones from their neighbours, outside
// x0..x1: -2. Points: the log's samples (a sample on battery charges nothing). The voltage is read under the charge
// current of the moment; the mean of several charges is then the voltage at their mean current (V is linear in I).
func chargeCurrent(_ pts: [LogS], _ x0: Double = 0, _ x1: Double = 1) -> [Double]? { chargeSteps(pts, x0, x1) { pc, v in pc / v } }
func chargeVoltage(_ pts: [LogS], _ x0: Double = 0, _ x1: Double = 1) -> [Double]? { chargeSteps(pts, x0, x1) { _, v in v } }
func chargeSteps(_ pts: [LogS], _ x0: Double, _ x1: Double, _ value: (Double, Double) -> Double) -> [Double]? {
  let n = 40; var e = 0.0; var xs: [(Double, Double)] = []
  func pc(_ i: Int) -> Double { pts[i].Ac && pts[i].Pc <= 150 ? pts[i].Pc : 0 }
  for i in 0..<pts.count {
    if i > 0 { let h = pts[i].T.timeIntervalSince(pts[i - 1].T) / 3600
      if h >= 0.25 && pc(i - 1) >= 0.3 && pc(i) >= 0.3 { return nil }
      if h > 0 && h < 0.25 { e += h * pc(i - 1) } }
    if pc(i) >= 0.3 && pts[i].V > 5 { xs.append((e, value(pc(i), pts[i].V))) } }
  if xs.count < 20 || e < 5 || x1 - x0 < 0.05 { return nil }
  let k0 = min(n - 1, Int((Double(n) * x0).rounded(.down))), k1 = max(k0, min(n - 1, Int((Double(n) * x1).rounded(.up)) - 1))
  var b: [Int: [Double]] = [:]
  for x in xs { let k = min(k1, max(k0, Int((Double(n) * (x0 + (x1 - x0) * x.0 / e)).rounded(.down)))); b[k, default: []].append(x.1) }
  var out = (0..<n).map { b[$0].flatMap { median($0) }.map { r2($0) } ?? -2 }
  let known = (k0...k1).filter { out[$0] >= 0 }; if known.isEmpty { return nil }
  for k in known[0]...known[known.count - 1] where out[k] < 0 {
    let lo = known.last { $0 < k }!, hi = known.first { $0 > k }!; out[k] = r2(out[lo] + (out[hi] - out[lo]) * Double(k - lo) / Double(hi - lo)) }
  return out
}
// A newer current (or voltage) profile into the one a calibration already holds: each step the newer charge saw moves
// the older value a third of the way to the new one (a running mean over that calibration's charges, newest first).
func mergeCurrent(_ old: [Double]?, _ new: [Double]) -> [Double] {
  guard var o = old, o.count == new.count else { return new }
  for k in 0..<new.count where new[k] >= 0 { o[k] = o[k] >= 0 ? r2(o[k] + (new[k] - o[k]) / 3) : new[k] }; return o
}
// A newer power profile into the one a calibration already holds: a power the newer charge learned moves the older
// step a third of the way to it (a running mean, newest first), or fills it if it had none; a step the newer charge saw
// at the charger's limit (-1) fills only a step never seen (-2), unless the newer charge ran to full (it then marks
// every step it saw so: a charge stopped early, efficiency unknown, may have put its powers a step or two low).
func mergeProfile(_ old: [Double]?, _ new: [Double], _ full: Bool = false) -> [Double] {
  guard var o = old, o.count == new.count else { return new }
  for k in 0..<new.count {
    if new[k] >= 0 { o[k] = o[k] >= 0 ? r2(o[k] + (new[k] - o[k]) / 3) : new[k] }
    else if new[k] > -1.5 && (full || o[k] < -1.5) { o[k] = new[k] } }
  return o
}
// Does the profile reach the target share (within 5 %)? Steps under the charges seen run at the power of the moment (the
// start of a charge is the charger's), steps above them are unknown: no time to full from it then.
func profileReaches(_ prof: [Double], _ target: Double) -> Bool {
  guard let top = prof.lastIndex(where: { $0 > -1.5 }) else { return false }
  return Double(top + 1) / Double(prof.count) >= target - 0.05
}
// The app's own log lines (time, V, discharge W, charge W, on mains) between two times.
func logSamples(_ since: Date, _ until: Date) -> [(T: Date, V: Double, Pd: Double, Pc: Double, Ac: Bool)] {
  var pts: [(T: Date, V: Double, Pd: Double, Pc: Double, Ac: Bool)] = []; let cal = Calendar.current; let df = dfmt("yyyy-MM-dd HH:mm:ss")
  var d = cal.startOfDay(for: since)
  while d <= until {
    if let text = readText(LogDir + "/battery-" + stamp(d, "yyyyMMdd") + ".csv") {
      for line in text.split(separator: "\n").dropFirst() { let a = line.split(separator: ",", omittingEmptySubsequences: false); if a.count != 5 { continue }
        guard let t = df.date(from: dayStr(d) + " " + a[0]) else { continue }; if t < since || t > until { continue }
        pts.append((t, Double(a[1]) ?? 0, Double(a[2]) ?? 0, Double(a[3]) ?? 0, a[4] == "1")) } }
    d = cal.date(byAdding: .day, value: 1, to: d)!
  }
  return pts
}
// The charge power from the log between two times: T, Pc, 0 on battery.
func logPoints(_ since: Date, _ until: Date) -> [(T: Date, Pc: Double)] {
  logSamples(since, until).compactMap { s in let pc = s.Ac ? s.Pc : 0; return pc > 150 ? nil : (s.T, pc) }
}

// ---------------------------------------------------------------- learning from every discharge
// Every stay on battery, run to the battery's end or not (a cancelled calibration too), teaches two things: the internal
// resistance, from its load steps (voltage change over current change), and, with a calibration of this battery, how
// much energy the battery gave between two voltages against what the calibration expected (k: 0.95 = 5 % less, the
// battery wears). A new calibration measures the capacity itself: the k learned before it are dropped, the resistances kept.
let SegFile = P("discharge-learning.json")
// A charge run to full is kept here too (src "charge"): its k and w (a second check of the wear), x where it slowed down.
struct Seg: Codable { var battery: String; var start: String; var end: String; var k: Double?; var w: Double?; var r: Double?; var rn: Double; var p: Double?
  var src: String? = nil; var x: Double? = nil }
func loadSegs() -> [Seg] { guard let s = readText(SegFile), let d = s.data(using: .utf8) else { return [] }; return (try? JSONDecoder().decode([Seg].self, from: d)) ?? [] }
func saveSegs(_ a: [Seg]) { writeText(SegFile, encodeJson(Array(a.suffix(300)))) }
var calDoneAt: Date? = nil   // the end of the last calibration finished: the stays it measured teach nothing more
// The calibration runs kept (calibration-run-yyyyMMdd-HHmm.csv, from their first point): a stay that holds one's start was
// that run, already learned as a calibration. Runs that did not reach the battery's end (-not-cut) are not among them.
func runStarts() -> [Date] {
  let df = dfmt("yyyyMMdd-HHmm")
  return ((try? fm.contentsOfDirectory(atPath: Dir)) ?? []).compactMap { f in
    guard f.hasPrefix("calibration-run-"), f.hasSuffix(".csv"), !f.hasSuffix("-not-cut.csv") else { return nil }
    return df.date(from: String(f.dropFirst(16).prefix(13))) } }
// The stays on battery between two times that ended (a mains sample after them); since nil: the last one only.
func learnDischarges(_ since: Date?, _ until: Date) {
  let id = batteryId(); if id.isEmpty { return }
  // Each stay with the minutes its voltage needs to settle: 30 when it starts within 10 minutes of a charge (the
  // voltage stays high a while after the charge current), else 8.
  var stays: [([RunPt], Double)] = [], cur: [RunPt] = [], lastCharge: Date? = nil, settle = 8.0
  for s in logSamples(since ?? until.addingTimeInterval(-2 * 86400), until) {
    if s.Ac { if !cur.isEmpty { stays.append((cur, settle)); cur = [] }; if s.Pc >= 0.3 { lastCharge = s.T } }
    else { if cur.isEmpty { settle = lastCharge.map { s.T.timeIntervalSince($0) <= 600 } == true ? 30 : 8 }; cur.append(RunPt(T: s.T, V: s.V, Pd: s.Pd, Rem: 0, Pct: -1)) } }
  if since == nil, let l = stays.last { stays = [l] }
  var segs = loadSegs(), added = false; let runs = runStarts()
  for (st, settle) in stays {
    if let d = calDoneAt, st[0].T <= d { continue }
    if runs.contains(where: { $0 >= st[0].T.addingTimeInterval(-900) && $0 <= st[st.count - 1].T }) { continue }
    let end = iso(st[st.count - 1].T); if segs.contains(where: { $0.battery == id && $0.end == end }) { continue }
    if let g = learnStay(st, id, settle) { segs.append(g); added = true } }
  if added { saveSegs(segs); cal = loadCalibration(); showNote() }
}
func learnStay(_ pts: [RunPt], _ id: String, _ settle: Double = 8) -> Seg? {
  if pts.count < 40 { return nil }
  // The resistance as a calibration measures it: the load steps between two samples close in time.
  var rs: [Double] = []
  for i in 1..<pts.count where pts[i].T.timeIntervalSince(pts[i - 1].T) <= GapSec && pts[i].V > 0 && pts[i - 1].V > 0 {
    let di = pts[i].Pd / pts[i].V - pts[i - 1].Pd / pts[i - 1].V
    if abs(pts[i].Pd - pts[i - 1].Pd) > 3 && abs(di) > 0.2 { rs.append(-(pts[i].V - pts[i - 1].V) / di) } }
  let r = rs.count >= 4 ? r2(max(0.1, min(0.8, median(rs)!))) : nil
  // The energy against the calibration, over each stretch without a gap (asleep: the energy meanwhile is unknown), once
  // the voltage settled (the stay's first stretch: settle minutes; after a sleep: 8) and below the curve's flat top. Only
  // near the calibration's mean power (0.4 to 2.5 times): far above it the battery gives less and its voltage sags more
  // than the resistance says.
  var k: Double? = nil, w: Double? = nil, pm: Double? = nil
  if var c = calRaw, c.battery == id, c.energy_Wh > 0, !c.curve.isEmpty {
    if let r = r { c.r_ohm = r }   // the readings moved to the curve's power with the resistance this stay measured
    let top = c.curve[0][1]; var dCal = 0.0, dMeas = 0.0, hrs = 0.0, a = 0
    func left(_ i: Int, _ a: Int) -> Double? {
      if i - EstWin + 1 < a { return nil }; let win = pts[(i - EstWin + 1)...i]
      return energyLeft(c, veq(c, median(win.map { $0.V })!, median(win.map { $0.Pd })!)) }
    while a < pts.count {
      var b = a; while b + 1 < pts.count && pts[b + 1].T.timeIntervalSince(pts[b].T) <= GapSec { b += 1 }
      if pts[b].T.timeIntervalSince(pts[a].T) >= 20 * 60 {
        let wait = (a == 0 ? settle : 8) * 60
        var i0 = a; while i0 < b && (pts[i0].T.timeIntervalSince(pts[a].T) < wait || (left(i0, a) ?? top) >= top - 0.05) { i0 += 1 }
        if i0 < b, pts[b].T.timeIntervalSince(pts[i0].T) >= 10 * 60, let e0 = left(i0, a), let e1 = left(b, a) {
          dCal += e0 - e1; for j in (i0 + 1)...b { let h = pts[j].T.timeIntervalSince(pts[j - 1].T) / 3600; dMeas += h * max(0, pts[j - 1].Pd); hrs += h } }
      }
      a = b + 1
    }
    if hrs > 0 { pm = r2(dMeas / hrs) }
    if dCal >= 0.15 * c.energy_Wh, let p = pm, c.mean_W > 0, p / c.mean_W >= 0.4, p / c.mean_W <= 2.5 {
      let kk = dMeas / dCal; if kk >= 0.6 && kk <= 1.4 { k = (kk * 1000).rounded() / 1000; w = r2(dCal / c.energy_Wh) } }
  }
  if k == nil && r == nil { return nil }
  return Seg(battery: id, start: iso(pts[0].T), end: iso(pts[pts.count - 1].T), k: k, w: w, r: r, rn: Double(rs.count), p: pm)
}
// The calibration in use: capacity and curve x the weighted mean of the k since the calibration (weights: the share of the
// capacity each stay covered, half of it for a charge, halved every 60 days before the newest), once they cover 30 % of it in all; the
// resistance pooled with the calibration's (load steps as weights, halved every 60 days).
func applySegs(_ c0: Cal) -> Cal {
  var c = c0; let segs = loadSegs().filter { $0.battery == c.battery }
  let ks = segs.filter { $0.k != nil && $0.w != nil }
  if let newest = ks.compactMap({ parseIso($0.end) }).max() {
    var num = 0.0, den = 0.0, cover = 0.0
    for g in ks { let d = pow(0.5, newest.timeIntervalSince(parseIso(g.end) ?? newest) / 86400 / 60); num += g.w! * d * g.k!; den += g.w! * d; cover += g.w! }
    if cover >= 0.3 && den > 0 {
      let K = max(0.7, min(1.15, num / den)); c.seg_base = c.energy_Wh
      c.seg_n = Double(ks.filter { $0.src != "charge" }.count); c.seg_nc = Double(ks.filter { $0.src == "charge" }.count)
      c.energy_Wh = r2(c.energy_Wh * K); c.curve = c.curve.map { [$0[0], r2($0[1] * K)] } }
  }
  let rsg = segs.filter { $0.r != nil && $0.rn > 0 }
  if !rsg.isEmpty {
    var rn = (c.r_ohm ?? 0) > 0 ? (c.r_steps ?? 0) : 0; var rr = rn * (c.r_ohm ?? 0.5)
    for g in rsg { let d = pow(0.5, max(0, now().timeIntervalSince(parseIso(g.end) ?? now())) / 86400 / 60); rr += d * g.rn * g.r!; rn += d * g.rn }
    if rn > 0 { c.r_ohm = r2(max(0.1, min(0.8, rr / rn))) }
  }
  return c
}

// ---------------------------------------------------------------- learning from every charge run to full
// A charge that ends full teaches where it slows down: the charger keeps its current until the battery's voltage reaches
// its limit, then the current falls to the end. The higher the internal resistance, the sooner that limit comes (x: the
// share of the usable capacity where the current starts to fall for good; a battery in good shape holds it to 70-85 %).
// With a calibration of this battery that learned the charge efficiency, it also checks the wear, apart from the
// discharges: the energy put in times the efficiency, against what the calibration says was missing at the plug-in (read
// from the voltage before it, as on battery).
typealias LogS = (T: Date, V: Double, Pd: Double, Pc: Double, Ac: Bool)
// The stays on mains between two times that ended full; since nil: the last one only. An unplug under a minute does not
// split a charge.
func learnCharges(_ since: Date?, _ until: Date) {
  let id = batteryId(); guard !id.isEmpty, let c0 = calRaw, c0.battery == id, c0.energy_Wh > 0, !c0.curve.isEmpty else { return }
  var stays: [[LogS]] = []
  for s in logSamples(since ?? until.addingTimeInterval(-2 * 86400), until) where s.Pc <= 150 {
    if let l = stays.last, l[0].Ac == s.Ac { stays[stays.count - 1].append(s) } else { stays.append([s]) } }
  var m: [[LogS]] = []
  for st in stays {
    if st[0].Ac, m.count >= 2, !m[m.count - 1][0].Ac, m[m.count - 2][0].Ac, m[m.count - 1].last!.T.timeIntervalSince(m[m.count - 1][0].T) < 60 {
      m.removeLast(); m[m.count - 1] += st } else { m.append(st) } }
  let onMains = m.indices.filter { m[$0][0].Ac }
  var segs = loadSegs(), added = false
  for i in (since == nil ? Array(onMains.suffix(1)) : onMains) {
    let start = iso(m[i][0].T); if segs.contains(where: { $0.battery == id && $0.src == "charge" && $0.start == start }) { continue }
    if let g = chargeCheck(m[i], i > 0 ? m[i - 1] : nil, i > 1 ? m[i - 2] : nil, id) { segs.append(g); added = true } }
  if added { saveSegs(segs); cal = loadCalibration(); showNote() }
}
// One stay on mains (st), the stay on battery before it (bat) and the one before that (prev).
func chargeCheck(_ st: [LogS], _ bat: [LogS]?, _ prev: [LogS]?, _ id: String) -> Seg? {
  guard let c0 = calRaw else { return nil }
  let ch = st.indices.filter { st[$0].Pc >= 0.3 }; guard ch.count >= 20, let last = ch.last else { return nil }
  // Full: three samples not charging after the charge, at the full voltage the calibration learned less 0.15 V (not
  // learned: the charge ended in a taper), as the main window's "full".
  let idle = (last + 1..<st.count).filter { st[$0].Pc < 0.3 }; if idle.count < 3 { return nil }
  let jf = idle[2], maxPc = ch.map { st[$0].Pc }.max()!
  if let fv = c0.full_V, fv > 0 { if st[jf].V < fv - 0.15 { return nil } } else if st[last].Pc > 0.4 * maxPc { return nil }
  // Energy put in, and drawn from the battery meanwhile; a gap of 15 min or more while charging hides energy: nothing.
  var ein = 0.0, eout = 0.0; var pts: [(T: Date, E: Double, I: Double)] = []
  for j in 1...jf { let h = st[j].T.timeIntervalSince(st[j - 1].T) / 3600
    if h >= 0.25 && st[j - 1].Pc >= 0.3 && st[j].Pc >= 0.3 { return nil }
    if h > 0 && h < 0.25 { ein += h * st[j - 1].Pc; eout += h * st[j - 1].Pd }
    if st[j].Pc >= 0.3 && st[j].V > 0 { pts.append((st[j].T, ein, st[j].Pc / st[j].V)) } }
  if pts.count < 20 || ein < 0.1 * c0.energy_Wh { return nil }
  // Where the current starts to fall for good: from the end back, every 5 min (median of the 2 min around), as long as
  // the current 15 min earlier was over 4.5 % higher. A fall from the very start of the charge is kept only when the
  // charge started low (the share comes out under 20 %): from higher up, the battery may have reached its limit sooner.
  var grid: [(E: Double, I: Double)] = []; var t = pts[pts.count - 1].T; var j = pts.count - 1
  while t >= pts[0].T {
    while j > 0 && pts[j].T > t { j -= 1 }
    var lo = j, hi = j; while lo > 0 && t.timeIntervalSince(pts[lo - 1].T) <= 60 { lo -= 1 }; while hi + 1 < pts.count && pts[hi + 1].T.timeIntervalSince(t) <= 60 { hi += 1 }
    grid.append((pts[j].E, median(pts[lo...hi].map { $0.I })!)); t = t.addingTimeInterval(-300) }
  var q = 0; while q + 1 < grid.count && grid[min(q + 3, grid.count - 1)].I > 1.045 * grid[q].I { q += 1 }
  let full = cal?.energy_Wh ?? c0.energy_Wh
  var x: Double? = r2(max(0, min(1, 1 - (c0.charge_eff ?? 0.9) * (ein - grid[q].E) / full)))
  if q == grid.count - 1 && x! > 0.2 { x = nil }
  // The wear: the level at the plug-in from the stay on battery just before (ended under 2 min before, settled: 8 min,
  // 30 when it started within 10 min of a charge; near the calibration's mean power), as k = energy stored / energy the
  // calibration says was missing. Not during a calibration, nor for a charge before the end of the calibration in use or
  // after the stay a calibration measured (it learns the efficiency: the check would agree by construction).
  var k: Double? = nil, w: Double? = nil, p: Double? = nil
  let calEnd = max(calDoneAt ?? .distantPast, runStarts().max().map { $0.addingTimeInterval(c0.minutes * 60) } ?? .distantPast)
  if let b = bat, !b[0].Ac, b.count >= EstWin, let eff = c0.charge_eff, eff > 0, getState() == nil, st[0].T > calEnd,
     st[0].T.timeIntervalSince(b[b.count - 1].T) <= GapSec, !runStarts().contains(where: { $0 >= b[0].T.addingTimeInterval(-900) && $0 <= b[b.count - 1].T }) {
    let lastCh = prev.flatMap { pv in pv[0].Ac ? pv.last(where: { $0.Pc >= 0.3 })?.T : nil }
    let settle = lastCh.map { b[0].T.timeIntervalSince($0) <= 600 } == true ? 30.0 : 8.0
    let tail = b.suffix(EstWin), pw = median(tail.map { $0.Pd })!
    var c = c0; c.r_ohm = cal?.r_ohm ?? c0.r_ohm
    if b[b.count - 1].T.timeIntervalSince(b[0].T) >= settle * 60, c0.mean_W > 0, pw / c0.mean_W >= 0.4, pw / c0.mean_W <= 2.5 {
      let missing = c0.energy_Wh - energyLeft(c, veq(c, median(tail.map { $0.V })!, pw))
      if missing >= 0.4 * c0.energy_Wh { let kk = (eff * ein - eout) / missing
        if kk >= 0.6 && kk <= 1.4 { k = (kk * 1000).rounded() / 1000; w = r2(0.5 * missing / c0.energy_Wh); p = r2(pw) } } }
  }
  if k == nil && x == nil { return nil }
  return Seg(battery: id, start: iso(st[0].T), end: iso(st[jf].T), k: k, w: w, r: nil, rn: 0, p: p, src: "charge", x: x)
}

// ---------------------------------------------------------------- health
// From the monitor's own measurements: the charge efficiency (energy the battery gives back over the energy put in, the
// rest is lost as heat, more as it wears), up to where a charge run to full goes fast (the median of the last 3), the
// internal resistance; and the battery's own figures when it gives them (capacity when new, cycles). Each measure is
// judged against a battery in good shape (efficiency 90 % / 80 %, fast charge 70 % / 40 %, capacity 80 % / 65 % of new);
// the worst is the verdict. Trend: from the first calibration of this battery, once it is a month old.
var healthStr = ""
// A calibration date (yyyy-MM-dd) as the language says it short: "6 déc.", "Dec 6"; the year when it is not this one.
func dayShort(_ s: String) -> String {
  let d = parseDay(s); if d == .distantPast { return s }
  let f = DateFormatter(); f.locale = Locale(identifier: lang == "fr" ? "fr_FR" : "en_US")
  f.setLocalizedDateFormatFromTemplate(Calendar.current.component(.year, from: d) == Calendar.current.component(.year, from: now()) ? "dMMM" : "dMMMy")
  return f.string(from: d)
}
func healthText(_ c0: Cal?) -> String {
  guard let c = c0 else { return "" }
  let xs = loadSegs().filter { $0.battery == c.battery && $0.x != nil }
  var lines: [String] = [], grade = -1
  // One measure judged good, fair or worn (gw: the words for a feminine or masculine noun), then a battery in good shape's.
  func judged(_ key: String, _ v: Double, _ good: Double, _ fair: Double, _ gw: String) {
    let g = v >= good ? 0 : v >= fair ? 1 : 2; grade = max(grade, g)
    lines.append("   " + L(key, 100 * v, L("h_\(gw)\(g)"))); lines.append("      " + L(key + "_ok")) }
  if let dw = lastBat?.designWh, dw > 0, lastBat?.id == c.battery { judged("h_cap", c.energy_Wh / dw, 0.8, 0.65, "gf") }
  if let e = c.charge_eff, e > 0 { judged("h_eff", e, 0.9, 0.8, "gm") }
  let xNow = median(xs.suffix(3).map { $0.x! }); if let x = xNow { judged("h_slow", x, 0.7, 0.4, "gf") }
  if let r = c.r_ohm, r > 0 { lines.append("   " + L("h_r", r)) }
  if let n = lastBat?.cycles, lastBat?.id == c.battery { lines.append("   " + (lastBat?.cyclesMax.map { L("h_cyc_of", Int(n), Int($0)) } ?? L("h_cyc", Int(n)))) }
  let runs = loadHistory().filter { $0.battery == c.battery && $0.top != true }.sorted { parseDay($0.date) < parseDay($1.date) }
  if let first = runs.first {
    if now().timeIntervalSince(parseDay(first.date)) < 30 * 86400 { lines.append("   " + L("h_evo_wait")) }
    else {
      var evo: [String] = []
      if abs(runCap(first) - c.energy_Wh) >= 0.05 { evo.append(L("h_evo_cap", runCap(first), c.energy_Wh)) }
      if let r0 = first.r_ohm, (first.r_steps ?? 0) > 0, let r = c.r_ohm, abs(r0 - r) >= 0.01 { evo.append(L("h_evo_r", r0, r)) }
      if let x0 = xs.first?.x, let x = xNow, let t0 = parseIso(xs.first?.end), let t1 = parseIso(xs.last?.end), t1.timeIntervalSince(t0) >= 30 * 86400 { evo.append(L("h_evo_slow", 100 * x0, 100 * x)) }
      if !evo.isEmpty { lines.append("   " + L("h_evo", dayShort(first.date), evo.joined(separator: ", "))) }
    }
  }
  return ([L("h_head", L(["h_none", "h_good", "h_fair", "h_worn"][grade + 1]))] + lines).joined(separator: "\n")
}
// ---------------------------------------------------------------- estimate
var hist: [Sample] = []
func remember(_ s: Sample) { hist.append(s); while let f = hist.first, s.T.timeIntervalSince(f.T) > 20 * 60 { hist.removeFirst() } }
struct Est { var now: Date; var V: Double; var Vs: Double; var Veq: Double = 0; var Ac: Bool; var Pc: Double; var Pd: Double = 0; var Wh: Double = 0; var Pct: Double = 0; var Full: Double = 0; var Min: Double = 0; var Cut = Date(); var Off = Date(); var level = "grey"; var advice = "" }
var marginMin = 10.0
// Just unplugged (Tick): the level counted on the charger less the energy drawn since, until the voltage settled.
var countWh: Double? = nil, unplugT: Date? = nil, lastChargeT: Date? = nil, settleMin = 8.0
func estimate(_ cal: Cal?) -> Est {
  let last = hist[hist.count - 1]
  var r = Est(now: last.T, V: last.V, Vs: median(hist.suffix(5).map { $0.V })!, Ac: last.Ac || !last.Dis, Pc: last.Pc)
  if r.Ac { r.advice = last.Pc >= 0.3 ? L("onac_charging") : L("onac_idle"); return r }
  // On battery only battery samples count. The voltage shown and the end alarms use the last 5 samples; the energy left
  // the last EstWin (medians of each).
  let bat = Array(hist.filter { !$0.Ac && $0.Dis }.suffix(EstWin)); let b5 = bat.suffix(5)
  let vs = median(b5.map { $0.V })!; r.Vs = vs
  let vw = median(bat.map { $0.V })!, pn = median(bat.map { $0.Pd })!
  let pw = hist.suffix(8).filter { $0.Pd > 1 }.map { $0.Pd }
  let p = median(pw) ?? cal?.mean_W ?? 12.0
  var wh: Double, full: Double, cut: Double, ve: Double
  if let cal = cal { ve = veq(cal, vw, pn); wh = energyLeft(cal, ve); full = cal.energy_Wh; cut = cal.cutoff_V + 0.07; if let c = countWh { wh = min(full, c) } }
  else {
    // Not calibrated: the macOS gauge (its percentage of the full charge capacity). No voltage test then (cut 0): the
    // alarm follows the time left.
    full = (lastBat?.fullWh ?? 0) > 0 ? lastBat!.fullWh : 40.0; wh = full * max(0, last.Pct) / 100; ve = vs; cut = 0
  }
  r.Veq = ve; r.Full = full; r.Pct = max(0, min(100, 100 * wh / full))
  var mins = 60 * wh / p
  let w = hist.filter { last.T.timeIntervalSince($0.T) <= 600 && !$0.Ac }
  if w.count >= 12 && vs < cut + 1.1 {
    let t0 = w[0].T; let xs = w.map { $0.T.timeIntervalSince(t0) / 60 }, ys = w.map { $0.V }
    let mx = xs.reduce(0, +) / Double(xs.count), my = ys.reduce(0, +) / Double(ys.count); var nu = 0.0, de = 0.0
    for i in 0..<w.count { nu += (xs[i] - mx) * (ys[i] - my); de += (xs[i] - mx) * (xs[i] - mx) }
    if de > 0 { let slope = nu / de; if slope < -0.002 { let m2 = (vs - cut) / -slope; if m2 < mins { mins = max(0, m2) } } }
  }
  r.Pd = p; r.Wh = wh; r.Min = mins; r.Cut = last.T.addingTimeInterval(mins * 60); r.Off = last.T.addingTimeInterval(max(0, mins - marginMin) * 60)
  if mins <= marginMin || vs <= cut + 0.6 { r.level = "red"; r.advice = L("shutdown_now") }
  else { r.level = mins <= 30 ? "orange" : "green"; r.advice = L("shutdown_before", hhmm(r.Off)) }
  return r
}

// ---------------------------------------------------------------- calibration steps (state persisted)
func readJsonDict(_ p: String) -> [String: Any]? { guard let s = readText(p), let d = s.data(using: .utf8) else { return nil }; return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] }
func writeJsonDict(_ p: String, _ o: [String: Any]) { if let d = try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys]) { try? d.write(to: URL(fileURLWithPath: p), options: .atomic) } }
func getState() -> [String: Any]? { readJsonDict(StateFile) }
func stateStep() -> String? { getState()?["step"] as? String }
func setState(_ step: String, _ extra: [String: Any] = [:]) {
  var o: [String: Any] = ["step": step, "since": iso(Date())]
  if let prev = getState() { for k in ["full_V", "partial", "start_pct"] { if let v = prev[k] { o[k] = v } } }
  for (k, v) in extra { o[k] = v }
  writeJsonDict(StateFile, o); showNote()
}
func clearState() { removeFile(StateFile); removeFile(RunFile); showNote() }
// A cancelled calibration is not lost: the stays on battery it recorded that ended teach like any other discharge.
func learnCancelled(_ st: [String: Any]?) { if st?["step"] as? String == "recording", let t = parseIso(st?["start"] as? String) { learnDischarges(t, now()) } }
// Run file: time, voltage, discharge power, energy left by the gauge (Wh), gauge percentage.
func runPoints(_ file: String = RunFile) -> [RunPt] {
  guard let text = readText(file) else { return [] }
  return text.split(separator: "\n").dropFirst().compactMap { line in
    let f = line.split(separator: ","); if f.count < 3 { return nil }
    guard let t = dfmt("yyyy-MM-dd HH:mm:ss").date(from: String(f[0])), let v = Double(f[1]), let pd = Double(f[2]) else { return nil }
    return RunPt(T: t, V: v, Pd: pd, Rem: f.count > 3 ? Double(f[3]) ?? 0 : 0, Pct: f.count > 4 ? Double(f[4]) ?? -1 : -1)
  }
}
// The times macOS put the Mac to sleep with the battery empty: "Low Power Sleep" in pmset's log (it keeps about a week).
// BM_SLEEPS="yyyy-MM-dd HH:mm:ss,..." replaces them (tests).
func lowPowerSleeps() -> [Date] {
  if let e = env["BM_SLEEPS"] { return e.split(separator: ",").compactMap { dfmt("yyyy-MM-dd HH:mm:ss").date(from: String($0)) } }
  let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset"); p.arguments = ["-g", "log"]
  let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
  do { try p.run() } catch { return [] }
  let data = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
  guard let text = String(data: data, encoding: .utf8) else { return [] }
  let df = dfmt("yyyy-MM-dd HH:mm:ss Z")
  return text.split(separator: "\n").compactMap { $0.contains("Low Power Sleep") && $0.count > 25 ? df.date(from: String($0.prefix(25))) : nil }
}
// Did the battery reach its end after time t? The battery's own record of its last shutdown (Apple silicon), else a
// "Low Power Sleep" in pmset's log.
func endAfter(_ t: Date) -> Bool {
  if let e = readBat()?.endTime, e >= t.addingTimeInterval(-300) { return true }
  return lowPowerSleeps().contains { $0 >= t.addingTimeInterval(-300) }
}
var cal: Cal? = nil
var lastRun: Cal? = nil
func finishCalibration() -> String {
  let pts = runPoints()
  if pts.count < 20 { clearState(); return L("s5_bad", Fmt(0), 0) }
  let mins = activeMinutes(pts), drop = pts.prefix(5).map { $0.V }.max()! - pts[pts.count - 1].V
  if mins < 20 || drop < 0.8 { clearState(); return L("s5_bad", Fmt(mins), drop) }
  if !pts.contains(where: { $0.Pd >= 1 }) { clearState(); return L("s5_nopower") }
  var run = buildCurve(pts)
  let st = getState()
  if let fv = st?["full_V"] as? Double { run.full_V = fv }
  if st?["partial"] as? Bool == true { run.partial = true; if let sp = st?["start_pct"] as? Double, sp > 0 { run.start_pct = sp } }
  let prev = cal; let same = prev != nil && prev!.battery == run.battery
  let runName = Dir + "/calibration-run-" + stamp(pts[0].T, "yyyyMMdd-HHmm")
  // Only a discharge that reached the battery's end teaches anything: the calibration in use must find under 20 % left at
  // the last samples (no calibration yet: the macOS gauge, which puts the Mac to sleep at about 1 %).
  let tail = pts.suffix(5)
  if same, let prev = prev {
    let left = energyLeft(prev, veq(prev, median(tail.map { $0.V })!, median(tail.map { $0.Pd })!))
    if left > 0.2 * prev.energy_Wh { try? fm.copyItem(atPath: RunFile, toPath: runName + "-not-cut.csv"); clearState(); return L("s5_nocut", left, 100 * left / prev.energy_Wh) }
  } else if let lp = tail.last?.Pct, lp > 15 {
    try? fm.copyItem(atPath: RunFile, toPath: runName + "-not-cut.csv"); clearState(); return L("s5_nocut", tail.last!.Rem, lp)
  }
  let err = same ? runError(prev!, pts) : nil
  var h = loadHistory()
  if same, !h.contains(where: { $0.battery == run.battery && $0.top != true }) { var p = calRaw ?? prev!; p.runs = nil; p.seg_base = nil; p.seg_n = nil; p.seg_nc = nil; h.append(p) }
  h.append(run); saveHistory(h)
  var sg = loadSegs(); for i in sg.indices where sg[i].battery == run.battery { sg[i].k = nil; sg[i].w = nil }; saveSegs(sg); calDoneAt = now()
  let runs = h.filter { $0.battery == run.battery }; let c = combineRuns(runs)
  writeText(CalFile, encodeJson(c))
  try? fm.copyItem(atPath: RunFile, toPath: runName + ".csv"); clearState()
  var txt = L("s5_txt", Fmt(run.minutes), run.mean_W, run.energy_Wh, run.cutoff_V)
  if runs.count > 1 { txt += "\n" + L(runs.count == 2 ? "s5_more1" : "s5_more", runs.count - 1, c.energy_Wh, c.r_ohm ?? 0.5) }
  if let e = err { txt += "\n" + L("s5_err", e.mean, 100 * e.mean / run.energy_Wh, e.max) }
  if run.partial == true, let sp = run.start_pct { txt += "\n" + L("s5_partial", sp, runCap(run)) }
  lastRun = run
  return txt
}
// Curves built before 2026-12-11 used the raw voltage, which a heavy load pulls down: the curve kept flat steps and put
// too much energy at the low voltages, and the discharges since learned a wrong k against it. Rebuilds the curve of each
// recorded discharge from its run file (the same run: same day and energy), then the calibration in use from the
// history, and drops the k learned since. Returns how many curves were rebuilt.
func rebuildCurves() -> Int {
  let id = batteryId(); if id.isEmpty { return 0 }
  var h = loadHistory(), n = 0
  let files = ((try? fm.contentsOfDirectory(atPath: Dir)) ?? []).filter { $0.hasPrefix("calibration-run-") && $0.hasSuffix(".csv") }.sorted()
  for f in files {
    let pts = runPoints(Dir + "/" + f); if pts.count < 20 || !pts.contains(where: { $0.Pd >= 1 }) { continue }
    let run = buildCurve(pts)
    guard let i = h.firstIndex(where: { $0.battery == id && $0.top != true && $0.date == run.date && abs($0.energy_Wh - run.energy_Wh) < 0.05 }) else { continue }
    if h[i].curve != run.curve { h[i].curve = run.curve; n += 1 } }
  if n == 0 { return 0 }
  saveHistory(h)
  if let c = decodeCal(readText(CalFile)), c.battery == id { writeText(CalFile, encodeJson(combineRuns(h.filter { $0.battery == id }))) }
  var sg = loadSegs(); for i in sg.indices where sg[i].battery == id { sg[i].k = nil; sg[i].w = nil }; saveSegs(sg)
  cal = loadCalibration()
  return n
}
// The charge current and voltage of the recharge that followed each recorded discharge, from the logs (versions before
// 2026-12-12 learned the power only, before 2026-12-13 no voltage). The recharge: the first stay on mains within a day after the run's last point (an unplug
// under a minute does not end it), from empty, up to where the charge stopped (under 0.3 W for 10 minutes on mains):
// full (1) when the voltage then reached the full voltage less 0.1 V, else the energy put in times the charge
// efficiency (0.9 when unknown) over the capacity. A full charge whose energy does not match the discharge before it
// (efficiency outside 0.5-0.98, the limits of learnCharge) began unseen, the Mac off: it teaches nothing. repair: only
// drops the profiles such charges left in the history, learns none.
// Returns how many discharges changed.
func learnCurrents(repair: Bool = false) -> Int {
  let id = batteryId(); guard !id.isEmpty, let c = calRaw, c.battery == id, c.energy_Wh > 0 else { return 0 }
  var h = loadHistory(), n = 0; let df = dfmt("yyyyMMdd")
  let files = ((try? fm.contentsOfDirectory(atPath: Dir)) ?? []).filter { $0.hasPrefix("calibration-run-") && $0.hasSuffix(".csv") && !$0.hasSuffix("-not-cut.csv") }.sorted()
  for f in files {
    guard let d = df.date(from: String(f.dropFirst(16).prefix(8))), let i = h.lastIndex(where: { $0.battery == id && $0.top != true && $0.date == dayStr(d) }),
          let tEnd = runPoints(Dir + "/" + f).last?.T else { continue }
    let ss = logSamples(tEnd.addingTimeInterval(1), tEnd.addingTimeInterval(86400))
    guard let a0 = ss.firstIndex(where: { $0.Ac }) else { continue }
    // The stay on mains; an unplug under a minute does not end it.
    var stay: [LogS] = [], k = a0
    while k < ss.count {
      if !ss[k].Ac { guard let nx = ss[k...].firstIndex(where: { $0.Ac }), ss[nx].T.timeIntervalSince(ss[k].T) < 60 else { break }
        stay.append(contentsOf: ss[k..<nx]); k = nx; continue }
      stay.append(ss[k]); k += 1 }
    var end: Int? = nil, charged = false
    for j in stay.indices { if stay[j].Pc >= 0.3 { charged = true; continue }; if !charged { continue }
      let later = stay[j...].prefix { $0.T.timeIntervalSince(stay[j].T) <= 600 }
      if later.last!.T.timeIntervalSince(stay[j].T) >= 540 && !later.contains(where: { $0.Pc >= 0.3 }) { end = j; break } }
    guard let j = end else { continue }
    let pts = Array(stay[...j]); var ein = 0.0
    for k in 1..<max(1, pts.count) { let hh = pts[k].T.timeIntervalSince(pts[k - 1].T) / 3600; if hh > 0 && hh < 0.25 { ein += hh * pts[k - 1].Pc } }
    let fullV = h[i].full_V ?? c.full_V ?? 99
    let x1 = pts[j].V >= fullV - 0.1 ? 1.0 : min(1, ein * (h[i].charge_eff ?? c.charge_eff ?? 0.9) / c.energy_Wh)
    let e = ein > 0 ? h[i].energy_Wh / ein : 99, bad = x1 == 1 && h[i].partial != true && (e < 0.5 || e > 0.98)
    if repair { if bad && h[i].charge_A != nil { h[i].charge_A = nil; h[i].charge_V = nil; n += 1 }; continue }
    if bad { continue }
    if let a = chargeCurrent(pts, 0, x1) { h[i].charge_A = a; h[i].charge_V = chargeVoltage(pts, 0, x1); n += 1 } }
  if n == 0 { return 0 }
  saveHistory(h); writeText(CalFile, encodeJson(combineRuns(h.filter { $0.battery == id }))); cal = loadCalibration()
  return n
}
// A stay on battery that started full (a charge had just filled the battery) gives the top of the discharge curve
// without a full calibration: the energy left at each point is the capacity in use (the calibrations' times what the
// discharges since taught, so that the wear already learned is not counted twice) less what the stay gave since full. Only its first stretch without a gap (asleep, the energy given is unknown), and only when that
// stretch gave at least a quarter of the capacity; not a calibration run (a full discharge to macOS's sleep is one).
// Kept in the history as a top run (top, e_ref = that capacity, start), the newest 10 per battery; combineRuns uses it.
// since nil: the stay that just ended. Returns how many were added.
func learnTopRuns(_ since: Date?, _ until: Date) -> Int {
  let id = batteryId(); guard !id.isEmpty, getState() == nil, let c = calRaw, c.battery == id, let fv = c.full_V, fv > 0, c.energy_Wh > 0 else { return 0 }
  var stays: [[RunPt]] = [], cur: [RunPt] = []
  for s in logSamples(since ?? until.addingTimeInterval(-2 * 86400), until) {
    if s.Ac { if cur.count >= 40 { stays.append(cur) }; cur = [] } else { cur.append(RunPt(T: s.T, V: s.V, Pd: s.Pd, Rem: 0, Pct: -1)) } }
  if since == nil, let l = stays.last { stays = [l] }
  var h = loadHistory(), n = 0; let runs = runStarts()
  for st in stays {
    var seg = [st[0]]; for p in st.dropFirst() { if p.T.timeIntervalSince(seg[seg.count - 1].T) > GapSec { break }; seg.append(p) }
    let t0 = seg[0].T, t1 = st[st.count - 1].T
    if seg.count < 40 || seg.prefix(3).map({ $0.V }).max()! < fv - 0.15 { continue }
    if runs.contains(where: { $0 >= t0.addingTimeInterval(-900) && $0 <= t1 }) { continue }
    if h.contains(where: { $0.battery == id && $0.top == true && $0.start == iso(t0) }) { continue }
    let capUse = cal?.energy_Wh ?? c.energy_Wh
    var run = buildCurve(seg); let offset = capUse - run.energy_Wh
    if run.energy_Wh < 0.25 * capUse || offset < 0 { continue }
    run.curve = run.curve.map { [$0[0], r2($0[1] + offset)] }; run.top = true; run.e_ref = r2(capUse); run.start = iso(t0)
    if !h.contains(where: { $0.battery == id && $0.top != true }) { var p = c; p.runs = nil; p.seg_base = nil; p.seg_n = nil; p.seg_nc = nil; h.append(p) }
    h.append(run); n += 1 }
  if n == 0 { return 0 }
  let tops = h.indices.filter { h[$0].battery == id && h[$0].top == true }.sorted { (h[$0].start ?? "") < (h[$1].start ?? "") }
  if tops.count > 10 { let drop = Set(tops.prefix(tops.count - 10)); h = h.indices.filter { !drop.contains($0) }.map { h[$0] } }
  saveHistory(h); writeText(CalFile, encodeJson(combineRuns(h.filter { $0.battery == id }))); cal = loadCalibration(); showNote()
  return n
}
// The same discharge recorded more than once (same battery, day, minutes, energy, power, end voltage and curve: the
// version of 2026-12-11 could record a full discharge to macOS's sleep twice or more): one entry is kept, with what the
// others learned since (charge efficiency, full voltage, charge power and current) where it has none. Returns how many
// entries were dropped.
func dedupeHistory() -> Int {
  let h0 = loadHistory(); var h: [Cal] = [], n = 0
  func key(_ r: Cal) -> String { "\(r.battery)|\(r.date)|\(r.minutes)|\(r.energy_Wh)|\(r.mean_W)|\(r.cutoff_V)|\(r.curve)" }
  for r in h0 {
    if let i = h.firstIndex(where: { key($0) == key(r) }) {
      if h[i].charge_eff == nil { h[i].charge_eff = r.charge_eff }; if h[i].full_V == nil { h[i].full_V = r.full_V }
      if h[i].charge_W == nil { h[i].charge_W = r.charge_W }; if h[i].charge_A == nil { h[i].charge_A = r.charge_A }
      n += 1 } else { h.append(r) } }
  if n == 0 { return 0 }
  saveHistory(h); let id = batteryId()
  if let c = decodeCal(readText(CalFile)), c.battery == id, h.contains(where: { $0.battery == id }) { writeText(CalFile, encodeJson(combineRuns(h.filter { $0.battery == id }))) }
  cal = loadCalibration()
  return n
}
// A stay on battery that started full and ran awake (no gap) until macOS put the Mac to sleep, battery empty, holds what
// a calibration records: it is finished like one, without the window. Needs a calibration of this battery (its full
// voltage tells the stay started full) and no calibration under way. Looks at the stays between two times that ended
// with the Mac asleep (5 minutes or more without a sample, then a sample on mains); pmset's log is read only for those.
// recent: only a stay whose mains sample came in the last 10 minutes (the one that just ended). Returns one line per run
// saved.
func autoCalibrate(_ since: Date, _ until: Date, recent: Bool = false) -> [String] {
  let id = batteryId(); guard !id.isEmpty, getState() == nil, let c = calRaw, c.battery == id, let fv = c.full_V, fv > 0 else { return [] }
  var stays: [[RunPt]] = [], cur: [RunPt] = []
  for s in logSamples(since, until) {
    if s.Ac {
      if cur.count >= 40, s.T.timeIntervalSince(cur[cur.count - 1].T) >= 300, !recent || s.T >= until.addingTimeInterval(-600) { stays.append(cur) }
      cur = [] }
    else { cur.append(RunPt(T: s.T, V: s.V, Pd: s.Pd, Rem: 0, Pct: -1)) } }
  let runs = runStarts(); var sleeps: [Date]? = nil, notes: [String] = []
  for st in stays {
    let t0 = st[0].T, t1 = st[st.count - 1].T, name = Dir + "/calibration-run-" + stamp(t0, "yyyyMMdd-HHmm")
    if st.prefix(3).map({ $0.V }).max()! < fv - 0.15 { continue }
    if zip(st, st.dropFirst()).contains(where: { $1.T.timeIntervalSince($0.T) > GapSec }) { continue }
    if activeMinutes(st) < 60 || st.prefix(5).map({ $0.V }).max()! - st[st.count - 1].V < 0.8 { continue }
    if runs.contains(where: { $0 >= t0.addingTimeInterval(-900) && $0 <= t1 }) || fm.fileExists(atPath: name + "-not-cut.csv") { continue }
    if sleeps == nil { sleeps = lowPowerSleeps() }
    if !sleeps!.contains(where: { $0 >= t1.addingTimeInterval(-60) && $0 <= t1.addingTimeInterval(600) }) { continue }
    // Again after pmset's log: recorded meanwhile (by a start-up scan, say), it is not recorded twice.
    if fm.fileExists(atPath: name + ".csv") || runStarts().contains(where: { $0 >= t0.addingTimeInterval(-900) && $0 <= t1 }) { continue }
    writeText(RunFile, "time,voltage_V,discharge_W,rem_Wh,pct\n" + st.map { String(format: "%@,%.3f,%.2f,0,-1\n", stamp($0.T, "yyyy-MM-dd HH:mm:ss"), $0.V, $0.Pd) }.joined())
    _ = finishCalibration(); cal = loadCalibration()
    if fm.fileExists(atPath: name + ".csv"), let r = lastRun { notes.append(L("auto_cal", dayShort(r.date), hhmm(t0), hhmm(t1), r.energy_Wh)) }
  }
  return notes
}

// ---------------------------------------------------------------- app settings
var App: [String: Any] = ["margin": 10, "alarm": true, "fullSound": true, "details": false, "loginAsked": false]
if let j = readJsonDict(AppFile) { for (k, v) in j { App[k] = v } }
func appBool(_ k: String) -> Bool { App[k] as? Bool ?? false }
func saveApp() { writeJsonDict(AppFile, App) }
marginMin = Double(App["margin"] as? Int ?? 10)

// ---------------------------------------------------------------- command-line modes
if OptDump {
  if let d = batProps() { for k in d.keys.sorted() where !(d[k] is [String: Any]) && !(d[k] is [Any]) && !(d[k] is Data) { print(k, "=", d[k]!) } } else { print("no battery") }
  exit(0)
}
if OptOnce {
  guard let s1 = readBattery() else { print("no battery"); exit(1) }
  cal = loadCalibration(); remember(s1); Thread.sleep(forTimeInterval: 2); if let s2 = readBattery() { remember(s2) }
  let e = estimate(cal)
  let ct = cal.map { "\(calSource) (\($0.date), battery \"\($0.battery)\", \(Int($0.runs ?? 1)) discharge(s))" } ?? "none: macOS gauge"
  if e.Ac { print("\(stamp(e.now, "HH:mm:ss"))  \(num(e.V, 2)) V  \(num(s1.Pc, 1)) W  \(e.advice)  [calibration: \(ct)]") }
  else { print("\(stamp(e.now, "HH:mm:ss"))  \(num(e.Vs, 2)) V (\(num(e.Veq, 2)))  \(num(e.Pd, 1)) W  ~\(num(e.Wh, 1)) Wh  \(num(e.Pct, 0)) %  \(Fmt(e.Min))  end ~\(hhmm(e.Cut))  \(e.advice)  [calibration: \(ct)]") }
  exit(0)
}

// ---------------------------------------------------------------- drawing
let trayRgb: [String: NSColor] = ["green": rgb(52, 178, 82), "orange": rgb(240, 150, 30), "red": rgb(225, 45, 45), "blue": rgb(60, 140, 235), "grey": rgb(150, 150, 150)]
let bgColors: [String: NSColor] = ["green": rgb(220, 245, 225), "orange": rgb(255, 230, 190), "red": rgb(255, 200, 200), "grey": rgb(235, 235, 235), "full": rgb(150, 220, 160)]
func rgb(_ r: Int, _ g: Int, _ b: Int) -> NSColor { NSColor(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1) }
let dark = rgb(45, 45, 45)
// The battery symbol, 40 x 68 points: filled to its level in the colour of the state, a lightning bolt while on mains.
func drawBigBattery(_ pct: Double?, _ color: String, _ ac: Bool) {
  dark.setFill(); NSRect(x: 12, y: 0, width: 16, height: 6).fill(); NSRect(x: 0, y: 6, width: 40, height: 62).fill()
  rgb(245, 245, 245).setFill(); NSRect(x: 3, y: 9, width: 34, height: 56).fill()
  let fh = pct == nil ? 52 : (52 * max(0, min(100, pct!)) / 100).rounded()
  if fh > 0 { (trayRgb[color] ?? dark).setFill(); NSRect(x: 5, y: 63 - fh, width: 30, height: fh).fill() }
  if ac {
    let p = NSBezierPath(); let pts: [(CGFloat, CGFloat)] = [(23, 13), (9, 40), (19, 40), (16, 62), (31, 32), (21, 32), (26, 13)]
    p.move(to: NSPoint(x: pts[0].0, y: pts[0].1)); for q in pts.dropFirst() { p.line(to: NSPoint(x: q.0, y: q.1)) }; p.close()
    rgb(255, 205, 0).setFill(); p.fill(); dark.setStroke(); p.lineWidth = 2; p.lineJoinStyle = .round; p.stroke()
  }
}
func bigBatteryImage(_ pct: Double?, _ color: String, _ ac: Bool) -> NSImage { NSImage(size: NSSize(width: 40, height: 68), flipped: true) { _ in drawBigBattery(pct, color, ac); return true } }
// Menu bar icon: an upright battery, outline in the menu bar's text colour, filled to the level.
func trayImage(_ pct: Double?, _ color: String) -> NSImage {
  let img = NSImage(size: NSSize(width: 12, height: 18), flipped: true) { _ in
    NSColor.labelColor.setFill(); NSRect(x: 4, y: 1, width: 4, height: 2).fill()
    let body = NSBezierPath(roundedRect: NSRect(x: 1.5, y: 3.5, width: 9, height: 13), xRadius: 1.5, yRadius: 1.5)
    NSColor.labelColor.setStroke(); body.lineWidth = 1.2; body.stroke()
    let ih: CGFloat = 10; let fh = pct == nil ? ih : max(pct! > 0 ? 1 : 0, (ih * CGFloat(max(0, min(100, pct!))) / 100).rounded())
    if fh > 0 { (trayRgb[color] ?? dark).setFill(); NSRect(x: 3, y: 5 + ih - fh, width: 6, height: fh).fill() }
    return true }
  img.isTemplate = false; return img
}
// Test drawing: the view into a PNG, over the window's background colour (drawn by the window, not by the view).
func writePng(_ v: NSView, _ path: String, bg: NSColor? = nil) {
  guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
  if let bg = bg { NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep); bg.setFill(); NSRect(origin: .zero, size: rep.size).fill(); NSGraphicsContext.restoreGraphicsState() }
  v.cacheDisplay(in: v.bounds, to: rep); try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
}
if let dir = OptIcons {
  // Iconset for iconutil: the green battery with its bolt, centred on a square.
  try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
  for (px, name) in [(16, "16x16"), (32, "16x16@2x"), (32, "32x32"), (64, "32x32@2x"), (128, "128x128"), (256, "128x128@2x"), (256, "256x256"), (512, "256x256@2x"), (512, "512x512"), (1024, "512x512@2x")] {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px) / 76; let t = NSAffineTransform(); t.translateX(by: CGFloat(px) / 2 - 20 * s, yBy: CGFloat(px) / 2 + 34 * s); t.scaleX(by: s, yBy: -s); t.concat()
    drawBigBattery(80, "green", true); NSGraphicsContext.restoreGraphicsState()
    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir + "/icon_\(name).png"))
  }
  exit(0)
}

// ---------------------------------------------------------------- window toolkit
final class Flipped: NSView { override var isFlipped: Bool { true } }
final class Act: NSObject { let f: () -> Void; init(_ f: @escaping () -> Void) { self.f = f }; @objc func run(_ s: Any?) { f() } }
var acts: [Act] = []
func on(_ c: NSControl, _ f: @escaping () -> Void) { let a = Act(f); acts.append(a); c.target = a; c.action = #selector(Act.run(_:)) }
func on(_ m: NSMenuItem, _ f: @escaping () -> Void) { let a = Act(f); acts.append(a); m.target = a; m.action = #selector(Act.run(_:)) }
// Escape closes a window like its close button does (an open pop-up menu keeps Escape for itself). Bringing a window
// to the front also brings it back from the Dock when it was minimised there.
final class EscWindow: NSWindow {
  override func cancelOperation(_ sender: Any?) { if styleMask.contains(.closable) { performClose(nil) } }
  override func makeKeyAndOrderFront(_ sender: Any?) { if isMiniaturized { deminiaturize(nil) }; super.makeKeyAndOrderFront(sender) }
}
final class WinDelegate: NSObject, NSWindowDelegate { let f: (NSWindow) -> Bool; init(_ f: @escaping (NSWindow) -> Bool) { self.f = f }; func windowShouldClose(_ sender: NSWindow) -> Bool { f(sender) } }
var delegates: [WinDelegate] = []
func makeWindow(_ title: String, _ w: CGFloat, _ h: CGFloat, closable: Bool = true, resizable: Bool = false, minimizable: Bool = true, onClose: @escaping (NSWindow) -> Bool = { _ in true }) -> (NSWindow, Flipped) {
  var style: NSWindow.StyleMask = [.titled]; if closable { style.insert(.closable) }; if resizable { style.insert(.resizable) }; if minimizable { style.insert(.miniaturizable) }
  let win = EscWindow(contentRect: NSRect(x: 0, y: 0, width: w, height: h), styleMask: style, backing: .buffered, defer: false)
  win.title = title; win.isReleasedWhenClosed = false; win.appearance = NSAppearance(named: .aqua)
  let v = Flipped(frame: NSRect(x: 0, y: 0, width: w, height: h)); v.autoresizingMask = [.width, .height]; win.contentView = v
  let d = WinDelegate(onClose); delegates.append(d); win.delegate = d
  return (win, v)
}
// Content height changes keep the window's top where it is.
func setContentHeight(_ win: NSWindow, _ h: CGFloat) {
  let cur = win.contentRect(forFrameRect: win.frame); if abs(cur.height - h) < 0.5 { return }
  var f = win.frameRect(forContentRect: NSRect(x: cur.minX, y: cur.maxY - h, width: cur.width, height: h)); f.origin.y = win.frame.maxY - f.height; win.setFrame(f, display: true)
}
func label(_ parent: NSView, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ size: CGFloat, _ bold: Bool) -> NSTextField {
  let l = NSTextField(wrappingLabelWithString: ""); l.frame = NSRect(x: x, y: y, width: w, height: h)
  l.font = bold ? .boldSystemFont(ofSize: size) : .systemFont(ofSize: size); l.textColor = .black; l.isSelectable = false; parent.addSubview(l); return l
}
func fitHeight(_ l: NSTextField) -> CGFloat { l.stringValue.isEmpty ? 0 : ceil(l.cell!.cellSize(forBounds: NSRect(x: 0, y: 0, width: l.frame.width, height: 10000)).height) }
func button(_ parent: NSView, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ title: String, _ f: @escaping () -> Void) -> NSButton {
  let b = NSButton(title: title, target: nil, action: nil); b.bezelStyle = .rounded; b.frame = NSRect(x: x, y: y, width: w, height: 32); on(b, f); parent.addSubview(b); return b
}
func checkbox(_ parent: NSView, _ title: String, _ on0: Bool, _ f: @escaping (Bool) -> Void) -> NSButton {
  let b = NSButton(checkboxWithTitle: title, target: nil, action: nil); b.state = on0 ? .on : .off; b.sizeToFit(); b.font = .systemFont(ofSize: 13); b.sizeToFit(); on(b) { [unowned b] in f(b.state == .on) }; parent.addSubview(b); return b
}
func linkButton(_ parent: NSView, _ f: @escaping () -> Void) -> NSButton {
  let b = NSButton(title: "", target: nil, action: nil); b.isBordered = false; b.alignment = .left; b.font = .systemFont(ofSize: 12); on(b, f); parent.addSubview(b); return b
}
func setLink(_ b: NSButton, _ t: String) { b.attributedTitle = NSAttributedString(string: t, attributes: [.foregroundColor: NSColor.black, .font: NSFont.systemFont(ofSize: 12)]) }
func alert(_ text: String, _ title: String, buttons: [String] = ["OK"], warn: Bool = false) -> Int {
  let a = NSAlert(); a.messageText = title; a.informativeText = text; a.alertStyle = warn ? .warning : .informational; for b in buttons { a.addButton(withTitle: b) }
  NSApp.activate(ignoringOtherApps: true); return a.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
}

// ---------------------------------------------------------------- application
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
// One monitor per session: a second start asks the running one to show its window, then quits.
let ShowNote = Notification.Name("net.batterymonitor.show")
var lockFd: Int32 = -1
if OptShot == nil && OptReplay == nil {
  lockFd = open(P(".lock"), O_CREAT | O_RDWR, 0o644)
  if lockFd >= 0 && flock(lockFd, LOCK_EX | LOCK_NB) != 0 { DistributedNotificationCenter.default().postNotificationName(ShowNote, object: nil, userInfo: nil, deliverImmediately: true); exit(0) }
}
// Sampling every 15 s must not be slowed down by App Nap while the window is hidden.
let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "battery sampling")
let mainMenu = NSMenu(); let appItem = NSMenuItem(); mainMenu.addItem(appItem); let appMenu = NSMenu(); appItem.submenu = appMenu
appMenu.addItem(withTitle: L("tray_quit"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
appMenu.addItem(withTitle: L("btn_close"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
appMenu.addItem(withTitle: L("btn_min"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
let editItem = NSMenuItem(); mainMenu.addItem(editItem); let editMenu = NSMenu(title: "Edit"); editItem.submenu = editMenu
for (t, s, k) in [("Cut", #selector(NSText.cut(_:)), "x"), ("Copy", #selector(NSText.copy(_:)), "c"), ("Paste", #selector(NSText.paste(_:)), "v"), ("Select All", #selector(NSText.selectAll(_:)), "a")] { editMenu.addItem(withTitle: t, action: s, keyEquivalent: k) }
app.mainMenu = mainMenu

var lT = "", lN = ""
var resultText: String? = nil
var hintShown = false
let (form, fv) = makeWindow(L("title"), 400, 132, onClose: { w in
  // The close button hides the window in the menu bar; Quit (menu bar icon, Cmd-Q) ends the monitor.
  w.orderOut(nil); if !hintShown { hintShown = true; trayHint(L("tray_hidden"), 6) }; return false })
form.level = .floating
if let scr = NSScreen.main { let vf = scr.visibleFrame; form.setFrameTopLeftPoint(NSPoint(x: vf.maxX - 420, y: vf.maxY - 10)) }
// Always shown: the symbol; voltage, current and power; energy left, its share of the usable capacity and time left; time
// to full or to empty and its clock time (or the order to plug in). The rest folds under "Details".
let pIco = NSImageView(frame: NSRect(x: 10, y: 6, width: 40, height: 68)); fv.addSubview(pIco)
let lV = label(fv, 58, 6, 336, 32, 22, true), lW = label(fv, 58, 42, 336, 32, 22, true), lA = label(fv, 10, 80, 384, 26, 16, true)
let lnk = linkButton(fv) { App["details"] = !appBool("details"); saveApp(); showDetails() }
lnk.frame = NSRect(x: 8, y: 108, width: 280, height: 20)
// The version: date-<commits>-g<commit> of github.com/jolavillette/battery-monitor (set by make-app.sh), whole at
// the bottom of Settings; short, v<commits>, at the bottom right of the main window.
func shortVersion() -> String { let p = AppVersion.split(separator: "-"); return p.count >= 3 ? "v" + p[1] + (AppVersion.hasSuffix("-dirty") ? "+" : "") : AppVersion }
let lVer = label(fv, 292, 111, 100, 16, 11, false); lVer.alignment = .right; lVer.textColor = .darkGray; lVer.stringValue = shortVersion()
let pDet = Flipped(frame: NSRect(x: 0, y: 132, width: 400, height: 190)); fv.addSubview(pDet)
// The advice and the notes are one paragraph, so the line spacing stays the same from the advice to the notes.
let lInfo = label(pDet, 10, 0, 380, 48, 12, false)
var cform: NSWindow! = nil, gform: NSWindow? = nil
let bCal = button(pDet, 6, 72, 140, L("calibrate")) { openCalibration() }
let bCur = button(pDet, 150, 72, 120, L("btn_curves")) { curvesOpen() }
// ---- settings window: language, alarm, full charge sound, open at login, updates, version. Each change applies at
// once; a new language restarts the monitor.
let (sform, sv) = makeWindow(L("set_title"), 420, 400, minimizable: false, onClose: { w in w.orderOut(nil); return false })
sform.level = .floating; sform.center()
let bSet = button(pDet, 274, 72, 120, L("btn_settings")) { setLayout(); sform.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true) }
let lLang = NSTextField(labelWithString: L("set_lang")); lLang.font = .systemFont(ofSize: 13); lLang.textColor = .black; lLang.sizeToFit(); sv.addSubview(lLang)
let pLang = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 250, height: 26)); pLang.addItems(withTitles: [L("lang_auto"), "English", "Français"]); sv.addSubview(pLang)
pLang.selectItem(at: ["", "en", "fr"].firstIndex(of: App["lang"] as? String ?? "") ?? 0)
on(pLang) { let v = ["", "en", "fr"][pLang.indexOfSelectedItem]; if v != (App["lang"] as? String ?? "") { App["lang"] = v; saveApp(); restartMonitor() } }
// A new language: a shell waits for this process to end, then opens the app again.
func restartMonitor() {
  let b = Bundle.main.bundlePath, app = b.hasSuffix(".app")
  let sh = "while kill -0 \(getpid()) 2>/dev/null; do sleep 0.2; done; " + (app ? "/usr/bin/open -a \"$0\"" : "\"$0\" >/dev/null 2>&1 &")
  let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/sh"); p.arguments = ["-c", sh, app ? b : (Bundle.main.executablePath ?? CommandLine.arguments[0])]
  do { try p.run() } catch { logError("restart: \(error.localizedDescription)") }
  NSApp.terminate(nil)
}
// One alarm row: [x] Alarm [10] min before the estimated end. The minutes also set when the advice turns to plugging in now.
let cbAlarm = checkbox(sv, L("set_alarm"), App["alarm"] as? Bool ?? true) { v in App["alarm"] = v; saveApp(); tick() }
let nMargin = NSTextField(frame: NSRect(x: 0, y: 0, width: 34, height: 22)); nMargin.alignment = .right; nMargin.font = .systemFont(ofSize: 13); sv.addSubview(nMargin)
let nFmt = NumberFormatter(); nFmt.minimum = 1; nFmt.maximum = 60; nFmt.allowsFloats = false; nMargin.formatter = nFmt; nMargin.integerValue = Int(marginMin)
let sMargin = NSStepper(frame: NSRect(x: 0, y: 0, width: 15, height: 22)); sMargin.minValue = 1; sMargin.maxValue = 60; sMargin.increment = 1; sMargin.integerValue = Int(marginMin); sv.addSubview(sMargin)
let lMargin = NSTextField(labelWithString: L("set_margin")); lMargin.font = cbAlarm.font; lMargin.textColor = .black; lMargin.sizeToFit(); sv.addSubview(lMargin)
func setMargin(_ m: Int) { let v = max(1, min(60, m)); nMargin.integerValue = v; sMargin.integerValue = v; App["margin"] = v; marginMin = Double(v); saveApp(); tick() }
on(sMargin) { setMargin(sMargin.integerValue) }; on(nMargin) { setMargin(nMargin.integerValue) }
let cbFull = checkbox(sv, L("set_full_sound"), App["fullSound"] as? Bool ?? true) { v in App["fullSound"] = v; saveApp() }
let cbLogin = checkbox(sv, L("set_login"), exists(AgentFile)) { v in setLogin(v) }
let lVerFull = label(sv, 12, 0, 396, 16, 11, false); lVerFull.textColor = .darkGray; lVerFull.stringValue = L("ver_full", AppVersion)
// ---- updates
// New versions come from the releases of github.com/jolavillette/battery-monitor: tag v<commits>, assets
// BatteryMonitor-mac-<version>.dmg, the Windows zip and SHA256SUMS. Two settings, both off by default: updCheck asks
// GitHub once a day, updInstall then installs a newer version by itself; Settings also has "Check now" and "Install vN".
// The last check and the last install are kept in update/latest.json and update/install.json. A development build (no
// commit count, or -dirty) is never replaced, and nothing installs during a calibration.
// An install downloads SHA256SUMS and the disk image, checks its SHA-256, copies the app out of it next to the running
// one (.BatteryMonitor-new.app) and checks its signature and version; then the two bundles swap names, a shell waits for
// this process to end, opens the new app (in the menu bar if the window was hidden) and removes the old bundle. An app
// that cannot replace itself (its folder is not writable, or it does not run from a .app) offers "Download vN": the
// release page in the browser.
let UpdRepo = "jolavillette/battery-monitor"
let UpdDir = P("update"), UpdFile = P("update/latest.json"), UpdInstFile = P("update/install.json")
var updInfo = readJsonDict(UpdFile), updInst = readJsonDict(UpdInstFile), updBusy = "", updTried = "", updNew = false
// [x] check every day; [x] install automatically; [Check now] [Install vN]; the state.
let cbUpd = checkbox(sv, L("upd_check"), appBool("updCheck")) { v in App["updCheck"] = v; saveApp(); updTick() }
let cbUpdAuto = checkbox(sv, L("upd_auto"), appBool("updInstall")) { v in App["updInstall"] = v; saveApp(); updTick() }
let bUpdChk = button(sv, 6, 0, 140, L("upd_now")) { App["updLast"] = iso(Date()); saveApp(); updCheck() }
let bUpdInst = button(sv, 150, 0, 140, "") { updInstall() }
let lUpd = label(sv, 12, 0, 396, 16, 12, false)
func versionCount(_ v: String) -> Int { let p = v.split(separator: "-"); return p.count >= 3 && !v.hasSuffix("-dirty") ? Int(p[1]) ?? 0 : 0 }
func updNum() -> Int { updInfo?["num"] as? Int ?? 0 }
// A check made before this process started whose newest release is below the running version: the app was installed
// since (by hand, or by an installer), so that result says nothing about this version. Checked again at once when the
// daily check is on (once: the request time, updLast, is then newer than the start), otherwise shown as not checked.
let UpdStart = Date()
func updStale() -> Bool {
  let n = versionCount(AppVersion); guard let u = updInfo, n > 0, (u["error"] as? String ?? "").isEmpty, updNum() < n else { return false }
  return (parseIso(u["checked"] as? String) ?? .distantPast) < UpdStart
}
func updNewer() -> Bool { let n = versionCount(AppVersion); return updInfo != nil && (updInfo?["error"] as? String ?? "").isEmpty && n > 0 && updNum() > n }
func updCanInstall() -> Bool { let b = Bundle.main.bundlePath; return b.hasSuffix(".app") && fm.isWritableFile(atPath: (b as NSString).deletingLastPathComponent) }
func httpGet(_ url: String, _ done: @escaping (Data?, String?) -> Void) {
  guard let u = URL(string: url) else { done(nil, "URL: " + url); return }
  var rq = URLRequest(url: u, timeoutInterval: 30); rq.setValue("BatteryMonitor/" + AppVersion, forHTTPHeaderField: "User-Agent")
  rq.setValue("application/vnd.github+json, */*", forHTTPHeaderField: "Accept")
  URLSession.shared.dataTask(with: rq) { d, r, e in
    let code = (r as? HTTPURLResponse)?.statusCode ?? 0, err = e?.localizedDescription ?? (code == 200 ? nil : "HTTP \(code)")
    DispatchQueue.main.async { done(err == nil ? d : nil, err) }
  }.resume()
}
func runTool(_ exe: String, _ args: [String]) -> String? {
  let p = Process(), pipe = Pipe(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args; p.standardOutput = pipe; p.standardError = pipe
  do { try p.run() } catch { return error.localizedDescription }
  let out = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
  return p.terminationStatus == 0 ? nil : (exe as NSString).lastPathComponent + ": " + (String(data: out, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
}
func updCheck() {
  if !updBusy.isEmpty { return }; updBusy = "check"; updShow()
  httpGet("https://api.github.com/repos/\(UpdRepo)/releases/latest") { d, err in
    var r: [String: Any] = ["checked": iso(Date()), "num": 0, "version": "", "dmg": "", "sums": "", "page": "https://github.com/\(UpdRepo)/releases", "error": ""]
    if let err = err { r["error"] = err }
    else if let d = d, let j = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] {
      let tag = j["tag_name"] as? String ?? "", num = tag.hasPrefix("v") ? Int(tag.dropFirst()) ?? 0 : 0; r["num"] = num
      if let h = j["html_url"] as? String { r["page"] = h }
      var ver = "", dmg = "", sums = ""
      for a in j["assets"] as? [[String: Any]] ?? [] {
        let nm = a["name"] as? String ?? "", url = a["browser_download_url"] as? String ?? ""
        if nm.hasPrefix("BatteryMonitor-mac-") && nm.hasSuffix(".dmg") { ver = String(nm.dropFirst(19).dropLast(4)); dmg = url } else if nm == "SHA256SUMS" { sums = url }
      }
      r["version"] = ver; r["dmg"] = dmg; r["sums"] = sums
      if num == 0 || dmg.isEmpty || versionCount(ver) != num { r["error"] = tag + ": " + L("upd_nopkg") } else if sums.isEmpty { r["error"] = tag + ": " + L("upd_nosums") }
    } else { r["error"] = L("upd_badjson") }
    try? fm.createDirectory(atPath: UpdDir, withIntermediateDirectories: true); writeJsonDict(UpdFile, r); updInfo = r; updBusy = ""; updTick()
  }
}
func updDone(_ step: String, _ ver: String, _ err: String) {
  let st: [String: Any] = ["step": step, "version": ver, "error": err, "t": iso(Date())]; try? fm.createDirectory(atPath: UpdDir, withIntermediateDirectories: true)
  writeJsonDict(UpdInstFile, st); updInst = st; if step == "failed" { logError("update: " + err) }
}
func updInstall() {
  guard updBusy.isEmpty, updNewer(), getState() == nil, let u = updInfo else { return }
  if !updCanInstall() { if let url = URL(string: u["page"] as? String ?? "") { NSWorkspace.shared.open(url) }; return }
  let ver = u["version"] as? String ?? "", name = "BatteryMonitor-mac-\(ver).dmg"
  func fail(_ m: String) { updBusy = ""; updDone("failed", ver, m); updTick() }
  updBusy = "install"; updShow()
  httpGet(u["sums"] as? String ?? "") { sd, e1 in
    guard let sd = sd, let sums = String(data: sd, encoding: .utf8) else { fail(e1 ?? "SHA256SUMS"); return }
    var want = ""
    for line in sums.split(separator: "\n") { let f = line.split(separator: " "); if f.count == 2 && (f[1] == name || f[1] == "*" + name) { want = f[0].lowercased() } }
    httpGet(u["dmg"] as? String ?? "") { dd, e2 in
      guard let dd = dd else { fail(e2 ?? name); return }
      let got = SHA256.hash(data: dd).map { String(format: "%02x", $0) }.joined()
      if want.isEmpty || got != want { fail(L("upd_badsum")); return }
      DispatchQueue.global().async {
        let e3 = updUnpack(dd, name, ver)
        DispatchQueue.main.async {
          if let m = e3 { fail(m) }
          else if getState() != nil {   // a calibration started meanwhile: tried again after it
            removeFile((Bundle.main.bundlePath as NSString).deletingLastPathComponent + "/.BatteryMonitor-new.app"); updBusy = ""; updTried = ""; updTick()
          } else { updSwap(ver) }
        }
      }
    }
  }
}
// Off the main thread: the checked disk image into .BatteryMonitor-new.app next to the running app, checked.
func updUnpack(_ data: Data, _ name: String, _ ver: String) -> String? {
  let dmg = UpdDir + "/" + name, mp = UpdDir + "/mnt", cur = Bundle.main.bundlePath
  let fresh = (cur as NSString).deletingLastPathComponent + "/.BatteryMonitor-new.app"
  try? fm.createDirectory(atPath: mp, withIntermediateDirectories: true)
  do { try data.write(to: URL(fileURLWithPath: dmg)) } catch { return error.localizedDescription }
  defer { removeFile(dmg) }
  if exists(mp + "/BatteryMonitor.app") { _ = runTool("/usr/bin/hdiutil", ["detach", "-quiet", "-force", mp]) }   // left by an earlier try
  if let e = runTool("/usr/bin/hdiutil", ["attach", "-quiet", "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", mp, dmg]) { return e }
  defer { _ = runTool("/usr/bin/hdiutil", ["detach", "-quiet", "-force", mp]) }
  removeFile(fresh)
  if let e = runTool("/usr/bin/ditto", [mp + "/BatteryMonitor.app", fresh]) { removeFile(fresh); return e }
  if let e = runTool("/usr/bin/codesign", ["--verify", "--strict", fresh]) { removeFile(fresh); return e }
  if NSDictionary(contentsOfFile: fresh + "/Contents/Info.plist")?["CFBundleShortVersionString"] as? String != ver { removeFile(fresh); return L("upd_badpkg") }
  return nil
}
func updSwap(_ ver: String) {
  let cur = Bundle.main.bundlePath, dir = (cur as NSString).deletingLastPathComponent
  let fresh = dir + "/.BatteryMonitor-new.app", old = dir + "/.BatteryMonitor-old.app"
  removeFile(old)
  do { try fm.moveItem(atPath: cur, toPath: old); try fm.moveItem(atPath: fresh, toPath: cur) }
  catch { if !exists(cur) { try? fm.moveItem(atPath: old, toPath: cur) }; removeFile(fresh); updBusy = ""; updDone("failed", ver, error.localizedDescription); updTick(); return }
  updDone("done", ver, "")
  let hidden = !form.isVisible
  let sh = "while kill -0 \(getpid()) 2>/dev/null; do sleep 0.3; done; /usr/bin/open " + (hidden ? "-g " : "") + "-a \"$0\"" + (hidden ? " --args --tray" : "") + "; rm -rf \"$1\""
  let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/sh"); p.arguments = ["-c", sh, cur, old]
  do { try p.run() } catch { logError("update: relaunch: \(error.localizedDescription)") }
  NSApp.terminate(nil)
}
// At each sample: the daily check, the automatic install (one try per version and run, none after a failed install of
// that version), then the state shown.
func updTick() {
  if OptShot == nil && OptReplay == nil && updBusy.isEmpty {
    if appBool("updCheck") {
      let last = parseIso(App["updLast"] as? String) ?? .distantPast
      if Date() < last || Date().timeIntervalSince(last) >= 86400 || (updStale() && last < UpdStart) { App["updLast"] = iso(Date()); saveApp(); updCheck(); return }
    }
    let ver = updInfo?["version"] as? String ?? ""
    if appBool("updCheck") && appBool("updInstall") && updNewer() && !updFailed() && updCanInstall() && getState() == nil && updTried != ver { updTried = ver; updInstall(); return }
  }
  updShow()
}
func updFailed() -> Bool { updNewer() && updInst?["step"] as? String == "failed" && updInst?["version"] as? String == updInfo?["version"] as? String }
func updShow() {
  let u = updInfo, mine = versionCount(AppVersion), new = updNewer(), cal = getState() != nil, num = updNum(), err = u?["error"] as? String ?? ""
  let checked = parseIso(u?["checked"] as? String)
  var t = ""
  if updBusy == "install" { t = L("upd_dl", num) } else if updBusy == "check" { t = L("upd_checking") } else if updFailed() { t = L("upd_fail", updInst?["error"] as? String ?? "") }
  else if updInst?["step"] as? String == "done", mine > 0, versionCount(updInst?["version"] as? String ?? "") == mine,
          (parseIso(updInst?["t"] as? String) ?? .distantPast) > (checked ?? .distantPast) { t = L("upd_done", mine) }
  else if u == nil || updStale() { t = L("upd_never") } else if !err.isEmpty { t = L("upd_err", err) } else if mine == 0 { t = L("upd_dev", num) }
  else if new && cal { t = L("upd_cal", num) } else if new { t = L("upd_avail", num) } else { t = L("upd_latest", max(num, mine), stamp(checked ?? Date(), "dd/MM HH:mm")) }
  lUpd.stringValue = t; updNew = new; bUpdInst.isHidden = !new; bUpdInst.isEnabled = updBusy.isEmpty && !cal
  bUpdInst.title = L(updCanInstall() ? "upd_install" : "upd_download", num); bUpdChk.isEnabled = updBusy.isEmpty; cbUpdAuto.isEnabled = appBool("updCheck")
  setLayout()
}
// The rows under the paragraph follow its height: the window grows or shrinks with them.
func detLayout() {
  let t = [lT, lN].filter { !$0.isEmpty }.joined(separator: "\n\n"); if lInfo.stringValue != t { lInfo.stringValue = t }
  lInfo.frame.size.height = fitHeight(lInfo)
  var y = lInfo.frame.maxY + 6; bCal.frame.origin.y = y; bCur.frame.origin.y = y; bSet.frame.origin.y = y; y += 40
  if pDet.frame.height != y { pDet.frame.size.height = y }
  setContentHeight(form, appBool("details") ? 132 + y : 132)
}
func setLayout() {
  var y: CGFloat = 16; lLang.frame.origin = NSPoint(x: 12, y: y + 4); pLang.frame.origin = NSPoint(x: lLang.frame.maxX + 8, y: y); y += 40
  cbAlarm.frame.origin = NSPoint(x: 10, y: y + 2); nMargin.frame.origin = NSPoint(x: cbAlarm.frame.maxX + 4, y: y)
  sMargin.frame.origin = NSPoint(x: nMargin.frame.maxX + 1, y: y); lMargin.frame.origin = NSPoint(x: sMargin.frame.maxX + 4, y: y + 3); y += 30
  cbFull.frame.origin = NSPoint(x: 10, y: y); y += 24; cbLogin.frame.origin = NSPoint(x: 10, y: y); y += 36
  cbUpd.frame.origin = NSPoint(x: 10, y: y); y += 24; cbUpdAuto.frame.origin = NSPoint(x: 28, y: y); y += 26
  bUpdChk.frame.origin.y = y; bUpdInst.frame.origin.y = y; y += 36
  lUpd.frame.size.height = fitHeight(lUpd); lUpd.frame.origin = NSPoint(x: 12, y: y); y += lUpd.frame.height + 12
  lVerFull.frame.origin = NSPoint(x: 12, y: y); y += 26
  setContentHeight(sform, y)
}
func showDetails() { pDet.isHidden = !appBool("details"); setLink(lnk, L(appBool("details") ? "details_hide" : "details_show")); detLayout() }
// Login item: a launch agent that opens the app at each login, hidden in the menu bar.
func setLogin(_ onOff: Bool) {
  if onOff {
    let path = Bundle.main.bundlePath
    let args = path.hasSuffix(".app") ? ["/usr/bin/open", "-g", "-a", path, "--args", "--tray"] : [Bundle.main.executablePath ?? CommandLine.arguments[0], "--tray"]
    try? fm.createDirectory(atPath: (AgentFile as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    (["Label": AgentLabel, "ProgramArguments": args, "RunAtLoad": true, "LimitLoadToSessionType": "Aqua"] as NSDictionary).write(toFile: AgentFile, atomically: true)
  } else { removeFile(AgentFile) }
}

// ---- calibration window
var cformView: Flipped! = nil
let calWin = makeWindow(L("cal_title"), 560, 342, onClose: { w in
  // Closing the calibration window, however it is closed, cancels the calibration.
  let st = getState(), running = st != nil; if running { clearState(); learnCancelled(st) }; resultText = nil
  w.orderOut(nil); if running { _ = alert(L("cancelled"), L("cal_title")) }; return false })
cform = calWin.0; cformView = calWin.1
let cH = label(cformView, 14, 12, 532, 24, 16, true), cT = label(cformView, 14, 44, 532, 176, 13, false), cL = label(cformView, 14, 222, 532, 60, 13, false)
let cStart = button(cformView, 8, 290, 250, L("btn_start")) { setState("charge"); calRefresh() }
// Not waiting for the full charge: the user is told what a calibration from a lower level changes, and the run is partial.
let cNow = button(cformView, 8, 290, 250, L("btn_now")) {
  if alert(L("now_q", Int(batteryPct())), L("cal_title"), buttons: [L("yes"), L("no")], warn: true) != 0 { return }
  setState("ready", ["partial": true]); calRefresh() }
let cCancel = button(cformView, 330, 290, 222, L("btn_cancel")) { cform.performClose(nil) }
func calLayout() {
  for l in [cH, cT, cL] { l.frame.size.height = fitHeight(l) }
  cT.frame.origin.y = cH.frame.maxY + 10
  cL.frame.origin.y = cT.frame.maxY + (cL.stringValue.isEmpty ? 0 : 10)
  let y = max(cL.frame.maxY, cT.frame.maxY) + 14; for b in [cStart, cNow, cCancel] { b.frame.origin.y = y }
  setContentHeight(cform, y + 44)
}
func calButtons(start: Bool, now: Bool, cancel: String) { cStart.isHidden = !start; cNow.isHidden = !now; cCancel.title = L(cancel) }
func calIntro() { cH.stringValue = L("s0"); cT.stringValue = L("s0_txt"); cL.stringValue = ""; calButtons(start: true, now: false, cancel: "btn_close"); calLayout() }
func calStep(_ s: Sample?) {
  if let r = resultText { cH.stringValue = L("s4"); cT.stringValue = r; cL.stringValue = ""; calButtons(start: false, now: false, cancel: "btn_close"); calLayout(); return }
  guard let st = getState(), let step = st["step"] as? String else { calIntro(); return }
  calButtons(start: false, now: false, cancel: "btn_cancel")
  switch step {
  case "charge":
    cH.stringValue = L("s1"); cT.stringValue = L("s1_txt"); cL.stringValue = L("s1_live", s?.Ac == true ? "OK" : "-", s?.Pc ?? 0); cNow.isHidden = false
    if acState == "full", let s = s { setState("ready", ["full_V": r2(s.V)]); calStep(s); return }   // same test as the green main window; its voltage is learned
  case "ready":
    cH.stringValue = L("s2"); cT.stringValue = L("s2_txt"); cL.stringValue = ""
    if let s = s, !s.Ac && s.Dis {
      writeText(RunFile, "time,voltage_V,discharge_W,rem_Wh,pct\n")
      var ex: [String: Any] = ["start": iso(Date())]; if st["partial"] as? Bool == true { ex["start_pct"] = batteryPct() }
      setState("recording", ex); calStep(s); return }
  case "recording":
    cH.stringValue = L("s3"); cT.stringValue = L("s3_txt")
    var pts = runPoints()
    // The Mac slept since the last point: the end of the battery (it records it), or a sleep with the lid closed (the
    // recording goes on, the gap counted from the gauge).
    if let s = s, let lp = pts.last, s.T.timeIntervalSince(lp.T) > GapSec, endAfter(lp.T) { finishNow(); return }
    if let s = s, !s.Ac { appendText(RunFile, String(format: "%@,%.3f,%.2f,%.3f,%.0f\n", stamp(s.T, "yyyy-MM-dd HH:mm:ss"), s.V, s.Pd, s.Rem, s.Pct)); pts = runPoints() }
    let wh = cumEnergy(pts).last ?? 0
    let since = pts.first.map { Fmt(Date().timeIntervalSince($0.T) / 60) } ?? Fmt(0)
    cL.stringValue = L("s3_live", since, s?.V ?? 0, s?.Pd ?? 0, wh)
    if s?.Ac == true { cL.stringValue = L("s3_plugged") }
  default: break
  }
  calLayout()
}
func finishNow() {
  resultText = finishCalibration(); cal = loadCalibration(); startLearn()
  showNote(); cform.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); calStep(nil)
}
func openCalibration() { cform.center(); cform.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); if getState() != nil || resultText != nil { calStep(readBattery()) } else { calIntro() } }
func calRefresh() { if cform.isVisible || OptShot != nil { if getState() != nil || resultText != nil { calStep(readBattery()) } } }

// ---- curves window: one day of the app's log (voltage, discharge and charge power), and the battery by energy stored
// (the discharge voltage of each calibration and the combined one; the charge power learned, each and combined), with
// a few lines under the chart that say how to read it.
// A series without a name has no legend entry (the charge curves of a calibration share its colour and date). dash: the
// line's dash pattern (empty: solid); third: on a third value axis, right of the second.
final class Series { let name: String; let x: [Double]; let y: [Double]; let color: NSColor; let width: CGFloat; let right: Bool; let dash: [CGFloat]; let third: Bool
  init(_ n: String, _ x: [Double], _ y: [Double], _ c: NSColor, _ w: CGFloat, _ r: Bool, dash d: [CGFloat] = [], third t: Bool = false) {
    name = n; self.x = x; self.y = y; color = c; width = w; right = r && !t; dash = d; third = t } }
// Line chart: legend on top, grid, round axis steps, a second value axis on the right, time axis in HH:mm (X in days).
final class ChartView: NSView {
  override var isFlipped: Bool { true }
  var series: [Series] = []; var xIsTime = false, yFromZero = false, y2FromZero = false, y3FromZero = false; var xMin = Double.nan, xMax = Double.nan
  var yMinSpan = 0.0   // least span of the left axis
  // The present state: a vertical line at nowX with its label, and a dot per value (axis 0 left, 1 right, 2 third).
  var nowX = Double.nan, nowText = "", dots: [(axis: Int, y: Double, color: NSColor)] = []
  var xTitle = "", yTitle = "", y2Title = "", y3Title = "", message = ""
  let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.black]
  func clear() { series = []; nowX = .nan; nowText = ""; dots = []; xIsTime = false; yFromZero = false; y2FromZero = false; y3FromZero = false; xMin = .nan; xMax = .nan; yMinSpan = 0; xTitle = ""; yTitle = ""; y2Title = ""; y3Title = ""; message = ""; needsDisplay = true }
  static func step(_ span: Double, _ n: Double) -> Double { if span <= 0 { return 1 }; let raw = span / n, mag = pow(10, floor(log10(raw))), f = raw / mag; return (f < 1.5 ? 1 : f < 3 ? 2 : f < 7 ? 5 : 10) * mag }
  static func timeStep(_ days: Double, _ n: Double) -> Double { let raw = days * 1440 / n; for x in [5.0, 10, 15, 30, 60, 120, 180, 360, 720] where x >= raw { return x / 1440 }; return 1 }
  static func decimals(_ step: Double) -> Int { step >= 1 ? 0 : min(6, max(1, Int(ceil(-log10(step) - 1e-9)))) }
  func size(_ s: String) -> NSSize { (s as NSString).size(withAttributes: attrs) }
  func text(_ s: String, _ x: CGFloat, _ y: CGFloat) { (s as NSString).draw(at: NSPoint(x: x, y: y), withAttributes: attrs) }
  // Value range of an axis: 0 left, 1 right, 2 third.
  func range(_ axis: Int) -> (Double, Double) {
    var lo = Double.greatestFiniteMagnitude, hi = -Double.greatestFiniteMagnitude
    for s in series where (s.third ? 2 : s.right ? 1 : 0) == axis { for v in s.y where !v.isNaN { lo = min(lo, v); hi = max(hi, v) } }
    if lo <= hi { for d in dots where d.axis == axis { lo = min(lo, d.y); hi = max(hi, d.y) } }
    if lo > hi { lo = 0; hi = 1 }; if [yFromZero, y2FromZero, y3FromZero][axis] && lo > 0 { lo = 0 }
    if axis == 0 && hi - lo < yMinSpan { let m = (lo + hi) / 2; lo = m - yMinSpan / 2; hi = m + yMinSpan / 2 }
    if hi - lo < 1e-9 { hi = lo + 1 }; return (lo, hi)
  }
  static func snap(_ lo: inout Double, _ hi: inout Double, _ st: Double) { lo = floor(lo / st + 1e-9) * st; hi = ceil(hi / st - 1e-9) * st; if hi <= lo { hi = lo + st } }
  override func draw(_ dirty: NSRect) {
    NSColor.white.setFill(); bounds.fill()
    let lh = size("Hg").height, W0 = bounds.width, H0 = bounds.height
    if series.isEmpty { if !message.isEmpty { text(message, (W0 - size(message).width) / 2, 12) }; return }
    var lx: CGFloat = 10, ly: CGFloat = 6; var hasRight = false, hasThird = false
    for s in series {
      if s.right { hasRight = true }; if s.third { hasThird = true }; if s.name.isEmpty { continue }
      let tw = size(s.name).width; if lx > 10 && lx + 24 + tw > W0 - 10 { lx = 10; ly += lh + 2 }
      let p = NSBezierPath(); p.move(to: NSPoint(x: lx, y: ly + lh / 2)); p.line(to: NSPoint(x: lx + 18, y: ly + lh / 2)); p.lineWidth = max(2, s.width)
      if !s.dash.isEmpty { p.setLineDash(s.dash, count: s.dash.count, phase: 0) }; s.color.setStroke(); p.stroke()
      text(s.name, lx + 22, ly); lx += 22 + tw + 14
    }
    var x0 = Double.greatestFiniteMagnitude, x1 = -Double.greatestFiniteMagnitude
    for s in series { for v in s.x { x0 = min(x0, v); x1 = max(x1, v) } }
    if !xMin.isNaN { x0 = xMin }; if !xMax.isNaN { x1 = xMax }; if xIsTime && x1 - x0 < 1.0 / 24 { x1 = x0 + 1.0 / 24 }; if x1 - x0 < 1e-9 { x1 = x0 + 1 }
    let xs = xIsTime ? ChartView.timeStep(x1 - x0, 8) : ChartView.step(x1 - x0, 8)
    if !xIsTime { var a = x0, b = x1; ChartView.snap(&a, &b, xs); if xMin.isNaN { x0 = a }; if xMax.isNaN { x1 = b } }
    var (y0, y1) = range(0); let ys = ChartView.step(y1 - y0, 6); ChartView.snap(&y0, &y1, ys)
    var r0 = 0.0, r1 = 1.0, rs = 1.0; if hasRight { (r0, r1) = range(1); rs = ChartView.step(r1 - r0, 6); ChartView.snap(&r0, &r1, rs) }
    var t0 = 0.0, t1 = 1.0, ts = 1.0; if hasThird { (t0, t1) = range(2); ts = ChartView.step(t1 - t0, 6); ChartView.snap(&t0, &t1, ts) }
    let dy = ChartView.decimals(ys), dr = ChartView.decimals(rs), dt = ChartView.decimals(ts), dx = ChartView.decimals(xs)
    let yl = max(size(num(y0, dy)).width, size(num(y1, dy)).width), rl = hasRight ? max(size(num(r0, dr)).width, size(num(r1, dr)).width) : 0
    let tl = hasThird ? max(size(num(t0, dt)).width, size(num(t1, dt)).width) : 0
    // Right of the plot: the second axis (labels, then its title), then the third.
    let r1w = hasRight ? 6 + rl + (y2Title.isEmpty ? 0 : lh + 4) : 0, r3w = hasThird ? 6 + tl + (y3Title.isEmpty ? 0 : lh + 4) : 0
    let left = 8 + (yTitle.isEmpty ? 0 : lh + 4) + yl + 6, right = W0 - 10 - (hasRight || hasThird ? r1w + r3w : 6)
    let top = ly + lh + 12, bottom = H0 - 8 - lh - 4 - (xTitle.isEmpty ? 0 : lh + 4)
    if right - left < 40 || bottom - top < 40 { return }
    let W = right - left, H = bottom - top
    let grid = NSColor(white: 0.86, alpha: 1)
    func hline(_ y: CGFloat) { let p = NSBezierPath(); p.move(to: NSPoint(x: left, y: y)); p.line(to: NSPoint(x: right, y: y)); p.lineWidth = 1; grid.setStroke(); p.stroke() }
    var k = 0.0
    while y0 + k * ys <= y1 + ys / 2 { let v = y0 + k * ys; let y = bottom - CGFloat((v - y0) / (y1 - y0)) * H; hline(y); let s = num(v, dy); let m = size(s); text(s, left - 4 - m.width, y - m.height / 2); k += 1 }
    if hasRight { k = 0; while r0 + k * rs <= r1 + rs / 2 { let v = r0 + k * rs; let y = bottom - CGFloat((v - r0) / (r1 - r0)) * H; let s = num(v, dr); text(s, right + 4, y - size(s).height / 2); k += 1 } }
    if hasThird { k = 0; while t0 + k * ts <= t1 + ts / 2 { let v = t0 + k * ts; let y = bottom - CGFloat((v - t0) / (t1 - t0)) * H; let s = num(v, dt); text(s, right + r1w + 4, y - size(s).height / 2); k += 1 } }
    let xa = ceil(x0 / xs - 1e-9) * xs; k = 0
    while xa + k * xs <= x1 + xs * 1e-6 {
      let v = xa + k * xs; let x = left + CGFloat((v - x0) / (x1 - x0)) * W
      let p = NSBezierPath(); p.move(to: NSPoint(x: x, y: top)); p.line(to: NSPoint(x: x, y: bottom)); grid.setStroke(); p.stroke()
      let s = xIsTime ? hhmm(Date(timeIntervalSinceReferenceDate: v * 86400)) : num(v, dx); text(s, x - size(s).width / 2, bottom + 3); k += 1
    }
    NSColor.gray.setStroke(); NSBezierPath(rect: NSRect(x: left, y: top, width: W, height: H)).stroke()
    if !xTitle.isEmpty { text(xTitle, left + (W - size(xTitle).width) / 2, bottom + 4 + lh + 2) }
    let ctx = NSGraphicsContext.current!.cgContext
    if !yTitle.isEmpty { ctx.saveGState(); ctx.translateBy(x: 8, y: top + (H + size(yTitle).width) / 2); ctx.rotate(by: -.pi / 2); text(yTitle, 0, 0); ctx.restoreGState() }
    if hasRight && !y2Title.isEmpty { ctx.saveGState(); ctx.translateBy(x: right + r1w, y: top + (H - size(y2Title).width) / 2); ctx.rotate(by: .pi / 2); text(y2Title, 0, 0); ctx.restoreGState() }
    if hasThird && !y3Title.isEmpty { ctx.saveGState(); ctx.translateBy(x: right + r1w + r3w, y: top + (H - size(y3Title).width) / 2); ctx.rotate(by: .pi / 2); text(y3Title, 0, 0); ctx.restoreGState() }
    NSGraphicsContext.saveGraphicsState(); NSBezierPath(rect: NSRect(x: left, y: top, width: W + 1, height: H + 1)).addClip()
    for s in series {
      let lo = s.third ? t0 : s.right ? r0 : y0, hi = s.third ? t1 : s.right ? r1 : y1; let p = NSBezierPath(); p.lineWidth = s.width; p.lineJoinStyle = .round; var pen = false
      if !s.dash.isEmpty { p.setLineDash(s.dash, count: s.dash.count, phase: 0) }
      for i in 0..<s.x.count { if s.y[i].isNaN { pen = false; continue }
        let pt = NSPoint(x: left + CGFloat((s.x[i] - x0) / (x1 - x0)) * W, y: bottom - CGFloat((s.y[i] - lo) / (hi - lo)) * H)
        if pen { p.line(to: pt) } else { p.move(to: pt); pen = true } }
      s.color.setStroke(); p.stroke()
    }
    NSGraphicsContext.restoreGraphicsState()
    if !nowX.isNaN && nowX >= x0 && nowX <= x1 {
      let nx = left + CGFloat((nowX - x0) / (x1 - x0)) * W, l = NSBezierPath(); l.move(to: NSPoint(x: nx, y: top)); l.line(to: NSPoint(x: nx, y: bottom)); l.lineWidth = 1
      NSColor(white: 0.43, alpha: 1).setStroke(); l.stroke()
      let m = size(nowText), tx = nx + 8 + m.width > right ? nx - 8 - m.width : nx + 8, ty = bottom - m.height - 6
      NSColor(white: 1, alpha: 0.88).setFill(); NSBezierPath(rect: NSRect(x: tx - 2, y: ty, width: m.width + 4, height: m.height)).fill(); text(nowText, tx, ty)
      for d in dots { if d.axis == 1 && !hasRight || d.axis == 2 && !hasThird { continue }
        let (lo, hi) = d.axis == 2 ? (t0, t1) : d.axis == 1 ? (r0, r1) : (y0, y1), dy = bottom - CGFloat((d.y - lo) / (hi - lo)) * H
        NSColor.white.setFill(); NSBezierPath(ovalIn: NSRect(x: nx - 7, y: dy - 7, width: 14, height: 14)).fill()
        d.color.setFill(); NSBezierPath(ovalIn: NSRect(x: nx - 5, y: dy - 5, width: 10, height: 10)).fill() }
    }
  }
}
var gSel: NSPopUpButton! = nil, chart: ChartView! = nil, gExpl: NSTextField! = nil, gView: NSView! = nil
var curItems: [(String, String, Date?)] = []
func curvesForm() {
  if gform != nil { return }
  let (w, v) = makeWindow(L("cur_title"), 900, 560, resizable: true, onClose: { w in w.orderOut(nil); return false })
  w.minSize = NSSize(width: 520, height: 320); gform = w
  gSel = NSPopUpButton(frame: NSRect(x: 8, y: 8, width: 460, height: 28)); v.addSubview(gSel)
  chart = ChartView(frame: NSRect(x: 10, y: 44, width: 880, height: 404)); chart.autoresizingMask = [.width, .height]; v.addSubview(chart)
  gExpl = label(v, 14, 454, 872, 100, 12, false); gExpl.autoresizingMask = [.width, .minYMargin]; gView = v
  on(gSel) { showCurves() }
}
// One day of the app's log: T, V, Pd, Pc.
func dayPoints(_ file: String, _ day: Date) -> [(T: Date, V: Double, Pd: Double, Pc: Double)] {
  guard let text = readText(file) else { return [] }
  return text.split(separator: "\n").dropFirst().compactMap { line in
    let a = line.split(separator: ","); if a.count != 5 { return nil }
    guard let t = dfmt("yyyy-MM-dd HH:mm:ss").date(from: dayStr(day) + " " + a[0]), let v = Double(a[1]), let pd = Double(a[2]), let pc = Double(a[3]), pd <= 150, pc <= 150 else { return nil }
    return (t, v, pd, pc)
  }
}
// The battery now on the battery chart: a line at the energy left and a dot at each value measured (the voltage; in
// charge the power and the current too), beside the means and not placed on them. nowV, nowPc: set by tick.
var nowV = 0.0, nowPc = 0.0
func showNow() {
  guard gform != nil, curItems.indices.contains(gSel.indexOfSelectedItem), curItems[gSel.indexOfSelectedItem].0 == "bat" else { return }
  chart.nowX = .nan; chart.nowText = ""; chart.dots = []; chart.needsDisplay = true
  guard cal != nil, let wh = acWh, nowV > 0 else { return }
  chart.nowX = wh
  if nowPc >= 0.3 {
    chart.nowText = L("cur_now_ch", wh, nowV, nowPc, nowPc / nowV)
    chart.dots = [(1, nowPc, rgb(60, 140, 235)), (2, nowPc / nowV, rgb(0, 150, 136)), (0, nowV, rgb(200, 60, 60))]
  } else { chart.nowText = L("cur_now", wh, nowV); chart.dots = [(0, nowV, rgb(45, 45, 45))] }
}
func showCurves() {
  chart.clear()
  let it = curItems[max(0, gSel.indexOfSelectedItem)]
  if it.0 == "day" {
    let p = dayPoints(it.1, it.2!)
    if !p.isEmpty {
      // No line across a gap in the log (the Mac asleep or off): the battery's state meanwhile is unknown.
      var xs: [Double] = [], vs: [Double] = [], pds: [Double] = [], pcs: [Double] = []
      for i in p.indices { let x = p[i].T.timeIntervalSinceReferenceDate / 86400
        if i > 0 && p[i].T.timeIntervalSince(p[i - 1].T) > GapSec { xs.append(x); vs.append(.nan); pds.append(.nan); pcs.append(.nan) }
        xs.append(x); vs.append(p[i].V); pds.append(p[i].Pd); pcs.append(p[i].Pc) }
      chart.series.append(Series(L("cur_v"), xs, vs, dark, 2, false))
      chart.series.append(Series(L("cur_pd"), xs, pds, rgb(240, 150, 30), 1, true))
      chart.series.append(Series(L("cur_pc"), xs, pcs, rgb(60, 140, 235), 1, true))
      // A day on mains with the battery at rest moves by a few mV: the voltage axis spans 1 V at least, so such a day
      // reads flat instead of magnifying the reading's noise.
      chart.xIsTime = true; chart.yMinSpan = 1; chart.xTitle = L("cur_time"); chart.yTitle = L("cur_v"); chart.y2Title = L("cur_w") }
  } else {
    // The curves in use, each the mean of the app's measurements: discharge and charge voltage, charge power and current
    // (steps of the share of the usable capacity, as Wh of the capacity in use; the steps never seen (-2) are not drawn).
    // The charge power drawn is the current times the voltage, step by step, so the three charge curves come from the
    // same charges. charge_W, the power profile of the time to full, is not drawn: it keeps only the steps where the
    // battery sets the power, made non-increasing, and the charges it averages are not the same ones.
    let cap = cal?.energy_Wh ?? loadHistory().last(where: { $0.battery == batteryId() })?.energy_Wh ?? 0
    // The mean charge power (dashes, right scale), current (dots, third scale) and voltage (solid, left scale) as Wh of the
    // capacity in use.
    func prof(_ name: String, _ p: [Double], _ col: NSColor, amps: Bool) {
      let n = Double(p.count), ks = p.indices.filter { p[$0] >= 0 }; if ks.isEmpty || cap <= 0 { return }
      chart.series.append(Series(name, ks.map { (Double($0) + 0.5) / n * cap }, ks.map { p[$0] }, col, 3, true, dash: amps ? [2, 3] : [6, 4], third: amps)) }
    if let c = cal { chart.series.append(Series(L("cur_vdis"), c.curve.map { $0[1] }, c.curve.map { $0[0] }, dark, 3, false)) }
    if let cv = cal?.charge_V, cap > 0 { let n = Double(cv.count), ks = cv.indices.filter { cv[$0] >= 0 }
      if !ks.isEmpty { chart.series.append(Series(L("cur_vchg"), ks.map { (Double($0) + 0.5) / n * cap }, ks.map { cv[$0] }, rgb(200, 60, 60), 3, false)) } }
    if let ca = cal?.charge_A, let cv = cal?.charge_V, ca.count == cv.count {
      prof(L("cur_wchg"), ca.indices.map { ca[$0] >= 0 && cv[$0] >= 0 ? r2(ca[$0] * cv[$0]) : -2 }, rgb(60, 140, 235), amps: false) }
    if let ca = cal?.charge_A { prof(L("cur_achg"), ca, rgb(0, 150, 136), amps: true) }
    chart.xMin = 0; chart.y2FromZero = true; chart.y3FromZero = true; chart.xTitle = L("cur_ewh"); chart.yTitle = L("cur_v"); chart.y2Title = L("cur_w"); chart.y3Title = L("cur_a")
    if !chart.series.isEmpty { showNow() }
  }
  gExpl.stringValue = chart.series.isEmpty ? "" : L(it.0 == "day" ? "cur_x_day" : "cur_x_bat")
  if chart.series.isEmpty { chart.message = L("cur_none") }; chart.needsDisplay = true
}
func curvesOpen() {
  // The battery chart first (the one opened), then the days, newest first.
  curvesForm(); curItems = [("bat", "", nil)]; var names: [String] = [L("cur_bat")]
  let df = DateFormatter(); df.locale = Locale(identifier: lang == "fr" ? "fr_FR" : "en_US"); df.dateStyle = .short
  let files = ((try? fm.contentsOfDirectory(atPath: LogDir)) ?? []).filter { $0.hasPrefix("battery-") && $0.hasSuffix(".csv") }.sorted(by: >)
  for f in files { if let d = dfmt("yyyyMMdd").date(from: String(f.dropFirst(8).prefix(8))) { curItems.append(("day", LogDir + "/" + f, d)); names.append(L("cur_day", df.string(from: d))) } }
  gSel.removeAllItems(); gSel.addItems(withTitles: names); gSel.selectItem(at: 0); showCurves()
  if OptShot == nil { gform!.center(); gform!.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true) }
}

// ---- alarm window
let (aform, av) = makeWindow(L("alarm_title"), 520, 200, closable: false, minimizable: false)
aform.level = .floating
let aBig = label(av, 12, 14, 496, 50, 32, true); aBig.stringValue = L("alarm_big"); aBig.alignment = .center
let aSmall = label(av, 12, 74, 496, 54, 14, false); aSmall.alignment = .center
var snoozeUntil = Date.distantPast, alarmAck = false, flash = false, lastBeep = Date.distantPast
func alarmHide() { atimer?.invalidate(); atimer = nil; aform.orderOut(nil) }
_ = button(av, 60, 150, 200, L("alarm_snooze")) { snoozeUntil = Date().addingTimeInterval(300); alarmHide() }
_ = button(av, 270, 150, 190, L("alarm_ok")) { alarmAck = true; alarmHide() }
var atimer: Timer? = nil
func alarmFlash() {
  flash.toggle(); aform.backgroundColor = flash ? rgb(230, 40, 40) : rgb(255, 210, 210); aBig.textColor = flash ? .white : rgb(139, 0, 0)
  if Date().timeIntervalSince(lastBeep) >= 4 { (NSSound(named: "Sosumi") ?? NSSound(named: "Basso"))?.play(); lastBeep = Date() }
}
func alarmShow(_ e: Est) {
  aSmall.stringValue = L("alarm_small", hhmm(e.Cut), Fmt(e.Min))
  if !aform.isVisible { aform.center(); aform.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); atimer = Timer.scheduledTimer(withTimeInterval: 0.7, repeats: true) { _ in alarmFlash() } }
}
func fullSound() { var k = 0; func one() { (NSSound(named: "Glass") ?? NSSound(named: "Ping"))?.play() }; one(); Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { t in one(); k += 1; if k >= 3 { t.invalidate() } } }

// ---- menu bar: the icon is a battery filled to the level, in the window's colour (blue while charging, grey when the
// level is unknown); its tooltip repeats the two big lines. Click: window shown or hidden; right click: menu.
var statusItem: NSStatusItem? = nil
let tmenu = NSMenu()
let miVer = tmenu.addItem(withTitle: L("title") + " " + AppVersion, action: nil, keyEquivalent: ""); miVer.isEnabled = false
tmenu.addItem(.separator())
let miShow = NSMenuItem(title: L("tray_show"), action: nil, keyEquivalent: ""); on(miShow) { showMain() }; tmenu.addItem(miShow)
let miQuit = NSMenuItem(title: L("tray_quit"), action: nil, keyEquivalent: ""); on(miQuit) { NSApp.terminate(nil) }; tmenu.addItem(miQuit)
func showMain() { form.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true) }
if OptShot == nil && OptReplay == nil {
  let si = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength); statusItem = si
  if let b = si.button {
    b.image = trayImage(nil, "grey"); b.sendAction(on: [.leftMouseUp, .rightMouseUp])
    on(b) {
      let ev = NSApp.currentEvent
      if ev?.type == .rightMouseUp || ev?.modifierFlags.contains(.control) == true { si.menu = tmenu; si.button?.performClick(nil); si.menu = nil }
      else if form.isVisible { form.orderOut(nil) } else { showMain() }
    }
  }
}
var popover: NSPopover? = nil
func trayHint(_ text: String, _ seconds: Double) {
  guard let b = statusItem?.button else { return }
  let l = NSTextField(wrappingLabelWithString: text); l.frame = NSRect(x: 12, y: 10, width: 300, height: 10); l.frame.size.height = fitHeight(l)
  let v = NSView(frame: NSRect(x: 0, y: 0, width: 324, height: l.frame.height + 20)); v.addSubview(l)
  let vc = NSViewController(); vc.view = v; let p = NSPopover(); p.contentViewController = vc; p.behavior = .transient
  popover?.close(); popover = p; p.show(relativeTo: b.bounds, of: b, preferredEdge: .minY)
  Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { _ in p.close() }
}
var trayKey = ""
func trayShow(_ tip: String, _ pct: Double?, _ color: String) {
  let key = "\(color)|\(pct.map { String(Int(($0 / 5).rounded())) } ?? "x")"
  if key != trayKey { trayKey = key; statusItem?.button?.image = trayImage(pct.map { ($0 / 5).rounded() * 5 }, color) }
  statusItem?.button?.toolTip = tip
}
var bigKey = ""
func bigIcon(_ pct: Double?, _ color: String, _ ac: Bool) {
  let key = "\(color)|\(ac)|\(pct.map { String(Int(($0 / 2).rounded())) } ?? "x")"; if key == bigKey { return }; bigKey = key
  pIco.image = bigBatteryImage(pct.map { ($0 / 2).rounded() * 2 }, color, ac)
}

// ---------------------------------------------------------------- notes, charge, tick
func noteText() -> String {
  if let step = stateStep(), let n = ["charge": 1, "ready": 2, "recording": 3][step] { return L("note_calrun", n) }
  guard let c = cal else { return L(calOther ? "note_changed" : "note_none") }
  var cap = L("note_cap0", c.energy_Wh)
  if c.cap_est == true { cap += L("note_est") }
  if let b = c.seg_base {
    let n = Int(c.seg_n ?? 0), nc = Int(c.seg_nc ?? 0)
    let parts = [n == 0 ? nil : n == 1 ? L("seg_d1") : L("seg_dn", n), nc == 0 ? nil : nc == 1 ? L("seg_c1") : L("seg_cn", nc)].compactMap { $0 }
    cap += L("note_seg", parts.joined(separator: L("seg_and")), b) }
  let d = dayShort(c.date)
  let how = calSource != CalFile ? L("note_builtin", d) : (c.runs ?? 1) > 1 ? L("note_caln", d, Int(c.runs!), c.cutoff_V) : L("note_cal", d, c.cutoff_V)
  return cap + " " + how + (healthStr.isEmpty ? "" : "\n\n" + healthStr)
}
// The main window note shows the calibration step: it follows every state change at once, never a sample later.
func showNote() { lN = noteText(); holdAwake(); if OptShot != nil || form.isVisible { detLayout() } }
// While a calibration runs, and during the charge that follows its end, the Mac must not go to sleep when idle.
var sleepAssertion: IOPMAssertionID = 0
func holdAwake() {
  let want = getState() != nil || learn != nil
  if want && sleepAssertion == 0 && OptShot == nil { IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), "Battery calibration" as CFString, &sleepAssertion) }
  else if !want && sleepAssertion != 0 { IOPMAssertionRelease(sleepAssertion); sleepAssertion = 0 }
}
// Charge learning after a calibration's end: energy put in, against the energy that discharge gave back = charge
// efficiency; its end gives the full voltage; the app's log of it gives the charge profile. A recharge started on
// battery under 10 % of the usable capacity (x0) is learned too: runWh is then the energy it has to put back, base the
// profile it adds to.
struct Learn: Codable { var date: String; var runWh: Double; var partial: Bool; var inWh: Double; var outWh: Double; var since: String
  var recharge: Bool? = nil; var x0: Double? = nil; var base: [Double]? = nil; var partDone: Bool? = nil
  var baseA: [Double]? = nil; var baseV: [Double]? = nil }
struct ChargeSave: Codable { var saved: String; var battery: String; var wh: Double; var learn: Learn? }
var learn: Learn? = nil
var acWh: Double? = nil, prevT: Date? = nil, acIdle = 0, charged = false, lastPc = 0.0, maxPc = 0.0, fullDone = false, acState = "", fullSince: Date? = nil, fullLearned = false
var lastErr = ""
func saveCharge() { guard let w = acWh else { return }; writeText(ChargeFile, encodeJson(ChargeSave(saved: iso(now()), battery: batteryId(), wh: w, learn: learn))) }
func startLearn() {
  guard let r = lastRun else { return }
  acWh = 0; learn = Learn(date: r.date, runWh: r.energy_Wh, partial: r.partial == true, inWh: 0, outWh: 0, since: iso(runPoints().last?.T ?? Date()))
}
// End of a charge learning. v: the battery voltage when the charge ended full. nil: the charge stopped before (macOS
// holding it at 80 %, the charger unplugged): the profile up to the level reached only, and the learning goes on in case
// the charge resumes (a later stop or the full end replace it).
// A recharge goes into the latest discharge of this battery: its efficiency only when that discharge has none yet (the
// charge from empty after a calibration measures it better), no full voltage (it would creep down by the 0.15 V margin).
func learnCharge(_ v: Double?) {
  guard let l = learn, let c = cal else { return }; if v != nil { learn = nil }
  let rech = l.recharge == true; var eff: Double? = nil
  // A partial run did not give the whole battery's energy: its charge teaches the full voltage and the profile, not the
  // efficiency; nor does a recharge that started above 10 % (the level at the plug-in is an estimate).
  if v != nil { if l.inWh < 1 { return }; let e = (l.runWh + l.outWh) / l.inWh; if !l.partial && (l.x0 ?? 0) < 0.1 { if e < 0.5 || e > 0.98 { return }; eff = e } }
  var h = loadHistory()
  guard let idx = rech ? h.lastIndex(where: { $0.battery == batteryId() && $0.top != true }) : h.lastIndex(where: { $0.battery == batteryId() && $0.date == l.date && $0.top != true }) else { return }
  let x0 = l.x0 ?? 0, x1 = v != nil ? 1.0 : min(1, (acWh ?? 0) / c.energy_Wh)
  if let prof = chargeProfile(logPoints(parseIso(l.since) ?? bootTime(), now()), x0, x1) { h[idx].charge_W = mergeProfile(l.base, prof, v != nil) } else if v == nil || rech { return }
  let ls = logSamples(parseIso(l.since) ?? bootTime(), now())
  if let a = chargeCurrent(ls, x0, x1) { h[idx].charge_A = mergeCurrent(l.baseA, a) }
  if let cv = chargeVoltage(ls, x0, x1) { h[idx].charge_V = mergeCurrent(l.baseV, cv) }
  if let e = eff, !rech || h[idx].charge_eff == nil { h[idx].charge_eff = r2(e) }
  if let v = v, !rech { h[idx].full_V = r2(v) }
  saveHistory(h); writeText(CalFile, encodeJson(combineRuns(h.filter { $0.battery == batteryId() }))); cal = loadCalibration(); showNote()
}
// The line under the figures on mains about the time to full: what is missing and what teaches it.
func chargeNote() -> String {
  if getState() != nil { return "" }
  if learn != nil { return L("ch_learning") }
  guard let c = cal else { return L("ac_nocal") }
  return c.charge_W.map { profileReaches($0, 1) } == true ? "" : L("ch_unlearned")
}
// Time to full while charging: the energy still to put in goes through the steps of the learned charge profile, scaled so
// its step at the present level matches the present power. No profile learned yet, or level unknown: no time.
func chargeTime(_ pNow: Double, _ target: Double = 1.0) -> Double? {
  guard let c = cal, let prof = c.charge_W, !prof.isEmpty, profileReaches(prof, target), pNow >= 0.3, let aw = acWh else { return nil }
  let n = prof.count; let eff = c.charge_eff ?? 0.8; let ein = c.energy_Wh / eff
  let x = min(0.999, max(0, aw / c.energy_Wh)); if x >= target { return 0 }; var k = Int((x * Double(n)).rounded(.down)); var h = 0.0
  var j = k; while j < n && prof[j] < 0 { j += 1 }; var r = j < n ? pNow / prof[j] : 1.0
  // Still at the charger's limit (no learned power at the present level): the taper ahead is not scaled up.
  if j > k { r = min(1, r) }
  while Double(k) / Double(n) < target && k < n { let w = min(target, Double(k + 1) / Double(n)) - max(x, Double(k) / Double(n)); let p = prof[k] >= 0 ? r * prof[k] : pNow; h += w * ein / p; k += 1 }
  return 60 * h
}
// Battery full = the charger has stopped (charge power under 0.3 W for 3 samples) and the voltage is at the full voltage
// the calibration learned, less 0.15 V. Not learned yet: a charge seen ending in a taper counts as full; with no charge
// seen, macOS's own "fully charged" is the hint left. The sound plays once per stay on mains, after a charge was seen.
func acStateOf(_ s: Sample) -> String {
  if s.Pc >= 0.3 { acIdle = 0; charged = true; lastPc = s.Pc; maxPc = max(maxPc, s.Pc); return "charging" }
  acIdle += 1
  if acIdle < 3 { return "idle" }
  if let fvv = cal?.full_V, fvv > 0 { return s.V >= fvv - 0.15 ? "full" : "idle" }
  if charged { return lastPc <= 0.4 * maxPc ? "full" : "idle" }
  return s.Full ? "full" : "idle"
}
// A tick never runs inside another: Process.waitUntilExit (pmset's log, read by autoCalibrate) runs the main run loop
// while it waits, and the timer or a power source notification would start a second tick there (on 2026-12-12 the
// same full discharge was recorded three times as a calibration).
var inTick = false
func tick() {
  if inTick { return }; inTick = true; defer { inTick = false }
  guard let s = readBattery() else {
    form.backgroundColor = bgColors["grey"]; lV.stringValue = L("read_error"); lW.stringValue = ""; lA.stringValue = ""; lT = "no AppleSmartBattery"
    if lT != lastErr { lastErr = lT; logError(lT) }; trayShow(L("read_error"), nil, "grey"); bigIcon(nil, "grey", false); detLayout(); return
  }
  remember(s)
  let f = LogDir + "/battery-" + stamp(s.T, "yyyyMMdd") + ".csv"
  if !exists(f) { writeText(f, "time,voltage_V,discharge_W,charge_W,ac\n") }
  appendText(f, String(format: "%@,%.3f,%.2f,%.2f,%ld\n", stamp(s.T, "HH:mm:ss"), s.V, s.Pd, s.Pc, s.Ac ? 1 : 0))
  // Once unplugged, the voltage needs minutes under load to settle (8; 30 after a charge, held high meanwhile): until
  // then the level is the one counted on the charger less the energy drawn since, also when the charger comes back.
  if s.Ac || !s.Dis { countWh = nil; unplugT = nil; if s.Pc >= 0.3 { lastChargeT = s.T } }
  else if unplugT == nil {
    unplugT = s.T; settleMin = lastChargeT.map { s.T.timeIntervalSince($0) <= 600 } == true ? 30 : 8
    countWh = acState != "" && acState != "battery" ? acWh : nil }
  else if let c = countWh {
    let h = prevT.map { s.T.timeIntervalSince($0) / 3600 } ?? 0; if h > 0 && h < 0.1 { countWh = max(0, c - s.Pd * h) }
    if s.T.timeIntervalSince(unplugT!) >= settleMin * 60 { countWh = nil } }
  let e = estimate(cal)
  form.backgroundColor = bgColors[e.level]; lN = noteText()
  let dt = prevT.map { s.T.timeIntervalSince($0) / 3600 } ?? 0; prevT = s.T
  if e.Ac {
    lV.stringValue = "\(num(e.V, 2)) V   \(num(e.V > 0 ? s.Pc / e.V : 0, 2)) A   \(num(s.Pc, 1)) W"; lT = e.advice; lA.stringValue = ""; form.title = L("title")
    alarmAck = false; snoozeUntil = .distantPast; if aform.isVisible { alarmHide() }
    // A stay that ran from full to macOS's sleep, battery empty, is a calibration: its recharge is learned as after one.
    if acState == "battery" && getState() == nil, let n = autoCalibrate(now().addingTimeInterval(-2 * 86400), now(), recent: true).last { startLearn(); trayHint(n, 10) }
    // The stay on battery that just ended teaches the resistance and the wear (a calibration that records goes on).
    if acState == "battery" && stateStep() != "recording" { learnDischarges(nil, now()) }
    // Plugged in with at least 10 % of the usable capacity to fill: this recharge is learned, from the level the
    // calibration gave on battery (the profiles start at that share).
    if acState == "battery", learn == nil, getState() == nil, let c = cal, let a = acWh, a < 0.9 * c.energy_Wh,
       let r = loadHistory().last(where: { $0.battery == batteryId() && $0.top != true }) {
      learn = Learn(date: r.date, runWh: c.energy_Wh - a, partial: false, inWh: 0, outWh: 0, since: iso(s.T), recharge: true, x0: max(0, a / c.energy_Wh), base: r.charge_W,
                    baseA: r.charge_A, baseV: r.charge_V)
    }
    // A stay that started full teaches the top of the curve (a full discharge to macOS's sleep was taken above).
    if acState == "battery" && getState() == nil { _ = learnTopRuns(nil, now()) }
    acState = acStateOf(s)
    // The first line's voltage is always the battery's. While charging: the battery's charge current and power. While the
    // battery neither charges nor discharges (0 A, 0 W would read as if the Mac drew nothing): what the Mac draws, when
    // macOS gives what comes from the charger, else "battery at rest". The details give the charger's figures and split.
    let tb = lastBat; var split = "", mac: Double? = nil
    if let w = tb?.inW, let v = tb?.inV, let a = tb?.inA {
      mac = max(0, w - s.Pc); split = tb?.adapterW.map { L("ac_split", $0, w, v, a, mac!, s.Pc) } ?? L("ac_split0", w, v, a, mac!, s.Pc)
    }
    if acState != "charging" { lV.stringValue = "\(num(e.V, 2)) V   " + (mac.map { L("mac_draw", $0) } ?? L("bat_rest")) }
    // On the charger the voltage says little about the charge: the energy left when the charger was plugged in goes on
    // from the charge power times the charge efficiency the calibration learned (else 0.8), under the full energy.
    var full: Double? = cal?.energy_Wh; let eff = cal?.charge_eff ?? 0.8
    if let a = acWh, let fu = full, dt > 0 && dt < 0.1 { acWh = min(0.99 * fu, a + eff * s.Pc * dt) }
    if learn != nil && dt > 0 && dt < 0.1 { learn!.inWh += s.Pc * dt }
    if acState == "full", let fu = full { acWh = fu; if learn != nil { learnCharge(s.V) } }
    // The first "full" of this stay on mains: where the charge slowed down, and the wear check.
    if acState == "full" && !fullLearned { fullLearned = true; learnCharges(nil, now()) }
    // The charge stopped before full (macOS holds it): learn up to there, once per stop.
    if learn != nil { if acState == "charging" { learn!.partDone = nil } else if acState == "idle" && acIdle >= 3 && charged && learn!.partDone != true { learn!.partDone = true; learnCharge(nil) } }
    // Started on mains with nothing saved: the gauge's share of the usable capacity as a starting point.
    if acWh == nil, let fu = full, s.Pct >= 0 { acWh = fu * min(1, s.Pct / 100) }
    // Time to full: from the charge profile learned after a calibration; until then, macOS's own, marked as such.
    var m: Double? = nil, mOs = false
    if acState == "charging" { m = chargeTime(median(hist.filter { $0.Ac && $0.Pc >= 0.3 }.suffix(5).map { $0.Pc }) ?? s.Pc); if m == nil, let t = lastBat?.toFull { m = t; mOs = true } }
    saveCharge()
    if cal == nil, let b = lastBat, b.fullWh > 0, s.Pct >= 0 { full = b.fullWh; acWh = b.fullWh * s.Pct / 100 }   // not calibrated: the macOS gauge
    // On mains the battery gives no power: the time left is what the stored energy lasts at the calibration's mean power.
    var pctNow: Double? = nil; if let a = acWh, let fu = full, fu > 0 { pctNow = 100 * a / fu }
    if let p = pctNow {
      let pm = cal?.mean_W ?? 0
      lW.stringValue = "\(num(acWh!, 1)) Wh   \(num(p, 0)) %"; if pm > 0 { lW.stringValue += "   " + Fmt(60 * acWh! / pm); lT = L((cal?.runs ?? 1) > 1 ? "ac_atn" : "ac_at", pm) }
      form.title = "\(L("title")) - \(num(p, 0)) %"
    } else { lW.stringValue = "" }
    lA.stringValue = L("big_idle")
    if acState == "charging" { lA.stringValue = (m == nil || m! < 1) ? L("big_charging") : L(mOs ? "full_in_os" : "full_in", Fmt(m!), hhmm(now().addingTimeInterval(m! * 60))) }
    if acState == "full" { if fullSince == nil { fullSince = now() } } else { fullSince = nil }
    let tipColor = acState == "charging" ? "blue" : pctNow == nil ? "grey" : "green"
    if acState == "full" {
      form.backgroundColor = bgColors["full"]; if pctNow == nil { lT = L("onac_full") }; lA.stringValue = L("full_big"); form.title = L("title") + " - " + L("full_big")
      if charged && !fullDone { fullDone = true; if appBool("fullSound") { fullSound() }; if form.isVisible { NSApp.activate(ignoringOtherApps: true) } else { trayHint(L("full_big"), 8) } }
    }
    trayShow(lV.stringValue + "\n" + (lW.stringValue.isEmpty ? lT : lW.stringValue), pctNow, tipColor); bigIcon(pctNow, tipColor, true)
    if !split.isEmpty { lT += " " + split }
    let cn = chargeNote(); if !cn.isEmpty { lT += "\n" + cn }
  } else {
    // Unplugged during a charge being learned: what was charged so far is learned (up to the level the count reached).
    if learn != nil && acState != "battery" && charged && learn!.partDone != true { learn!.partDone = true; learnCharge(nil) }
    acIdle = 0; charged = false; lastPc = 0; maxPc = 0; fullDone = false; fullSince = nil; fullLearned = false; acState = "battery"; acWh = e.Wh
    // A short unplug during the charge after a calibration's end does not spoil its learning: the energy drawn meanwhile
    // is charged again, so it is counted (outWh). A real discharge (over 20 % of that run's energy) ends the learning.
    if learn != nil { if dt > 0 && dt < 0.1 { learn!.outWh += s.Pd * dt }; if learn!.outWh > 0.2 * learn!.runWh { learn = nil } }
    if learn != nil { saveCharge() } else if exists(ChargeFile) { removeFile(ChargeFile) }
    lV.stringValue = "\(num(e.Vs, 2)) V   \(num(e.Pd / e.Vs, 2)) A   \(num(e.Pd, 1)) W"; lW.stringValue = "\(num(e.Wh, 1)) Wh   \(num(e.Pct, 0)) %   \(Fmt(e.Min))"
    // Time to empty on the big line, as the time to full on mains; the advice under Details, unless it is time.
    if e.level == "red" { lA.stringValue = e.advice; lT = L("left", hhmm(e.Cut)) } else { lA.stringValue = L("empty_in", Fmt(e.Min), hhmm(e.Cut)); lT = e.advice }
    form.title = "\(L("title")) - \(num(e.Pct, 0)) % - \(Fmt(e.Min))"
    trayShow(lV.stringValue + "\n" + lW.stringValue, e.Pct, e.level); bigIcon(e.Pct, e.level, false)
    if e.level == "red" && App["alarm"] as? Bool ?? true && stateStep() != "recording" {
      if !alarmAck && Date() >= snoozeUntil { alarmShow(e) } else if aform.isVisible { aSmall.stringValue = L("alarm_small", hhmm(e.Cut), Fmt(e.Min)) }
    } else { alarmAck = false; if aform.isVisible { alarmHide() } }
  }
  nowV = e.Ac ? e.V : e.Vs; nowPc = s.Pc; if gform?.isVisible == true { showNow() }
  if getState() != nil || resultText != nil { calStep(s) }
  holdAwake(); detLayout()
}

// ---------------------------------------------------------------- start
_ = readBattery(); cal = loadCalibration()
// At start-up, a calibration still "recording" whose battery reached its end since its last point (or a Mac started
// since): finish it and show the result. Any other calibration left over (the app was killed) is cancelled.
if let st0 = getState() {
  var done = false
  if st0["step"] as? String == "recording", let lp = runPoints().last, bootTime() > lp.T || endAfter(lp.T) {
    resultText = finishCalibration(); cal = loadCalibration(); startLearn(); done = true
    DispatchQueue.main.async { cform.center(); cform.makeKeyAndOrderFront(nil); calStep(nil) }
  }
  if !done && OptShot == nil { clearState(); learnCancelled(st0) }
}
// Once: the curves recorded before they were built at the mean power.
if App["curvesAtPower"] as? Bool != true {
  let n = rebuildCurves(); App["curvesAtPower"] = true; saveApp(); if OptReplay != nil { print("curves rebuilt: \(n)") }
}
// Each start: the same discharge recorded twice is kept once.
do { let n = dedupeHistory(); if OptReplay != nil && n > 0 { print("history duplicates dropped: \(n)") } }
// Once: the calibration in use recombined, its charge curves now the mean of the charges (before: the latest per step).
if App["chargeMean"] as? Bool != true {
  let id = batteryId(), hb = loadHistory().filter { $0.battery == id }
  if !hb.isEmpty, let c = decodeCal(readText(CalFile)), c.battery == id { writeText(CalFile, encodeJson(combineRuns(hb))); cal = loadCalibration() }
  App["chargeMean"] = true; saveApp()
}
// Once: the discharges from full already in the logs (since the first calibration) teach the top of the curve.
if App["topRunScan"] as? Bool != true {
  let n = learnTopRuns(now().addingTimeInterval(-30 * 86400), now()); App["topRunScan"] = true; saveApp(); if OptReplay != nil { print("top runs learned: \(n)") }
}
// Once: the charge current and voltage of the recharges already in the logs.
if App["chargeVScan"] as? Bool != true {
  let n = learnCurrents(); App["chargeVScan"] = true; App["currentScan"] = true; saveApp(); if OptReplay != nil { print("charge currents learned: \(n)") }
}
// Once: the current and voltage profiles learned by earlier versions from a charge that began unseen are dropped.
if App["chargeVRepair"] as? Bool != true {
  let n = learnCurrents(repair: true); App["chargeVRepair"] = true; saveApp(); if OptReplay != nil || OptShot != nil { print("charge currents dropped: \(n)") }
}
// Full discharges to macOS's sleep since the last start (the first time: the last 7 days, what pmset's log keeps).
if OptShot == nil {
  let n = autoCalibrate(now().addingTimeInterval(-(App["autoCalScan"] as? Bool == true ? 2 : 7) * 86400), now())
  if App["autoCalScan"] as? Bool != true { App["autoCalScan"] = true; saveApp() }
  if let last = n.last { if OptReplay != nil { for t in n { print("auto calibration: " + t) } } else { DispatchQueue.main.asyncAfter(deadline: .now() + 2) { trayHint(last, 12) } } }
}
// Once: the charges of the last 10 days in the logs (the app learned none before this version).
if App["chargeScan"] as? Bool != true { learnCharges(now().addingTimeInterval(-10 * 86400), now()); App["chargeScan"] = true; saveApp() }
if learn == nil, let j = readText(ChargeFile)?.data(using: .utf8), let cs = try? JSONDecoder().decode(ChargeSave.self, from: j),
   cs.battery == batteryId(), let saved = parseIso(cs.saved), (0..<600).contains(Date().timeIntervalSince(saved)) { acWh = cs.wh; prevT = saved; learn = cs.learn }
let showObs = DistributedNotificationCenter.default().addObserver(forName: ShowNote, object: nil, queue: .main) { _ in showMain() }
// Plugging or unplugging the charger, or a wake, refreshes the windows at once and again 3 s later.
func soon() { tick(); DispatchQueue.main.asyncAfter(deadline: .now() + 3) { tick() } }
if OptShot == nil, let src = IOPSNotificationCreateRunLoopSource({ _ in soon() }, nil)?.takeRetainedValue() { CFRunLoopAddSource(CFRunLoopGetMain(), src, .defaultMode) }
let wakeObs = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in soon() }
func applicationQuit() { if getState() != nil { clearState() } }
NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in applicationQuit() }
if let rp = OptReplay {
  // Test: each line of the log (time, V, discharge W, charge W, on mains) becomes a sample at its time. Prints every change
  // of the big line or of the charge note, then what the history holds for the charge.
  let day = rp.range(of: "[0-9]{8}", options: .regularExpression).map { String(rp[$0]) } ?? stamp(Date(), "yyyyMMdd")
  let df = dfmt("yyyyMMdd HH:mm:ss"); var shown = ""
  App["alarm"] = false; App["fullSound"] = false   // silent: the replay runs on a Mac someone uses
  for line in (readText(rp) ?? "").split(separator: "\n").dropFirst() {
    let a = line.split(separator: ",", omittingEmptySubsequences: false); if a.count != 5 { continue }
    guard let t = df.date(from: day + " " + a[0]), let v = Double(a[1]), let pd = Double(a[2]), let pc = Double(a[3]) else { continue }
    let ac = a[4] == "1"; replayClock = t
    replayBat = Bat(V: v, I: ac ? pc / v : -pd / v, ac: ac, full: false, pct: -1, remWh: 0, fullWh: 0, designWh: 0, id: batteryId(), endTime: nil, toFull: nil)
    tick()
    let cn = chargeNote(), now1 = "\(lA.stringValue) | \(cn)\(learn.map { " | learn x0 \(num($0.x0 ?? 0, 2)) in \(num($0.inWh, 1)) Wh out \(num($0.outWh, 1)) Wh" } ?? "")"
    let key = "\(lA.stringValue.prefix(8)) | \(cn) | \(learn == nil)"
    if key != shown || (ac && pc >= 0.3 && Int(t.timeIntervalSince1970) % 600 < 15) { shown = key; print("\(a[0]) \(num(v, 2)) V \(num(pc, 1)) W ac \(ac ? 1 : 0): \(now1)") }
  }
  let h = loadHistory().last(where: { $0.battery == batteryId() && $0.top != true })
  print("history: charge_eff \(h?.charge_eff.map { num($0, 2) } ?? "-") full_V \(h?.full_V.map { num($0, 2) } ?? "-") charge_W \(h?.charge_W.map { $0.map { num($0, 1) }.joined(separator: " ") } ?? "-")")
  print("calibration: charge_W \(cal?.charge_W != nil ? "yes" : "no"), learn running: \(learn != nil)")
  print("discharges: " + loadSegs().filter { $0.src != "charge" }.map { "\($0.start.prefix(16))-\($0.end.dropFirst(11).prefix(5)) k \($0.k.map { num($0, 3) } ?? "-") w \($0.w.map { num($0, 2) } ?? "-") r \($0.r.map { num($0, 2) } ?? "-") steps \(Int($0.rn)) p \($0.p.map { num($0, 1) } ?? "-")" }.joined(separator: "; "))
  print("charges: " + loadSegs().filter { $0.src == "charge" }.map { "\($0.start.prefix(16))-\($0.end.dropFirst(11).prefix(5)) k \($0.k.map { num($0, 3) } ?? "-") w \($0.w.map { num($0, 2) } ?? "-") x \($0.x.map { num($0, 2) } ?? "-") p \($0.p.map { num($0, 1) } ?? "-")" }.joined(separator: "; "))
  print("health: " + healthStr.replacingOccurrences(of: "\n", with: " | "))
  print("in use: \(cal.map { "\(num($0.energy_Wh, 2)) Wh, \(num($0.r_ohm ?? 0, 2)) ohm" } ?? "none") | note: " + noteText().replacingOccurrences(of: "\n", with: " | "))
  exit(0)
}
showDetails(); tick(); updTick()

if let dir = OptShot {
  // Test drawing: every window into PNG files, then a summary line, then quit.
  try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
  let tag = "\(lang)"
  App["details"] = false; showDetails(); writePng(fv, "\(dir)/main-\(tag)-collapsed.png", bg: form.backgroundColor)
  App["details"] = true; showDetails(); writePng(fv, "\(dir)/main-\(tag)-details.png", bg: form.backgroundColor)
  setLayout(); writePng(sv, "\(dir)/settings-\(tag).png", bg: sform.backgroundColor)
  if getState() != nil || resultText != nil { calStep(readBattery()) } else { calIntro() }; writePng(cformView, "\(dir)/cal-\(tag).png", bg: cform.backgroundColor)
  curvesOpen(); for (i, it) in curItems.enumerated() where it.0 != "day" || curItems.firstIndex(where: { $0.0 == "day" }) == i { gSel.selectItem(at: i); showCurves(); writePng(gView, "\(dir)/curves-\(tag)-\(it.0).png", bg: gform!.backgroundColor) }
  let e = estimate(cal); if !e.Ac { aSmall.stringValue = L("alarm_small", hhmm(e.Cut), Fmt(e.Min)) } else { aSmall.stringValue = L("alarm_small", "17:05", Fmt(12)) }
  flash = false; alarmFlash(); writePng(av, "\(dir)/alarm-\(tag).png", bg: aform.backgroundColor)
  let ti = NSImageView(frame: NSRect(x: 0, y: 0, width: 24, height: 24)); ti.image = trayImage(e.Ac ? nil : e.Pct, e.Ac ? "blue" : e.level); writePng(ti, "\(dir)/tray-\(tag).png")
  print("ui ok: \(lV.stringValue) / \(lW.stringValue) / \(lA.stringValue) / advice: \(lT) / note: \(lN.replacingOccurrences(of: "\n", with: " | ")) / height \(form.contentRect(forFrameRect: form.frame).height) / state \(stateStep() ?? "-")")
  if let r = resultText { print("result: " + r.replacingOccurrences(of: "\n", with: " | ")) }
  print("cal: " + [cH.stringValue, cT.stringValue, cL.stringValue].joined(separator: " | ").replacingOccurrences(of: "\n", with: " "))
  exit(0)
}
// First start from the app: open at each login?
if Bundle.main.bundlePath.hasSuffix(".app") && !appBool("loginAsked") && !OptTray {
  App["loginAsked"] = true; saveApp()
  if alert(L("login_q"), L("title"), buttons: [L("yes"), L("no")]) == 0 { setLogin(true); cbLogin.state = .on }
}
if exists(AgentFile) { setLogin(true) }   // the app may have moved since: the agent follows it
if !OptTray { showMain() }
let timer = Timer.scheduledTimer(withTimeInterval: SampleSec, repeats: true) { _ in tick(); updTick() }
app.run()
