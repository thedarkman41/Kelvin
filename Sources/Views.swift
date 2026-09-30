import AppKit
import SwiftUI

enum Palette {
    static let green  = Color(red: 0.24, green: 0.78, blue: 0.31)
    static let yellow = Color(red: 1.00, green: 0.84, blue: 0.04)
    static let red    = Color(red: 0.98, green: 0.30, blue: 0.30)
    static let track  = Color(white: 0.16)
    static let panel  = Color(white: 0.11)
    static let header = Color(white: 0.17)
    static let sidebar = Color(white: 0.13)
    static let hairline = Color(white: 0.25)
    static let accent = Color(red: 0.98, green: 0.36, blue: 0.36)
}

// MARK: - shared bits

/// The fan badge next to a fan's name. Drops in Resources/fan.png when the
/// bundle carries one, otherwise draws the same shape: grey blades on a dark
/// plate with the amber LED strip along the bottom edge.
struct FanIcon: View {
    var size: CGFloat = 30
    private static let custom: NSImage? = Bundle.main.image(forResource: "fan")

    var body: some View {
        if let custom = FanIcon.custom {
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
            RoundedRectangle(cornerRadius: size * 0.12)
                .fill(LinearGradient(colors: [Color(white: 0.42), Color(white: 0.24)],
                                     startPoint: .top, endPoint: .bottom))
            RoundedRectangle(cornerRadius: size * 0.12)
                .strokeBorder(Color(white: 0.55), lineWidth: max(1, size * 0.03))
            Image(systemName: "fanblades.fill")
                .font(.system(size: size * 0.62))
                .foregroundStyle(Color(white: 0.82))
            VStack {
                Spacer()
                RoundedRectangle(cornerRadius: size * 0.04)
                    .fill(Color(red: 1.0, green: 0.76, blue: 0.15))
                    .frame(height: size * 0.09)
                    .padding(.horizontal, size * 0.16)
                    .padding(.bottom, size * 0.07)
            }
        }
        .frame(width: size, height: size)
    }
}

/// Value bar with a tick at the session peak, as in the main window rows.
struct ValueBar: View {
    let fraction: Double
    let peakFraction: Double
    let color: Color
    var height: CGFloat = 13

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Rectangle().fill(Palette.track)
                Rectangle().fill(color).frame(width: max(2, geo.size.width * fraction))
                if peakFraction > 0.01 {
                    Rectangle()
                        .fill(Color(white: 0.75))
                        .frame(width: 2, height: height - 3)
                        .offset(x: min(geo.size.width - 2, geo.size.width * peakFraction))
                }
            }
        }
        .frame(height: height)
        .clipShape(RoundedRectangle(cornerRadius: 2))
    }
}

struct SectionHeader: View {
    let symbol: String
    let title: String
    var trailing: AnyView? = nil

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 14))
                .foregroundStyle(Color(white: 0.85))
            Text(title).font(.system(size: 13, weight: .semibold)).fixedSize()
            Spacer()
            if let trailing { trailing }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Palette.header)
    }
}

// MARK: - menu bar popover

struct PopoverView: View {
    @ObservedObject var monitor: Monitor
    @ObservedObject var caffeinator: Caffeinator
    var openMainWindow: () -> Void

    var body: some View {
        let _ = Churn.mark("PopoverView")
        VStack(spacing: 0) {
            SectionHeader(symbol: "fanblades", title: "Fans",
                          trailing: AnyView(FanModePicker(monitor: monitor).frame(width: 172)))
            VStack(spacing: 10) {
                CaffeinatorRow(caffeinator: caffeinator)
                Divider()
                ForEach(monitor.fans) { fan in
                    HStack(alignment: .center, spacing: 8) {
                        FanIcon(size: 26)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(fan.name).font(.system(size: 12, weight: .medium))
                            Text(fanSubtitle(fan))
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        .frame(width: 96, alignment: .leading)
                        ValueBar(fraction: fan.fraction, peakFraction: 0, color: Palette.green)
                    }
                    .contentShape(Rectangle())
                    .contextMenu { FanContextMenu(monitor: monitor, fan: fan) }
                }
                HelperBanner(monitor: monitor)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Divider()
            SectionHeader(symbol: "rectangle.on.rectangle", title: monitor.gpuName)
            Divider()
            SectionHeader(symbol: "thermometer.medium", title: "Temperatures",
                          trailing: AnyView(UnitPicker(monitor: monitor)))

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(groups.enumerated()), id: \.offset) { idx, group in
                        if idx > 0 {
                            Divider().padding(.vertical, 7).padding(.horizontal, 12)
                        }
                        ForEach(group) { r in
                            HStack(spacing: 4) {
                                Text(r.name + ":")
                                    .foregroundStyle(Color(white: 0.85))
                                Text(monitor.temp(r.celsius))
                                    .fontWeight(.bold)
                                    .foregroundStyle(r.celsius >= 85 ? r.color : Color(white: 0.95))
                                Spacer(minLength: 0)
                            }
                            .font(.system(size: 11.5))
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 2)
                        }
                    }
                }
                .padding(.vertical, 8)
            }
            // Fills whatever height the fixed popover leaves after the fans,
            // headers and footer, so the sensor list scrolls within a window
            // whose overall size never has to be inferred from its contents.
            .frame(maxHeight: .infinity)

            Divider()
            HStack {
                Button("Show Main Window", action: openMainWindow)
                Spacer()
                Button("Quit") {
                    caffeinator.stop()
                    monitor.sleepDormant()
                }
            }
            .buttonStyle(.plain)
            .font(.system(size: 12))
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        // A fixed width AND height. MenuBarExtra(.window) sizes its window to
        // fit the content, which means AppKit runs a content fitting-size pass
        // (updateConstraintsIfNeeded → SwiftUI updateViewConstraints) on the
        // popover window every display cycle — even while it is closed. On
        // macOS 26 that pass over this tree (a ScrollView plus width-dependent
        // text) fails to converge and recurses forever: the main thread pegs at
        // 100% inside CA::Transaction::commit and never turns the run loop again
        // (footprint ~1 GB, machine-wide sluggishness). Pinning the height too
        // gives the window an explicit size, so there is no fitting-size pass to
        // recurse in — the inner ScrollView above absorbs the slack. 700 matches
        // the height the popover settled at when it was still content-sized.
        .frame(width: 300, height: 700)
    }

    private func fanSubtitle(_ fan: FanReading) -> String {
        let rpm = "\(Int(fan.rpm)) RPM"
        return monitor.control(for: fan.index).isCustom ? rpm + " · custom" : rpm
    }

    /// Readings split into the visual groups the popover separates with rules.
    private var groups: [[Reading]] {
        let order: [SensorCategory] = [.cpu, .gpu, .lcd, .logicBoard, .memory, .powerSupply, .thunderbolt, .other]
        return order.compactMap { cat in
            let rows = monitor.readings.filter { $0.category == cat }
            return rows.isEmpty ? nil : rows
        }
    }
}

/// °C / °F, next to the Temperatures header in both views.
struct UnitPicker: View {
    @ObservedObject var monitor: Monitor

    var body: some View {
        Picker("", selection: $monitor.unit) {
            ForEach(TempUnit.allCases) { Text($0.rawValue).tag($0) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.small)
        .frame(width: 88)
    }
}

struct FanModePicker: View {
    @ObservedObject var monitor: Monitor

    var body: some View {
        Picker("", selection: $monitor.fanMode) {
            ForEach(FanMode.allCases) { Text($0.rawValue).tag($0) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.small)
    }
}

// MARK: - main window

struct MainWindowView: View {
    @ObservedObject var monitor: Monitor
    @State private var category: SensorCategory = .all

    var body: some View {
        let _ = Churn.mark("MainWindowView")
        VStack(spacing: 0) {
            SectionHeader(symbol: "thermometer.medium", title: "Temperatures",
                          trailing: AnyView(HStack(spacing: 14) {
                              UnitPicker(monitor: monitor)
                              averages
                          }))
            Divider()
            HStack(spacing: 0) {
                sidebar
                Divider()
                sensorList
            }
            .layoutPriority(1)
            Divider()
            fansPanel
            Divider()
            DiagnosticsPanel(monitor: monitor)
        }
        .background(Palette.panel)
        .preferredColorScheme(.dark)
        .frame(minWidth: 900, minHeight: 720)
    }

    private var averages: some View {
        HStack(spacing: 12) {
            VStack(alignment: .trailing, spacing: 1) {
                Text("Average Computer:  \(monitor.temp(monitor.averageComputer))")
                Text("CPU:  \(monitor.temp(monitor.averageCPU))")
            }
            .font(.system(size: 11))
            .foregroundStyle(Color(white: 0.8))
            Menu {
                Toggle("Show unmapped sensors", isOn: $monitor.showUnmapped)
                Button("Refresh now") { monitor.refresh() }
                Divider()
                Toggle("Start Kelvin at Login", isOn: Binding(
                    get: { LoginItem.isEnabled },
                    set: { LoginItem.set($0) }))
                if monitor.helperInstalled {
                    Button("Remove Fan Control Helper…") { monitor.removeHelper() }
                } else {
                    Button("Set Up Fan Control…") { monitor.installHelper() }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 22)
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(visibleCategories) { cat in
                Button {
                    category = cat
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: cat.symbol).frame(width: 16)
                        Text(cat.rawValue).font(.system(size: 12, weight: .medium))
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(category == cat ? Palette.accent : .clear)
                    .foregroundStyle(category == cat ? Color.white : Color(white: 0.85))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
            }
            Spacer()
        }
        .padding(8)
        .frame(width: 200)
        .background(Palette.sidebar)
    }

    private var visibleCategories: [SensorCategory] {
        let present = Set(monitor.readings.map(\.category))
        return SensorCategory.allCases.filter { $0 == .all || present.contains($0) }
    }

    private var rows: [Reading] {
        category == .all ? monitor.readings : monitor.readings.filter { $0.category == category }
    }

    private var sensorList: some View {
        ScrollView {
            VStack(spacing: 1) {
                ForEach(rows) { r in
                    HStack(spacing: 0) {
                        Text(r.name)
                            .font(.system(size: 12))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(width: 290, alignment: .leading)
                        Text(monitor.temp(r.celsius))
                            .font(.system(size: 12))
                            .frame(width: 62, alignment: .trailing)
                            .padding(.trailing, 10)
                        ValueBar(fraction: r.fraction, peakFraction: r.peakFraction, color: r.color, height: 17)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 2)
                }
            }
            .padding(.vertical, 6)
        }
        .frame(maxWidth: .infinity)
        .background(Color(white: 0.09))
    }

    private func controlSummary(_ control: FanControl) -> String {
        switch control {
        case .system:
            return "automatic"
        case .constant(let rpm):
            return "constant \(Int(rpm)) RPM"
        case .sensor(let key, let from, let to):
            let name = monitor.readings.first { $0.key == key }?.name ?? key
            return "\(name) \(monitor.temp(from))–\(monitor.temp(to))"
        }
    }

    private var fansPanel: some View {
        VStack(spacing: 0) {
            SectionHeader(symbol: "fanblades", title: "Fans",
                          trailing: AnyView(FanModePicker(monitor: monitor).frame(width: 230)))
            VStack(alignment: .leading, spacing: 12) {
                ForEach(monitor.fans) { fan in
                    HStack(alignment: .top, spacing: 10) {
                        FanIcon(size: 30)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(fan.name).font(.system(size: 12))
                            Text("\(Int(fan.rpm)) RPM").font(.system(size: 12, weight: .bold))
                            if case let control = monitor.control(for: fan.index), control.isCustom {
                                Text(controlSummary(control)).font(.system(size: 10))
                                    .foregroundStyle(Palette.yellow)
                            }
                        }
                        .frame(width: 150, alignment: .leading)
                        VStack(spacing: 3) {
                            ValueBar(fraction: fan.fraction, peakFraction: 0, color: Palette.green, height: 15)
                            HStack {
                                Text("\(Int(fan.minRPM)) RPM")
                                Spacer()
                                Text("\(Int(fan.maxRPM)) RPM")
                            }
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        }
                    }
                    .contentShape(Rectangle())
                    .contextMenu { FanContextMenu(monitor: monitor, fan: fan) }
                }
                HelperBanner(monitor: monitor)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
        }
    }
}

// MARK: - diagnostics


/// A labelled stat block: title, big value, optional bar, optional detail rows.
struct StatCard<Content: View>: View {
    let title: String
    let symbol: String
    var value: String? = nil
    var fraction: Double? = nil
    var barColor: Color = Palette.green
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: symbol).font(.system(size: 10))
                Text(title).font(.system(size: 11, weight: .semibold))
                Spacer(minLength: 0)
                if let value {
                    Text(value).font(.system(size: 12, weight: .bold))
                }
            }
            .foregroundStyle(Color(white: 0.75))
            if let fraction {
                ValueBar(fraction: fraction, peakFraction: 0, color: barColor, height: 8)
            }
            content
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(white: 0.14), in: RoundedRectangle(cornerRadius: 6))
    }
}

/// Two-column key/value line used inside the cards.
struct StatLine: View {
    let label: String
    let value: String
    var emphasised = false

    var body: some View {
        HStack(spacing: 6) {
            Text(label).foregroundStyle(Color(white: 0.62))
            Spacer(minLength: 4)
            Text(value)
                .foregroundStyle(emphasised ? Color(white: 0.95) : Color(white: 0.85))
                .fontWeight(emphasised ? .semibold : .regular)
        }
        .font(.system(size: 11))
    }
}

struct DiagnosticsPanel: View {
    @ObservedObject var monitor: Monitor

    private let columns = [GridItem(.adaptive(minimum: 235), spacing: 10)]

    var body: some View {
        let _ = Churn.mark("DiagnosticsPanel")
        VStack(spacing: 0) {
            SectionHeader(symbol: "waveform.path.ecg", title: "Diagnostics")
            ScrollView {
                VStack(spacing: 10) {
                    LazyVGrid(columns: columns, spacing: 10) {
                        cpuCard
                        memoryCard
                        gpuCard
                        powerCard
                        networkCard
                        storageCard
                    }
                    HStack(alignment: .top, spacing: 10) {
                        diskActivity
                        networkActivity
                        uptime
                    }
                }
                .padding(12)
            }
            .frame(height: 330)
        }
    }

    // MARK: - utilisation

    private var cpuCard: some View {
        StatCard(title: "CPU Load", symbol: "cpu",
                 value: String(format: "%.0f%%", monitor.cpu.busy),
                 fraction: monitor.cpu.busy / 100,
                 barColor: monitor.cpu.busy > 85 ? Palette.yellow : Palette.green) {
            StatLine(label: "User / System",
                     value: String(format: "%.0f%% / %.0f%%", monitor.cpu.user, monitor.cpu.system))
            StatLine(label: "Load avg (1m, 5m, 15m)",
                     value: String(format: "%.2f  %.2f  %.2f",
                                   monitor.cpu.loadAverages.0,
                                   monitor.cpu.loadAverages.1,
                                   monitor.cpu.loadAverages.2))
            StatLine(label: "Cores", value: "\(monitor.cpu.cores)")
        }
    }

    private var memoryCard: some View {
        let m = monitor.memory
        return StatCard(title: "Memory", symbol: "memorychip",
                        value: "\(Fmt.bytes(Double(m.used))) / \(Fmt.bytes(Double(m.total)))",
                        fraction: m.usedFraction,
                        barColor: m.pressure > 70 ? Palette.yellow : Palette.green) {
            StatLine(label: "App / Wired / Compressed",
                     value: "\(Fmt.bytes(Double(m.app)))  \(Fmt.bytes(Double(m.wired)))  \(Fmt.bytes(Double(m.compressed)))")
            StatLine(label: "Cached files", value: Fmt.bytes(Double(m.cached)))
            StatLine(label: "Swap used",
                     value: m.swapUsed == 0 ? "none" : "\(Fmt.bytes(Double(m.swapUsed))) of \(Fmt.bytes(Double(m.swapTotal)))",
                     emphasised: m.swapUsed > 0)
            StatLine(label: "Memory pressure", value: String(format: "%.0f%%", m.pressure))
        }
    }

    private var gpuCard: some View {
        let g = monitor.gpu
        return StatCard(title: monitor.gpuName, symbol: "rectangle.on.rectangle",
                        value: g.utilization.map { String(format: "%.0f%%", $0) } ?? "—",
                        fraction: (g.utilization ?? 0) / 100,
                        barColor: (g.utilization ?? 0) > 85 ? Palette.yellow : Palette.green) {
            StatLine(label: "Activity", value: g.activity.map { String(format: "%.0f%%", $0) } ?? "—")
            StatLine(label: "Core clock", value: g.coreMHz.map { "\(Int($0)) MHz" } ?? "—")
            if let used = g.vramUsed, let total = g.vramTotal, total > 0 {
                StatLine(label: "VRAM", value: "\(Fmt.bytes(Double(used))) / \(Fmt.bytes(Double(total)))")
            }
            StatLine(label: "Power", value: g.powerWatts.map { String(format: "%.0f W", $0) } ?? "—")
        }
    }

    private var powerCard: some View {
        let p = monitor.power
        return StatCard(title: "Power Draw", symbol: "bolt",
                        value: p.system.map { String(format: "%.0f W", $0) } ?? "—") {
            StatLine(label: "CPU package", value: p.cpuPackage.map { String(format: "%.1f W", $0) } ?? "—")
            StatLine(label: "GPU rail", value: p.gpu.map { String(format: "%.1f W", $0) } ?? "—")
            Text("SMC power rails; the system figure includes the display.")
                .font(.system(size: 10))
                .foregroundStyle(Color(white: 0.45))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var networkCard: some View {
        let n = monitor.network
        return StatCard(title: "Network", symbol: "network",
                        value: "↓ \(Fmt.rate(n.downRate))") {
            StatLine(label: "Upload", value: Fmt.rate(n.upRate), emphasised: n.upRate > 0)
            StatLine(label: "Since boot ↓", value: Fmt.bytes(Double(n.totalIn)))
            StatLine(label: "Since boot ↑", value: Fmt.bytes(Double(n.totalOut)))
            StatLine(label: "Interfaces", value: n.interfaces.prefix(4).joined(separator: ", "))
        }
    }

    private var storageCard: some View {
        let s = monitor.storage
        return StatCard(title: s.volumeName, symbol: "internaldrive",
                        value: "\(Fmt.bytes(Double(s.free))) free",
                        fraction: s.usedFraction,
                        barColor: s.usedFraction > 0.9 ? Palette.yellow : Palette.green) {
            StatLine(label: "Used / Total",
                     value: "\(Fmt.bytes(Double(s.used))) / \(Fmt.bytes(Double(s.total)))")
            StatLine(label: "S.M.A.R.T.",
                     value: s.smart ?? "checking…",
                     emphasised: (s.smart ?? "Verified") != "Verified")
            StatLine(label: "Read since boot", value: Fmt.bytes(Double(s.bytesRead)))
            StatLine(label: "Written since boot", value: Fmt.bytes(Double(s.bytesWritten)))
        }
    }

    // MARK: - lists

    private var diskActivity: some View {
        listCard("Top Disk Activity", symbol: "internaldrive") {
            if monitor.diskTop.isEmpty {
                Text("sampling…").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            ForEach(monitor.diskTop) { p in
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 8) {
                        Text(p.name).font(.system(size: 12)).lineLimit(1)
                        Spacer(minLength: 4)
                        Text(Fmt.rate(p.rate)).font(.system(size: 12, weight: .medium))
                    }
                    HStack(spacing: 8) {
                        Text("R \(Fmt.bytes(p.readRate))/s   W \(Fmt.bytes(p.writeRate))/s")
                        Spacer(minLength: 4)
                        Text("total R \(Fmt.bytes(Double(p.totalRead)))  W \(Fmt.bytes(Double(p.totalWritten)))")
                    }
                    .font(.system(size: 10))
                    .foregroundStyle(Color(white: 0.55))
                }
            }
        }
    }

    private var networkActivity: some View {
        listCard("Top Network Processes", symbol: "network") {
            if monitor.netTop.isEmpty {
                Text("sampling…").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            ForEach(monitor.netTop) { p in
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 8) {
                        Text(p.name).font(.system(size: 12)).lineLimit(1)
                        Spacer(minLength: 4)
                        Text(Fmt.rate(p.rate)).font(.system(size: 12, weight: .medium))
                    }
                    HStack(spacing: 8) {
                        Text("↓ \(Fmt.bytes(p.inRate))/s   ↑ \(Fmt.bytes(p.outRate))/s")
                        Spacer(minLength: 4)
                        Text("total ↓ \(Fmt.bytes(Double(p.totalIn)))  ↑ \(Fmt.bytes(Double(p.totalOut)))")
                    }
                    .font(.system(size: 10))
                    .foregroundStyle(Color(white: 0.55))
                }
            }
        }
    }

    private var uptime: some View {
        listCard("Uptime & Startup", symbol: "clock") {
            StatLine(label: "Time since last boot", value: Fmt.duration(monitor.boot.uptime), emphasised: true)
            StatLine(label: "Booted at", value: monitor.boot.bootDate.map(Fmt.clock) ?? "unknown")
            StatLine(label: "Startup to login window",
                     value: monitor.boot.toLoginWindow.map(Fmt.duration) ?? "unknown")
            StatLine(label: "Startup to desktop",
                     value: monitor.boot.toDesktop.map(Fmt.duration) ?? "unknown")
            Text("Measured from the kernel's boot timestamp; \"to desktop\" includes any "
                 + "time spent at the login screen.")
                .font(.system(size: 10))
                .foregroundStyle(Color(white: 0.45))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 2)
        }
    }

    private func listCard<Content: View>(_ title: String, symbol: String,
                                         @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: symbol).font(.system(size: 10))
                Text(title).font(.system(size: 11, weight: .semibold))
            }
            .foregroundStyle(Color(white: 0.75))
            content()
            Spacer(minLength: 0)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(white: 0.14), in: RoundedRectangle(cornerRadius: 6))
    }
}
