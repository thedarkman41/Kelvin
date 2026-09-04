import Foundation
import SwiftUI

enum TempUnit: String, CaseIterable, Identifiable, Codable {
    case celsius = "°C"
    case fahrenheit = "°F"
    var id: String { rawValue }

    func convert(_ celsius: Double) -> Double {
        self == .celsius ? celsius : celsius * 9 / 5 + 32
    }

    /// Back to Celsius, which is what everything is stored and compared in.
    func toCelsius(_ value: Double) -> Double {
        self == .celsius ? value : (value - 32) * 5 / 9
    }
}

enum SensorCategory: String, CaseIterable, Identifiable {
    case all = "All"
    case cpu = "CPU"
    case gpu = "GPU"
    case lcd = "LCD"
    case logicBoard = "Logic Board"
    case memory = "Memory"
    case powerSupply = "Power Supply"
    case thunderbolt = "Thunderbolt"
    case other = "Other"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .all:          return "square.grid.2x2"
        case .cpu:          return "cpu"
        case .gpu:          return "rectangle.on.rectangle"
        case .lcd:          return "display"
        case .logicBoard:   return "square.stack.3d.up"
        case .memory:       return "memorychip"
        case .powerSupply:  return "power"
        case .thunderbolt:  return "bolt"
        case .other:        return "questionmark.circle"
        }
    }
}

struct SensorSpec {
    let key: String
    let name: String
    let category: SensorCategory
}

struct Reading: Identifiable {
    let key: String
    let name: String
    let category: SensorCategory
    let celsius: Double
    let peak: Double
    var id: String { key }

    /// Bars run 0–110 °C, matching the scale iStat uses for Intel Macs.
    static let scaleMax = 110.0
    var fraction: Double { min(max(celsius / Reading.scaleMax, 0), 1) }
    var peakFraction: Double { min(max(peak / Reading.scaleMax, 0), 1) }

    var color: Color {
        switch celsius {
        case ..<85:   return Palette.green
        case ..<100:  return Palette.yellow
        default:      return Palette.red
        }
    }
}

struct FanReading: Identifiable {
    let index: Int
    let name: String
    let rpm: Double
    let minRPM: Double
    let maxRPM: Double
    let target: Double
    let manual: Bool
    var id: Int { index }

    var fraction: Double {
        guard maxRPM > minRPM else { return 0 }
        return min(max((rpm - minRPM) / (maxRPM - minRPM), 0), 1)
    }
}

/// Per-fan control, the way Macs Fan Control models it: leave it to the SMC,
/// hold a constant RPM, or ramp between two temperatures on a chosen sensor.
enum FanControl: Codable, Equatable {
    case system
    case constant(rpm: Double)
    case sensor(key: String, from: Double, to: Double)

    var isCustom: Bool { self != .system }
}

enum FanMode: String, CaseIterable, Identifiable {
    case system = "System"
    case max = "Max"
    case autoMax = "Auto Max"
    var id: String { rawValue }
}

/// Sensor catalog. Keys are Intel SMC keys; anything the machine doesn't
/// publish is dropped at startup, so the list self-trims on other Macs.
/// "%GPU%" is replaced with the detected discrete GPU's marketing name.
enum SensorCatalog {
    static let specs: [SensorSpec] = [
        SensorSpec(key: "TC0c", name: "CPU 1",  category: .cpu),
        SensorSpec(key: "TC1c", name: "CPU 2",  category: .cpu),
        SensorSpec(key: "TC2c", name: "CPU 3",  category: .cpu),
        SensorSpec(key: "TC3c", name: "CPU 4",  category: .cpu),
        SensorSpec(key: "TC4c", name: "CPU 5",  category: .cpu),
        SensorSpec(key: "TC5c", name: "CPU 6",  category: .cpu),
        SensorSpec(key: "TC6c", name: "CPU 7",  category: .cpu),
        SensorSpec(key: "TC7c", name: "CPU 8",  category: .cpu),
        SensorSpec(key: "TC8c", name: "CPU 9",  category: .cpu),
        SensorSpec(key: "TC9c", name: "CPU 10", category: .cpu),
        SensorSpec(key: "TCXc", name: "CPU PECI", category: .cpu),
        SensorSpec(key: "TC0P", name: "CPU Proximity", category: .cpu),

        SensorSpec(key: "TG0D", name: "%GPU% Core", category: .gpu),
        SensorSpec(key: "TG0P", name: "%GPU% Proximity", category: .gpu),
        SensorSpec(key: "TG1P", name: "%GPU% VRAM Proximity", category: .gpu),
        SensorSpec(key: "TG2P", name: "%GPU% VRAM Proximity", category: .gpu),

        SensorSpec(key: "Tb0P", name: "Backlight Controller Proximity", category: .lcd),
        SensorSpec(key: "TL0P", name: "LCD Panel", category: .lcd),
        SensorSpec(key: "TL1P", name: "LCD Timing Controller", category: .lcd),

        SensorSpec(key: "TI2D", name: "Ethernet", category: .logicBoard),
        SensorSpec(key: "TA0p", name: "Logic Board Ambient", category: .logicBoard),
        SensorSpec(key: "Tm3P", name: "MLB Proximity (Center Right Edge #2)", category: .logicBoard),
        SensorSpec(key: "Tm0P", name: "MLB Proximity (Center Right Edge)", category: .logicBoard),
        SensorSpec(key: "Tm2P", name: "MLB Proximity (Under CPU)", category: .logicBoard),
        SensorSpec(key: "Tm1P", name: "MLB Proximity (USB-C Ports)", category: .logicBoard),
        SensorSpec(key: "TPCD", name: "Platform Controller Hub Die", category: .logicBoard),

        SensorSpec(key: "TM0P", name: "DIMM Slot A Proximity", category: .memory),
        SensorSpec(key: "TM1P", name: "DIMM Slot B Proximity", category: .memory),
        SensorSpec(key: "TM2P", name: "DIMM Slot C Proximity", category: .memory),
        SensorSpec(key: "TM3P", name: "DIMM Slot D Proximity", category: .memory),

        SensorSpec(key: "Tp2H", name: "Power Supply Secondary Heatsink", category: .powerSupply),

        SensorSpec(key: "TI0D", name: "Thunderbolt Ports", category: .thunderbolt),
    ]
}

@MainActor
final class Monitor: ObservableObject {
    @Published private(set) var readings: [Reading] = []
    @Published private(set) var fans: [FanReading] = []
    @Published private(set) var averageComputer: Double = 0
    @Published private(set) var averageCPU: Double = 0
    /// Deliberately sluggish figure for the menu bar — see updateMenuBarTemp().
    @Published private(set) var menuBarTemp: Double?
    @Published private(set) var diskTop: [DiskUser] = []
    @Published private(set) var cpu = CPULoad()
    @Published private(set) var memory = MemoryInfo()
    @Published private(set) var gpu = GPUInfo()
    @Published private(set) var power = PowerInfo()
    @Published private(set) var network = NetworkInfo()
    @Published private(set) var netTop: [NetProcess] = []
    @Published private(set) var storage = StorageInfo()
    @Published private(set) var boot = BootInfo()
    @Published var fanMode: FanMode = .system { didSet { applyFanMode() } }
    @Published var fanControlError: String?
    @Published var showUnmapped = false
    @Published var unit: TempUnit = .celsius {
        didSet {
            UserDefaults.standard.set(unit.rawValue, forKey: "tempUnit")
            pushMenuBarText()
        }
    }
    /// Fan index whose control sheet is open, if any.
    @Published var editingFan: Int?
    /// Dormant: the sensor loop is stopped, the fans are back under the SMC,
    /// and all that is left in the menu bar is the cup and "Launch Kelvin".
    @Published private(set) var dormant = false
    @Published var fanControls: [Int: FanControl] = [:] { didSet { saveControls() } }

    let hardwareName = SystemInfo.modelName()
    let gpuName = SystemInfo.gpuName()

    private var specs: [SensorSpec] = []
    private var unmappedKeys: [String] = []
    private var peaks: [String: Double] = [:]
    private var timer: Timer?
    private var diskSampler = DiskSampler()
    private var cpuSampler = CPUSampler()
    private var netSampler = NetworkSampler()
    private var netProcSampler = NetProcessSampler()
    private var smartStatus: String?
    private var netProcBusy = false
    private var menuHistory: [Double] = []
    private var tick = 0
    private var lastRefreshMs = 0

    init() {
        let present = Set(SMC.shared.allKeys())
        specs = SensorCatalog.specs
            .filter { present.contains($0.key) }
            .map { SensorSpec(key: $0.key, name: $0.name.replacingOccurrences(of: "%GPU%", with: gpuName),
                              category: $0.category) }
        let mapped = Set(specs.map(\.key))
        unmappedKeys = present
            .filter { $0.hasPrefix("T") && !mapped.contains($0) && SMC.shared.keyInfo($0)?.typeName.hasPrefix("sp") == true }
            .sorted()
        boot = SystemInfo.bootInfo()
        if let saved = UserDefaults.standard.string(forKey: "tempUnit"),
           let value = TempUnit(rawValue: saved) {
            unit = value
        }
        loadControls()
        ChurnWatchdog.shared.start()
        ChurnWatchdog.shared.addContext { [weak self] in
            guard let self else { return "monitor: gone" }
            return "monitor: dormant=\(self.dormant) tick=\(self.tick) readings=\(self.readings.count) "
                 + "unmapped=\(self.showUnmapped) fans=\(self.fans.count) fanMode=\(self.fanMode.rawValue) "
                 + "controls=\(self.fanControls.count) previewing=\(self.previewing.map(String.init) ?? "-") "
                 + "editingFan=\(self.editingFan.map(String.init) ?? "-") diskTop=\(self.diskTop.count) "
                 + "netTop=\(self.netTop.count) lastRefresh=\(self.lastRefreshMs)ms"
        }
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    /// "Quit" — everything stops except the status item itself.
    func sleepDormant() {
        guard !dormant else { return }
        timer?.invalidate()
        timer = nil
        endPreview()
        for fan in fans { setAuto(fan.index) }   // hand the hardware back
        dormant = true
        DiagLog.log("dormant: sensor loop stopped, fans returned to the SMC")
        readings = []
        fans = []
        diskTop = []
        netTop = []
        menuHistory.removeAll()
        menuBarTemp = nil
        pushMenuBarText()
        MenuBarState.shared.set(dormant: true)
    }

    /// "Launch Kelvin" — pick everything back up, including saved fan controls.
    func wake() {
        guard dormant else { return }
        dormant = false
        MenuBarState.shared.set(dormant: false)
        DiagLog.log("awake: sensors and saved fan controls resuming")
        tick = 0
        boot = SystemInfo.bootInfo()
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func refresh() {
        guard !dormant else { return }
        let t0 = CFAbsoluteTimeGetCurrent()
        var out: [Reading] = []
        out.reserveCapacity(specs.count + unmappedKeys.count)
        for spec in specs {
            guard let v = SMC.shared.read(spec.key), v > -50, v < 200 else { continue }
            let peak = max(peaks[spec.key] ?? v, v)
            peaks[spec.key] = peak
            out.append(Reading(key: spec.key, name: spec.name, category: spec.category, celsius: v, peak: peak))
        }
        if showUnmapped {
            for key in unmappedKeys {
                guard let v = SMC.shared.read(key), v > 0, v < 200 else { continue }
                let peak = max(peaks[key] ?? v, v)
                peaks[key] = peak
                out.append(Reading(key: key, name: key, category: .other, celsius: v, peak: peak))
            }
        }
        readings = out

        let cpuRows = out.filter { $0.category == .cpu && $0.name.hasPrefix("CPU ") && $0.name != "CPU Proximity" }
        averageCPU = cpuRows.isEmpty ? 0 : cpuRows.map(\.celsius).reduce(0, +) / Double(cpuRows.count)
        let mappedOnly = out.filter { $0.category != .other }
        averageComputer = mappedOnly.isEmpty ? 0 : mappedOnly.map(\.celsius).reduce(0, +) / Double(mappedOnly.count)

        let t1 = CFAbsoluteTimeGetCurrent()
        fans = readFans()
        if fanMode == .autoMax { serviceAutoMax() }
        applyFanControls()

        let t2 = CFAbsoluteTimeGetCurrent()
        updateMenuBarTemp()
        cpu = cpuSampler.sample()
        memory = MemorySampler.sample()
        gpu = GPUSampler.sample()
        power = PowerSampler.sample()
        network = netSampler.sample()

        let t3 = CFAbsoluteTimeGetCurrent()
        tick += 1
        if tick % 2 == 1 { diskTop = diskSampler.sample() }        // every ~4 s
        if tick % 5 == 1 { storage = StorageSampler.sample(smart: smartStatus) }
        if tick % 5 == 1 { sampleNetworkProcesses() }              // nettop, ~10 s
        if tick % 150 == 1 { refreshSMART() }                      // diskutil, ~5 min
        boot.uptime = SystemInfo.uptime()

        // Diagnostics: how much of the main thread each refresh costs, and a
        // phase breakdown for any that runs long. See Diagnostics.swift.
        let t4 = CFAbsoluteTimeGetCurrent()
        let total = (t4 - t0) * 1000
        lastRefreshMs = Int(total)
        Churn.mark("refresh")
        Churn.mark("refresh.ms", by: Int(total))
        if total > 250 {
            DiagLog.warn("slow refresh: \(Int(total)) ms on the main thread "
                         + "(smc \(Int((t1 - t0) * 1000)), fans \(Int((t2 - t1) * 1000)), "
                         + "samplers \(Int((t3 - t2) * 1000)), periodic \(Int((t4 - t3) * 1000))) tick=\(tick)")
        }
    }

    /// The menu bar reads badly when it flickers with every core spike, so it
    /// gets the mean of the CPU dies averaged over the last 30 seconds, redrawn
    /// at most every 10 seconds and only when that mean has actually moved a
    /// degree. The main window and popover stay live.
    private func updateMenuBarTemp() {
        guard averageCPU > 0 else { return }
        menuHistory.append(averageCPU)
        if menuHistory.count > 15 { menuHistory.removeFirst(menuHistory.count - 15) }
        guard tick % 5 == 0 || menuBarTemp == nil else { return }
        let mean = menuHistory.reduce(0, +) / Double(menuHistory.count)
        if let shown = menuBarTemp, abs(mean - shown) < 1 { return }
        menuBarTemp = mean
        pushMenuBarText()
    }

    /// Mirror the smoothed reading into the status item's own tiny state, so
    /// the MenuBarExtra label re-renders only when its digits change (see
    /// MenuBarState for why it must not observe Monitor directly).
    private func pushMenuBarText() {
        MenuBarState.shared.set(text: menuBarTemp.map { String(Int(unit.convert($0).rounded())) })
    }

    /// nettop and diskutil take a second or two; keep them off the main thread
    /// and never let two runs overlap.
    private func sampleNetworkProcesses() {
        guard !netProcBusy else { return }
        netProcBusy = true
        let sampler = netProcSampler
        Task.detached(priority: .utility) {
            let rows = sampler.sample()
            await MainActor.run {
                self.netTop = rows
                self.netProcBusy = false
            }
        }
    }

    private func refreshSMART() {
        Task.detached(priority: .utility) {
            let status = StorageSampler.smartStatus()
            await MainActor.run {
                self.smartStatus = status
                self.storage = StorageSampler.sample(smart: status)
            }
        }
    }

    private func readFans() -> [FanReading] {
        let count = Int(SMC.shared.read("FNum") ?? 0)
        guard count > 0 else { return [] }
        return (0..<count).compactMap { i in
            guard let rpm = SMC.shared.read("F\(i)Ac") else { return nil }
            return FanReading(index: i,
                              name: count == 1 ? "Main Fan" : "Fan \(i + 1)",
                              rpm: rpm,
                              minRPM: SMC.shared.read("F\(i)Mn") ?? 0,
                              maxRPM: SMC.shared.read("F\(i)Mx") ?? max(rpm, 1),
                              target: SMC.shared.read("F\(i)Tg") ?? rpm,
                              manual: (SMC.shared.read("F\(i)Md") ?? 0) > 0)
        }
    }

    // MARK: - per-fan control

    private static let controlsKey = "fanControls"

    private func saveControls() {
        let keyed = Dictionary(uniqueKeysWithValues: fanControls.map { (String($0.key), $0.value) })
        if let data = try? JSONEncoder().encode(keyed) {
            UserDefaults.standard.set(data, forKey: Monitor.controlsKey)
        }
    }

    private func loadControls() {
        guard let data = UserDefaults.standard.data(forKey: Monitor.controlsKey),
              let keyed = try? JSONDecoder().decode([String: FanControl].self, from: data) else { return }
        fanControls = Dictionary(uniqueKeysWithValues: keyed.compactMap { key, value in
            Int(key).map { ($0, value) }
        })
    }

    func control(for index: Int) -> FanControl { fanControls[index] ?? .system }

    /// Formats a Celsius reading in whatever unit is selected.
    func temp(_ celsius: Double, decimals: Int = 0) -> String {
        String(format: "%.\(decimals)f%@", unit.convert(celsius), unit.rawValue)
    }

    var helperInstalled: Bool { FanHelper.isInstalled }

    // MARK: - live preview
    //
    // While the Constant RPM slider is being dragged the fan follows it
    // immediately, and the periodic control loop leaves that fan alone.

    /// Fan currently being driven by a slider, if any.
    @Published private(set) var previewing: Int?
    private var promptedForHelper = false

    /// Starts a live preview. Prompts for the helper the first time in a
    /// session, since without it nothing would move.
    func beginPreview(fan index: Int) {
        if !FanHelper.isInstalled, !promptedForHelper {
            promptedForHelper = true
            installHelper()
        }
        previewing = index
    }

    func preview(fan index: Int, rpm: Double) {
        guard previewing == index else { return }
        setRPM(index, rpm)
    }

    /// Ends the preview. The saved control — including plain automatic — is
    /// re-applied on the next refresh, which is one tick away.
    func endPreview() {
        guard previewing != nil else { return }
        previewing = nil
        refresh()
    }

    /// One admin prompt; after it, fan control works at every launch.
    func installHelper() {
        if let problem = FanHelper.install() {
            fanControlError = problem == "Cancelled."
                ? "Helper not installed — fan control stays with the SMC."
                : problem
        } else {
            fanControlError = nil
            objectWillChange.send()
            refresh()
        }
    }

    func removeHelper() {
        fanControlError = FanHelper.uninstall()
        objectWillChange.send()
    }

    /// Target RPM a control asks for right now, or nil for "leave it to the SMC".
    private func target(for control: FanControl, fan: FanReading) -> Double? {
        switch control {
        case .system:
            return nil
        case .constant(let rpm):
            return min(max(rpm, fan.minRPM), fan.maxRPM)
        case .sensor(let key, let from, let to):
            guard let t = SMC.shared.read(key) else { return nil }
            let span = max(to - from, 1)
            let ramp = min(max((t - from) / span, 0), 1)
            return fan.minRPM + ramp * (fan.maxRPM - fan.minRPM)
        }
    }

    /// Runs every refresh. Max / engaged Auto Max own the fans outright; below
    /// that, each fan follows its own control.
    private func applyFanControls() {
        guard fanMode == .system || (fanMode == .autoMax && !autoMaxEngaged) else { return }
        for fan in fans where fan.index != previewing {
            let control = self.control(for: fan.index)
            guard let want = target(for: control, fan: fan) else {
                if fan.manual { setAuto(fan.index) }     // control was just cleared
                continue
            }
            // Don't re-write the SMC every two seconds for nothing.
            if !fan.manual || abs(fan.target - want) > 25 {
                setRPM(fan.index, want)
            }
        }
    }

    private func setRPM(_ index: Int, _ rpm: Double) {
        let direct = SMC.shared.write("F\(index)Md", value: 1) && SMC.shared.write("F\(index)Tg", value: rpm)
        if direct { fanControlError = nil; return }
        switch FanHelper.setRPM(index: index, rpm: rpm) {
        case .ok:           fanControlError = nil
        case .notInstalled: reportFanDenied(FanHelper.installHint)
        case .failed:       reportFanDenied("The SMC refused the fan write even through the helper.")
        }
    }

    private func setAuto(_ index: Int) {
        if SMC.shared.write("F\(index)Md", value: 0) { fanControlError = nil; return }
        switch FanHelper.setAuto(index: index) {
        case .ok:           fanControlError = nil
        case .notInstalled: reportFanDenied(FanHelper.installHint)
        case .failed:       reportFanDenied("The SMC refused the fan write even through the helper.")
        }
    }

    // MARK: - fan mode (SMC writes; the kernel only allows them as root)

    private func applyFanMode() {
        fanControlError = nil
        switch fanMode {
        case .system:  setFansAutomatic()
        case .max:     setFansMax()
        case .autoMax: setFansAutomatic(); serviceAutoMax()
        }
    }

    /// Auto Max: hand the fans back to the SMC until something crosses the
    /// trip point, then pin them at maximum until it cools 8° below it.
    private let autoMaxTripC = 90.0
    private var autoMaxEngaged = false

    private func serviceAutoMax() {
        let hottest = readings.filter { $0.category == .cpu || $0.category == .gpu }.map(\.celsius).max() ?? 0
        if !autoMaxEngaged, hottest >= autoMaxTripC {
            autoMaxEngaged = true
            setFansMax()
        } else if autoMaxEngaged, hottest < autoMaxTripC - 8 {
            autoMaxEngaged = false
            setFansAutomatic()
        }
    }

    private func setFansMax() { apply(maxOut: true) }

    private func setFansAutomatic() { apply(maxOut: false) }

    /// Try the SMC directly first — that works when Kelvin itself runs as root.
    /// Otherwise hand the job to the setuid helper, if it is installed.
    private func apply(maxOut: Bool) {
        var ok = !fans.isEmpty
        for fan in fans {
            ok = SMC.shared.write("F\(fan.index)Md", value: maxOut ? 1 : 0) && ok
            if maxOut {
                ok = SMC.shared.write("F\(fan.index)Tg", value: fan.maxRPM) && ok
            }
        }
        if ok { fanControlError = nil; return }
        switch FanHelper.run(maxOut ? "max" : "auto") {
        case .ok:            fanControlError = nil
        case .notInstalled:  reportFanDenied(FanHelper.installHint)
        case .failed:        reportFanDenied("The SMC refused the fan write even through the helper.")
        }
    }

    private func reportFanDenied(_ message: String) {
        fanControlError = message
        if fanMode != .system {
            autoMaxEngaged = false
            DispatchQueue.main.async { [weak self] in
                guard let self, self.fanMode != .system else { return }
                self.fanMode = .system
            }
        }
    }
}

/// Thin wrapper around the setuid helper that Scripts/install-helper.sh puts
/// in /usr/local/libexec.
enum FanHelper {
    static let path = "/usr/local/libexec/kelvin-smc-helper"
    enum Result { case ok, notInstalled, failed }

    /// The copy shipped inside Kelvin.app, which the installer promotes to
    /// /usr/local/libexec — the app bundle itself may live on a nosuid volume.
    static var bundled: URL? {
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/kelvin-smc-helper")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    static var isInstalled: Bool { FileManager.default.isExecutableFile(atPath: path) }

    /// True when the installed helper differs from the one in this build.
    static var isStale: Bool {
        guard isInstalled, let bundled else { return false }
        guard let a = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let b = try? Data(contentsOf: bundled) else { return false }
        return a != b
    }

    static let installHint = "Fan control needs root — install the helper to switch fan modes."

    // MARK: - privileged install
    //
    // One admin prompt, once. The helper lands in /usr/local/libexec owned by
    // root:wheel mode 4755, so every later launch of Kelvin can drive the fans
    // with no prompt and no elevated GUI.

    /// Returns nil on success, or a message describing what went wrong.
    @MainActor
    static func install() -> String? {
        guard let bundled else {
            return "This build has no bundled helper — rebuild with Scripts/build-app.sh."
        }
        let src = bundled.path.replacingOccurrences(of: "'", with: "'\\''")
        let script = """
        do shell script "/bin/mkdir -p /usr/local/libexec && \
        /usr/bin/install -o root -g wheel -m 4755 '\(src)' '\(path)'" \
        with administrator privileges
        """
        if let error = runAppleScript(script) { return error }
        guard isInstalled else { return "The helper did not appear at \(path)." }
        return run(["check"]) == .ok ? nil : "Installed, but the SMC still refused the write."
    }

    @MainActor
    static func uninstall() -> String? {
        let script = """
        do shell script "/bin/rm -f '\(path)'" with administrator privileges
        """
        return runAppleScript(script)
    }

    /// nil on success; the user cancelling the password prompt reads as a
    /// cancel, not an error worth shouting about.
    @MainActor
    private static func runAppleScript(_ source: String) -> String? {
        var errorInfo: NSDictionary?
        NSAppleScript(source: source)?.executeAndReturnError(&errorInfo)
        guard let errorInfo else { return nil }
        let code = errorInfo[NSAppleScript.errorNumber] as? Int ?? 0
        if code == -128 { return "Cancelled." }          // user dismissed the prompt
        return errorInfo[NSAppleScript.errorMessage] as? String ?? "Authorization failed."
    }

    // MARK: - commands

    static func setRPM(index: Int, rpm: Double) -> Result {
        run(["rpm", String(index), String(Int(rpm.rounded()))])
    }

    static func setAuto(index: Int) -> Result {
        run(["auto", String(index)])
    }

    static func run(_ mode: String) -> Result { run(["mode", mode]) }

    @discardableResult
    private static func run(_ arguments: [String]) -> Result {
        guard isInstalled else { return .notInstalled }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: path)
        task.arguments = arguments
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        do {
            try task.run()
            task.waitUntilExit()
            return task.terminationStatus == 0 ? .ok : .failed
        } catch {
            return .failed
        }
    }
}
