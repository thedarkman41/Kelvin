import SwiftUI
import AppKit

// Caffeinator — Kelvin's sleep blocker, driven by /usr/bin/caffeinate(8).
//
// From the man page: with no flags caffeinate only prevents idle sleep, so we
// always pass -d (display) and -i (system idle). "Keep apps active" adds -u,
// which declares the user active and keeps the screen saver away — but -u
// defaults to a five second timeout unless -t is given, so an indefinite
// session with -u has to carry a long explicit timeout. Assertions live as long
// as the caffeinate process, so stopping is just terminating the child.

enum CaffeineDuration: String, CaseIterable, Identifiable, Codable {
    case indefinite = "Indefinitely"
    case fiveMinutes = "5 minutes"
    case fifteenMinutes = "15 minutes"
    case thirtyMinutes = "30 minutes"
    case oneHour = "1 hour"
    case twoHours = "2 hours"
    case fiveHours = "5 hours"

    var id: String { rawValue }

    var seconds: TimeInterval? {
        switch self {
        case .indefinite:     return nil
        case .fiveMinutes:    return 5 * 60
        case .fifteenMinutes: return 15 * 60
        case .thirtyMinutes:  return 30 * 60
        case .oneHour:        return 3600
        case .twoHours:       return 2 * 3600
        case .fiveHours:      return 5 * 3600
        }
    }
}

@MainActor
final class Caffeinator: ObservableObject {
    @Published private(set) var active = false
    @Published private(set) var endsAt: Date?
    @Published private(set) var remaining: TimeInterval?

    @Published var duration: CaffeineDuration = .indefinite { didSet { save() } }
    @Published var activateAtLaunch = false { didSet { save() } }
    @Published var deactivateOnManualSleep = false { didSet { save() } }
    @Published var keepAppsActive = false { didSet { save() } }

    private var task: Process?
    private var ticker: Timer?

    /// -u without -t is a five second assertion; a week is our stand-in for
    /// "indefinite" in that case, and it is renewed whenever the app restarts.
    private let indefiniteWithUserActive: TimeInterval = 7 * 24 * 3600

    init() {
        load()
        ChurnWatchdog.shared.addContext { [weak self] in
            guard let self else { return "caffeinator: gone" }
            return "caffeinator: active=\(self.active) remaining=\(self.remaining.map { Fmt.duration($0) } ?? "-") "
                 + "keepAppsActive=\(self.keepAppsActive)"
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.deactivateOnManualSleep, self.active else { return }
                    self.stop()
                }
            }
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.stop() }
            }
        if activateAtLaunch { start() }
        ticker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    // MARK: - control

    func toggle() { active ? stop() : start() }

    func start() {
        stop()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
        process.arguments = arguments()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [weak self] _ in
            Task { @MainActor in self?.childExited() }
        }
        do {
            try process.run()
        } catch {
            NSLog("Kelvin: caffeinate failed to launch: \(error)")
            return
        }
        task = process
        active = true
        MenuBarState.shared.set(caffeinated: true)
        endsAt = duration.seconds.map { Date().addingTimeInterval($0) }
        tick()
    }

    func stop() {
        if let task, task.isRunning {
            task.terminationHandler = nil
            task.terminate()
        }
        task = nil
        active = false
        MenuBarState.shared.set(caffeinated: false)
        endsAt = nil
        remaining = nil
    }

    /// Restart in place so a settings change takes effect immediately.
    func reapplyIfActive() {
        guard active else { return }
        start()
    }

    private func arguments() -> [String] {
        // -w ties the assertion to Kelvin's own lifetime: if Kelvin quits or
        // crashes, caffeinate exits with it instead of leaving the Mac awake.
        var args = ["-d", "-i", "-w", String(ProcessInfo.processInfo.processIdentifier)]
        if keepAppsActive { args.append("-u") } // declare the user active
        if let seconds = duration.seconds {
            args += ["-t", String(Int(seconds))]
        } else if keepAppsActive {
            args += ["-t", String(Int(indefiniteWithUserActive))]
        }
        return args
    }

    private func childExited() {
        task = nil
        active = false
        MenuBarState.shared.set(caffeinated: false)
        endsAt = nil
        remaining = nil
    }

    /// Only publish when something actually changed — an unconditional
    /// assignment here would redraw every observer once a second.
    private func tick() {
        guard active, let endsAt else {
            if remaining != nil { remaining = nil }
            return
        }
        let left = max(endsAt.timeIntervalSinceNow, 0)
        if remaining.map({ abs($0 - left) >= 1 }) ?? true { remaining = left }
        if left <= 0 { stop() }
    }

    var statusText: String {
        guard active else { return "Sleep allowed" }
        if let remaining { return "Awake for \(Fmt.duration(remaining))" }
        return "Awake indefinitely"
    }

    // MARK: - persistence

    private struct Settings: Codable {
        var duration: CaffeineDuration
        var activateAtLaunch: Bool
        var deactivateOnManualSleep: Bool
        var keepAppsActive: Bool
    }

    private func save() {
        let settings = Settings(duration: duration,
                                activateAtLaunch: activateAtLaunch,
                                deactivateOnManualSleep: deactivateOnManualSleep,
                                keepAppsActive: keepAppsActive)
        if let data = try? JSONEncoder().encode(settings) {
            UserDefaults.standard.set(data, forKey: "caffeinator")
        }
    }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: "caffeinator"),
              let settings = try? JSONDecoder().decode(Settings.self, from: data) else { return }
        duration = settings.duration
        activateAtLaunch = settings.activateAtLaunch
        deactivateOnManualSleep = settings.deactivateOnManualSleep
        keepAppsActive = settings.keepAppsActive
    }
}

// MARK: - cup

/// Empty cup when sleep is allowed, steaming full cup when it isn't. Drop
/// caffeine-on.png / caffeine-off.png in Resources/ to use your own artwork.
struct CupIcon: View {
    let active: Bool
    var size: CGFloat = 22

    private static let on = Bundle.main.image(forResource: "caffeine-on")
    private static let off = Bundle.main.image(forResource: "caffeine-off")

    var body: some View {
        if let custom = active ? CupIcon.on : CupIcon.off {
            Image(nsImage: custom)
                .resizable()
                .interpolation(.high)
                .frame(width: size, height: size)
        } else {
            drawn
        }
    }

    private var drawn: some View {
        ZStack {
            if active {
                Steam(size: size)
                    .stroke(Color(white: 0.95), style: StrokeStyle(lineWidth: size * 0.055,
                                                                   lineCap: .round))
                    .frame(width: size, height: size)
            }
            Image(systemName: active ? "cup.and.saucer.fill" : "cup.and.saucer")
                .font(.system(size: size * 0.62))
                .foregroundStyle(Color(white: active ? 0.97 : 0.72))
                .offset(y: size * 0.12)
        }
        .frame(width: size, height: size)
    }
}

/// Three curls of steam above the cup.
private struct Steam: Shape {
    let size: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let width = rect.width
        let top = rect.minY + width * 0.02
        let height = width * 0.24
        for i in 0..<3 {
            let x = rect.minX + width * (0.30 + 0.20 * CGFloat(i))
            path.move(to: CGPoint(x: x, y: top + height))
            path.addCurve(to: CGPoint(x: x, y: top),
                          control1: CGPoint(x: x + width * 0.10, y: top + height * 0.62),
                          control2: CGPoint(x: x - width * 0.10, y: top + height * 0.38))
        }
        return path
    }
}

// MARK: - popover row

struct CaffeinatorRow: View {
    @ObservedObject var caffeinator: Caffeinator
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let _ = Churn.mark("CaffeinatorRow")
        HStack(spacing: 8) {
            CupIcon(active: caffeinator.active, size: 24)
                .frame(width: 26)
            VStack(alignment: .leading, spacing: 1) {
                Text("Caffeinator").font(.system(size: 12, weight: .medium))
                Text(caffeinator.statusText)
                    .font(.system(size: 11))
                    .foregroundStyle(caffeinator.active ? Palette.green : .secondary)
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .onTapGesture { caffeinator.toggle() }
        .contextMenu {
            Button("Settings…") {
                NSApp.setActivationPolicy(.regular)
                openWindow(id: "caffeinator")
                NSApp.activate(ignoringOtherApps: true)
            }
        }
        .help(caffeinator.active
              ? "Click to allow sleep again. Right-click for settings."
              : "Click to keep this Mac awake. Right-click for settings.")
    }
}

// MARK: - settings window

struct CaffeinatorSettingsView: View {
    @ObservedObject var caffeinator: Caffeinator
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let _ = Churn.mark("CaffeinatorSettingsView")
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top, spacing: 18) {
                CupIcon(active: caffeinator.active, size: 76)
                VStack(alignment: .leading, spacing: 10) {
                    Text("Caffeinator keeps this Mac awake. Click the cup in Kelvin's menu bar "
                         + "popover to switch it on, click it again to allow sleep.")
                        .fixedSize(horizontal: false, vertical: true)
                    Text("Right-click the row to come back to these settings.")
                        .foregroundStyle(Color(white: 0.65))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.system(size: 12))
            }

            HStack(spacing: 12) {
                Text("Default duration:").font(.system(size: 12))
                Picker("", selection: $caffeinator.duration) {
                    ForEach(CaffeineDuration.allCases) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden()
                .frame(width: 180)
                .onChange(of: caffeinator.duration) { _, _ in caffeinator.reapplyIfActive() }
                Spacer()
            }

            VStack(alignment: .leading, spacing: 8) {
                Toggle("Activate when starting Kelvin", isOn: $caffeinator.activateAtLaunch)
                Toggle("Deactivate when device goes to sleep manually",
                       isOn: $caffeinator.deactivateOnManualSleep)
            }
            .toggleStyle(.checkbox)
            .font(.system(size: 12))

            Divider()

            VStack(alignment: .leading, spacing: 3) {
                Toggle("Keep apps active", isOn: $caffeinator.keepAppsActive)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 12))
                    .onChange(of: caffeinator.keepAppsActive) { _, _ in caffeinator.reapplyIfActive() }
                Text("Prevents apps from becoming inactive and the screen saver from starting "
                     + "(caffeinate -u). With no duration set this holds for a week at a time.")
                    .font(.system(size: 11))
                    .foregroundStyle(Color(white: 0.55))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 20)
            }

            Spacer(minLength: 0)

            HStack {
                Text(caffeinator.statusText)
                    .font(.system(size: 11))
                    .foregroundStyle(caffeinator.active ? Palette.green : Color(white: 0.6))
                Spacer()
                Button(caffeinator.active ? "Deactivate" : "Activate") { caffeinator.toggle() }
                Button("Close") { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .tint(Palette.accent)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 560, height: 400)
        .background(Palette.panel)
        .preferredColorScheme(.dark)
    }
}
