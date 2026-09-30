import SwiftUI
import AppKit

@main
struct KelvinApp: App {
    // The models are owned behind a container whose objectWillChange NEVER
    // fires. The App observes `deps` (not Monitor/Caffeinator directly), so the
    // Scene body is built ONCE instead of on every 2 s sensor tick. Re-hosting
    // the whole scene that often is what leaked Observation registrations on
    // macOS 26 and kept the MenuBarExtra popover's hidden view tree in a
    // perpetual relayout (100% CPU, ~120 MB/day growth). See MenuBarPresentation.
    @StateObject private var deps = AppDeps()
    @StateObject private var presentation = MenuBarPresentation()
    @Environment(\.openWindow) private var openWindow

    private var monitor: Monitor { deps.monitor }
    private var caffeinator: Caffeinator { deps.caffeinator }

    var body: some Scene {
        let _ = Churn.mark("App.body")
        MenuBarExtra {
            // Renders live content only while the popover is actually open;
            // closed, it is inert (see PopoverRoot / MenuBarPresentation).
            PopoverRoot(presentation: presentation, monitor: monitor, caffeinator: caffeinator) {
                NSApp.activate(ignoringOtherApps: true)
                openMain()
            }
        } label: {
            MenuBarLabel()
                // `Kelvin.app --window` opens straight to the main window;
                // `--fan-control` and `--caffeinator` open those windows.
                .task {
                    quitIfAlreadyRunning()
                    // The launch agent passes --caffeinate so a login session
                    // starts caffeinated whatever the saved preference says.
                    if CommandLine.arguments.contains("--caffeinate"), !caffeinator.active {
                        caffeinator.start()
                    }
                    if CommandLine.arguments.contains("--window") { openMain() }
                    if CommandLine.arguments.contains("--caffeinator") {
                        NSApp.setActivationPolicy(.regular)
                        openWindow(id: "caffeinator")
                        NSApp.activate(ignoringOtherApps: true)
                    }
                    if CommandLine.arguments.contains("--fan-control") {
                        monitor.editingFan = 0
                        NSApp.setActivationPolicy(.regular)
                        openWindow(id: "fan-control")
                        NSApp.activate(ignoringOtherApps: true)
                    }
                }
        }
        .menuBarExtraStyle(.window)

        Window("Caffeinator", id: "caffeinator") {
            CaffeinatorSettingsView(caffeinator: caffeinator)
        }
        .windowResizability(.contentSize)

        Window("Fan Control", id: "fan-control") {
            FanControlView(monitor: monitor)
        }
        .windowResizability(.contentSize)

        Window(monitor.hardwareName, id: "main") {
            MainWindowView(monitor: monitor)
                .onAppear { NSApp.setActivationPolicy(.regular) }
                .onDisappear { NSApp.setActivationPolicy(.accessory) }
        }
        .defaultSize(width: 1150, height: 900)
        .windowResizability(.contentMinSize)
    }

    /// The launch agent and a manual open can race; keep the older instance so
    /// two Kelvins never fight over the fans.
    private func quitIfAlreadyRunning() {
        guard let id = Bundle.main.bundleIdentifier else { return }
        let mine = NSRunningApplication.current
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: id)
            .filter { $0.processIdentifier != mine.processIdentifier }
        guard let oldest = others.compactMap(\.launchDate).min(),
              let myLaunch = mine.launchDate, myLaunch > oldest else { return }
        NSApp.terminate(nil)
    }

    private func openMain() {
        NSApp.setActivationPolicy(.regular)
        if let existing = NSApp.windows.first(where: { $0.identifier?.rawValue.contains("main") == true }) {
            existing.makeKeyAndOrderFront(nil)
        } else {
            openWindow(id: "main")
        }
        NSApp.activate(ignoringOtherApps: true)
    }
}

/// Owns the app's long-lived models without re-publishing their changes. The
/// App observes THIS via @StateObject; because it never emits objectWillChange,
/// the Scene body is built once rather than on every sensor tick.
@MainActor
final class AppDeps: ObservableObject {
    let monitor = Monitor()
    let caffeinator = Caffeinator()
}

/// Tracks whether the MenuBarExtra popover is actually on screen.
///
/// The popover is a self-sizing menu window whose hosted SwiftUI tree, on
/// macOS 26, leaks Observation registrations and re-runs a full (recursive)
/// layout pass every time it is re-evaluated — even while closed and off
/// screen. Re-drawing the 25-view tree on every 2 s sensor tick for days pinned
/// a core at 100% and grew the footprint ~120 MB/day (the pinned-frame fix cut
/// the window's outer sizing pass but not this inner re-layout). So PopoverRoot
/// shows the live content ONLY while `isOpen`; closed, it is an inert
/// placeholder that observes nothing. Open/close is read from the popover
/// window's key state and its visibility.
@MainActor
final class MenuBarPresentation: ObservableObject {
    @Published private(set) var isOpen = false
    private var poll: Timer?

    init() {
        // Fast path: the popover window becomes key the instant it opens, so the
        // live content is in place before the first frame is drawn.
        let nc = NotificationCenter.default
        nc.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let w = note.object as? NSWindow, Self.isPopover(w) else { return }
                self?.setOpen(true)
            }
        }
        nc.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let w = note.object as? NSWindow, Self.isPopover(w) else { return }
                self?.setOpen(false)
            }
        }
        // Ground-truth safety net: reconcile against whether a popover window is
        // actually on screen, so a missed notification can never strand the
        // popover blank (it shows content) or spinning (it goes inert). Cheap —
        // a bool check over a handful of windows, and it re-renders SwiftUI only
        // when the open/closed state actually flips. .common so it keeps
        // reconciling while a menu or picker is tracking.
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.reconcile() }
        }
        RunLoop.main.add(t, forMode: .common)
        poll = t
    }

    private func reconcile() {
        setOpen(NSApp.windows.contains { Self.isPopover($0) && $0.isVisible })
    }

    private func setOpen(_ open: Bool) {
        guard isOpen != open else { return }
        isOpen = open
        DiagLog.log("popover: \(open ? "opened" : "closed")")
    }

    /// The MenuBarExtra(.window) content window is the private class
    /// `MenuBarExtraWindow`; match it by name rather than linking against it.
    private static func isPopover(_ w: NSWindow) -> Bool {
        String(describing: type(of: w)).contains("MenuBarExtra")
    }
}

/// Gates the menu-bar popover's live content on whether it is actually open.
/// Observes ONLY `presentation`, so while the popover is closed nothing here
/// re-renders on the 2 s sensor tick. `monitor`/`caffeinator` are held as plain
/// references (reading `dormant` at open time creates no subscription); the
/// live views take their own @ObservedObject dependencies once shown.
struct PopoverRoot: View {
    @ObservedObject var presentation: MenuBarPresentation
    let monitor: Monitor
    let caffeinator: Caffeinator
    var openMainWindow: () -> Void

    var body: some View {
        let _ = Churn.mark("PopoverRoot")
        Group {
            if presentation.isOpen {
                if monitor.dormant {
                    DormantView(monitor: monitor, caffeinator: caffeinator)
                } else {
                    PopoverView(monitor: monitor, caffeinator: caffeinator, openMainWindow: openMainWindow)
                }
            } else {
                // Inert, fixed-size, observes nothing: nothing to leak or
                // relayout while the menu is closed.
                Color.clear.frame(width: 300, height: 700)
            }
        }
    }
}

/// The status item's entire world: three values that change rarely. The label
/// observes THIS instead of Monitor/Caffeinator because the MenuBarExtra label
/// hosting leaks a handful of Observation registrations on every re-render
/// (macOS 26): observing Monitor re-rendered it every 2 s tick, which grew to
/// ~1M leaked registrations and a 30-second beachball after days of uptime.
/// Values are deduplicated on the way in, so the label re-renders only when
/// the menu bar would actually look different.
@MainActor
final class MenuBarState: ObservableObject {
    static let shared = MenuBarState()
    @Published private(set) var text: String?      // smoothed temp digits, nil = "--"
    @Published private(set) var dormant = false
    @Published private(set) var caffeinated = false

    func set(text: String?) { if self.text != text { self.text = text } }
    func set(dormant: Bool) { if self.dormant != dormant { self.dormant = dormant } }
    func set(caffeinated: Bool) { if self.caffeinated != caffeinated { self.caffeinated = caffeinated } }
}

/// The status item's own view. MenuBarExtra does not reliably re-render a label
/// built inline in the App's body when an observed object changes; a dedicated
/// View with its own @ObservedObject dependencies does update in place.
struct MenuBarLabel: View {
    @ObservedObject private var state = MenuBarState.shared

    /// 0 = dormant (dimmed cup on its own), 1 = running (bright cup and the
    /// temperature). Stepped by hand rather than with .animation(): the status
    /// item redraws on state changes, not on SwiftUI's animation timeline.
    @State private var fade: Double = 0

    var body: some View {
        let _ = Churn.mark("MenuBarLabel")
        // Drawn as one non-template image. The menu bar re-tints template
        // images to full-strength label colour, which threw away both
        // .opacity() and a foreground tint — baking the alpha into the pixels
        // is the only way the dimming survives.
        Image(nsImage: MenuBarIcon.render(text: fade > 0.02 ? text : nil,
                                          fade: fade))
            .renderingMode(.original)
            .task(id: state.dormant) {
                await animate(to: state.dormant ? 0 : 1)
            }
    }

    private var text: String {
        (state.text ?? "--") + (state.caffeinated ? "\u{2022}" : "\u{00B0}")
    }

    private func animate(to target: Double) async {
        let steps = 18
        let start = fade
        guard abs(target - start) > 0.001 else { return }
        DiagLog.log("menu bar: fading \(start > target ? "out to dormant" : "in to running")")
        for step in 1...steps {
            try? await Task.sleep(nanoseconds: 25_000_000)
            fade = start + (target - start) * Double(step) / Double(steps)
        }
        fade = target
    }

}

/// What the cup shows once Kelvin has been quit: one item, and a way out.
struct DormantView: View {
    @ObservedObject var monitor: Monitor
    @ObservedObject var caffeinator: Caffeinator

    var body: some View {
        let _ = Churn.mark("DormantView")
        VStack(alignment: .leading, spacing: 6) {
            Button {
                monitor.wake()
                if caffeinator.activateAtLaunch { caffeinator.start() }
            } label: {
                Text("Launch Kelvin")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .font(.system(size: 13))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(width: 170)
    }
}
