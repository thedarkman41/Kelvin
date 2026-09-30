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

    private let assertion = SleepAssertion()
    private var ticker: Timer?

    /// -u without -t is a five second assertion; a week is our stand-in for
    /// "indefinite" in that case. The week is a safety cap only — the assertion
    /// is renewed on a background timer long before it, so it never expires in
    /// place (a wedged main thread must not be able to let the Mac fall asleep).
    private let indefiniteWithUserActive: TimeInterval = 7 * 24 * 3600

    /// How often the background timer relaunches an "indefinite" -u assertion.
    /// Far below the weekly cap, so drift or a paused timer still has days of
    /// slack, and cheap enough to run forever (a new caffeinate every 6 h).
    private let renewInterval: TimeInterval = 6 * 3600

    init() {
        load()
        // The assertion's own child can end without us asking — a crash, a kill,
        // or the weekly -t cap slipping past the renew. That fires here (off the
        // main thread, hopped back on) so the UI reflects it and an indefinite
        // session comes straight back up.
        assertion.onUnexpectedExit = { [weak self] in
            Task { @MainActor in self?.assertionExited() }
        }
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
        // Only the indefinite + -u case carries a finite -t (the weekly cap) that
        // has to be outrun; everything else either has the user's own timeout or
        // no timeout at all, so it needs no background renew.
        let renewEvery: TimeInterval? = (duration == .indefinite && keepAppsActive) ? renewInterval : nil
        assertion.arm(args: arguments(), renewEvery: renewEvery)
        guard assertion.isArmed else {
            NSLog("Kelvin: caffeinate failed to launch")
            return
        }
        active = true
        MenuBarState.shared.set(caffeinated: true)
        endsAt = duration.seconds.map { Date().addingTimeInterval($0) }
        tick()
    }

    func stop() {
        assertion.disarm()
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
        active = false
        MenuBarState.shared.set(caffeinated: false)
        endsAt = nil
        remaining = nil
    }

    /// The caffeinate child ended on its own. A finite duration running out is
    /// expected — go quiet. An indefinite session must not end this way (the
    /// background renew keeps it alive), so if it does it's a crash or kill:
    /// bring it back immediately rather than leave the Mac free to sleep.
    private func assertionExited() {
        guard active else { return }
        if duration == .indefinite {
            DiagLog.warn("caffeinate: assertion exited unexpectedly — re-arming")
            start()
        } else {
            childExited()
        }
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

// MARK: - the OS assertion

/// The real sleep assertion: a caffeinate(8) child whose lifetime *is* the
/// assertion. It lives outside the @MainActor so its renewal never waits on the
/// main thread — a layout storm that pegs main at 100% must not be able to let
/// a keep-awake lapse. When `renewEvery` is set (the indefinite -u case, whose
/// caffeinate carries a weekly -t cap), a background dispatch timer relaunches
/// the child that often: a fresh caffeinate is started *before* the old one is
/// retired, so the underlying assertion is continuous across the swap and the
/// cap is never reached. All state is guarded by one lock; the class is safe to
/// drive from the main actor and the timer queue at once.
final class SleepAssertion {
    private let lock = NSLock()
    private var child: Process?
    private var args: [String] = []
    private var renewEvery: TimeInterval?
    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "com.darkstar.Kelvin.caffeine", qos: .utility)

    /// Called (on an arbitrary thread) when the child ends without a disarm or
    /// a renew asking it to — a crash, an external kill, or the -t cap slipping
    /// past the renew. Never called for a swap the timer itself performs.
    var onUnexpectedExit: (() -> Void)?

    /// Bring the assertion up with `args`, replacing any current one. With
    /// `renewEvery` set, schedule the background relaunch.
    func arm(args: [String], renewEvery: TimeInterval?) {
        lock.lock()
        timer?.cancel(); timer = nil
        retire(&child)
        self.args = args
        self.renewEvery = renewEvery
        spawnLocked()
        if child != nil { scheduleLocked() }   // no renew timer if it never came up
        lock.unlock()
    }

    func disarm() {
        lock.lock()
        timer?.cancel(); timer = nil
        renewEvery = nil
        retire(&child)
        lock.unlock()
    }

    var isArmed: Bool {
        lock.lock(); defer { lock.unlock() }
        return child?.isRunning == true
    }

    /// Spawn a caffeinate child from `args` and store it. Caller holds the lock.
    private func spawnLocked() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        p.terminationHandler = { [weak self] proc in
            guard let self else { return }
            self.lock.lock()
            let current = (self.child === proc)   // false once a renew/disarm moved on
            self.lock.unlock()
            if current { self.onUnexpectedExit?() }
        }
        do {
            try p.run()
            child = p
        } catch {
            NSLog("Kelvin: caffeinate failed to launch: \(error)")
        }
    }

    /// Terminate a child without tripping its unexpected-exit callback. Caller
    /// holds the lock.
    private func retire(_ proc: inout Process?) {
        if let proc, proc.isRunning {
            proc.terminationHandler = nil
            proc.terminate()
        }
        proc = nil
    }

    /// (Re)create the background renew timer. Caller holds the lock.
    private func scheduleLocked() {
        guard let every = renewEvery else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + every, repeating: every, leeway: .seconds(60))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            DiagLog.log("caffeinate: renewing indefinite assertion")
            self.lock.lock()
            let previous = self.child
            self.child = nil
            self.spawnLocked()
            var old = previous
            self.retire(&old)
            self.lock.unlock()
        }
        timer = t
        t.resume()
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
