import SwiftUI
import AppKit

@main
struct KelvinApp: App {
    @StateObject private var monitor = Monitor()
    @StateObject private var caffeinator = Caffeinator()
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        let _ = Churn.mark("App.body")
        MenuBarExtra {
            if monitor.dormant {
                DormantView(monitor: monitor, caffeinator: caffeinator)
            } else {
                PopoverView(monitor: monitor, caffeinator: caffeinator) {
                    NSApp.activate(ignoringOtherApps: true)
                    openMain()
                }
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
