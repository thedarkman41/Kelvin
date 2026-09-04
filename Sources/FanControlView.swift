import SwiftUI
import AppKit

/// Right-click menu on a fan row.
struct FanContextMenu: View {
    @ObservedObject var monitor: Monitor
    let fan: FanReading
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Change Fan Control…") {
            monitor.editingFan = fan.index
            NSApp.setActivationPolicy(.regular)
            openWindow(id: "fan-control")
            NSApp.activate(ignoringOtherApps: true)
        }
        if monitor.control(for: fan.index).isCustom {
            Button("Back to Automatic") { monitor.fanControls[fan.index] = .system }
        }
    }
}

/// "Change fan control for the 'Main' fan" — constant RPM, or a ramp between
/// two temperatures on a sensor of your choosing.
struct FanControlView: View {
    @ObservedObject var monitor: Monitor
    @Environment(\.dismiss) private var dismiss

    private enum Choice: Hashable { case automatic, constant, sensor }

    @State private var choice: Choice = .constant
    @State private var rpm: Double = 0
    @State private var sensorKey: String = ""
    @State private var fromTemp: Double = 40
    @State private var toTemp: Double = 80
    @State private var loaded = false
    @State private var lastSentRPM: Double = -1

    private var fan: FanReading? {
        monitor.fans.first { $0.index == monitor.editingFan } ?? monitor.fans.first
    }

    var body: some View {
        let _ = Churn.mark("FanControlView")
        VStack(alignment: .leading, spacing: 0) {
            if let fan {
                header(fan)
                Divider()
                VStack(alignment: .leading, spacing: 18) {
                    automaticRow
                    constantRow(fan)
                    sensorRows
                    HelperBanner(monitor: monitor)
                    Spacer(minLength: 0)
                    buttons(fan)
                }
                .padding(20)
            } else {
                Text("No fan selected").padding(40)
            }
        }
        .frame(width: 620, height: 380)
        .background(Palette.panel)
        .preferredColorScheme(.dark)
        .onAppear { load() }
        .onDisappear { monitor.endPreview() }
        .onChange(of: monitor.editingFan) { _, _ in loaded = false; load() }
    }

    // MARK: - pieces

    private func header(_ fan: FanReading) -> some View {
        HStack(spacing: 10) {
            FanIcon(size: 26)
            Text("Change fan control for the '\(fan.name.replacingOccurrences(of: " Fan", with: ""))' fan")
                .font(.system(size: 14, weight: .semibold))
            Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(Palette.header)
    }

    private var automaticRow: some View {
        Radio(label: "Automatic (leave it to the SMC)", selected: choice == .automatic) {
            choice = .automatic
        }
    }

    private func constantRow(_ fan: FanReading) -> some View {
        HStack(spacing: 16) {
            Radio(label: "Constant RPM value", selected: choice == .constant) {
                choice = .constant
                startPreview(fan)                 // the fan follows the slider at once
            }
            .frame(width: 200, alignment: .leading)
            Slider(value: $rpm, in: fan.minRPM...fan.maxRPM, step: 10) { editing in
                if editing { startPreview(fan) } else { sendPreview(fan, force: true) }
            }
            .tint(Palette.accent)
            .disabled(choice != .constant)
            TextField("", value: $rpm, format: .number.grouping(.never).precision(.fractionLength(0)))
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.trailing)
                .frame(width: 70)
                .disabled(choice != .constant)
                .onSubmit { startPreview(fan); sendPreview(fan, force: true) }
        }
        .opacity(choice == .constant ? 1 : 0.55)
        .onChange(of: rpm) { _, _ in sendPreview(fan) }
    }

    /// Live preview plumbing. Every step spawns a helper call, so only send
    /// when the value has actually moved a fan's worth.
    private func startPreview(_ fan: FanReading) {
        guard choice == .constant else { return }
        monitor.beginPreview(fan: fan.index)
        sendPreview(fan, force: true)
    }

    private func sendPreview(_ fan: FanReading, force: Bool = false) {
        guard choice == .constant, monitor.previewing == fan.index else { return }
        let value = min(max(rpm, fan.minRPM), fan.maxRPM)
        guard force || abs(value - lastSentRPM) >= 20 else { return }
        lastSentRPM = value
        monitor.preview(fan: fan.index, rpm: value)
    }

    private var sensorRows: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 16) {
                Radio(label: "Sensor-based value", selected: choice == .sensor) { choice = .sensor }
                    .frame(width: 200, alignment: .leading)
                Picker("", selection: $sensorKey) {
                    ForEach(monitor.readings) { r in
                        Text(r.name).tag(r.key)
                    }
                }
                .labelsHidden()
                .disabled(choice != .sensor)
            }
            HStack {
                Text("Temperature that the fan speed will start to increase from:")
                    .font(.system(size: 12))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                tempField($fromTemp)
            }
            HStack {
                Text("Maximum temperature:").font(.system(size: 12))
                Spacer()
                tempField($toTemp)
            }
        }
        .opacity(choice == .sensor ? 1 : 0.55)
    }

    /// Thresholds are stored in Celsius and shown in the selected unit.
    private func tempField(_ celsius: Binding<Double>) -> some View {
        let shown = Binding<Double>(
            get: { monitor.unit.convert(celsius.wrappedValue) },
            set: { celsius.wrappedValue = monitor.unit.toCelsius($0) })
        let range = monitor.unit == .celsius ? 0.0...110.0 : 32.0...230.0
        return HStack(spacing: 4) {
            TextField("", value: shown, format: .number.grouping(.never).precision(.fractionLength(0)))
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.trailing)
                .frame(width: 52)
            Stepper("", value: shown, in: range, step: 1).labelsHidden()
            Text(monitor.unit.rawValue).font(.system(size: 12))
        }
        .disabled(choice != .sensor)
    }

    private func buttons(_ fan: FanReading) -> some View {
        HStack {
            Spacer()
            Button("Cancel") { close() }
                .keyboardShortcut(.cancelAction)
            Button("OK") { commit(fan); close() }
                .keyboardShortcut(.defaultAction)
                .tint(Palette.accent)
                .buttonStyle(.borderedProminent)
        }
    }

    // MARK: - state

    private func load() {
        guard !loaded, let fan else { return }
        loaded = true
        rpm = fan.rpm
        sensorKey = monitor.readings.first { $0.name.hasPrefix("CPU PECI") }?.key
            ?? monitor.readings.first?.key ?? ""
        switch monitor.control(for: fan.index) {
        case .system:
            choice = .automatic
        case .constant(let value):
            choice = .constant
            rpm = value
        case .sensor(let key, let from, let to):
            choice = .sensor
            if monitor.readings.contains(where: { $0.key == key }) { sensorKey = key }
            fromTemp = from
            toTemp = to
        }
    }

    private func commit(_ fan: FanReading) {
        monitor.endPreview()
        // Asking for a custom curve is the moment to earn the privilege, so
        // prompt here rather than failing quietly two seconds later.
        if choice != .automatic, !monitor.helperInstalled {
            monitor.installHelper()
        }
        switch choice {
        case .automatic:
            monitor.fanControls[fan.index] = .system
        case .constant:
            monitor.fanControls[fan.index] = .constant(rpm: min(max(rpm, fan.minRPM), fan.maxRPM))
        case .sensor:
            guard !sensorKey.isEmpty else { return }
            monitor.fanControls[fan.index] = .sensor(key: sensorKey,
                                                     from: fromTemp,
                                                     to: max(toTemp, fromTemp + 1))
        }
        monitor.refresh()
    }

    private func close() {
        monitor.endPreview()          // saved control is re-applied on the next tick
        monitor.editingFan = nil
        dismiss()
    }
}

/// Says when fan control can't reach the SMC, and offers the one-time
/// privileged install that fixes it for every future launch.
struct HelperBanner: View {
    @ObservedObject var monitor: Monitor

    var body: some View {
        if !monitor.helperInstalled {
            HStack(spacing: 10) {
                Image(systemName: "lock.shield").foregroundStyle(Palette.yellow)
                VStack(alignment: .leading, spacing: 2) {
                    Text(FanHelper.installHint).font(.system(size: 12))
                    Text("You'll be asked for an administrator password once. After that "
                         + "Kelvin drives the fans at every launch, with no further prompts.")
                        .font(.system(size: 10))
                        .foregroundStyle(Color(white: 0.6))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Button("Set Up…") { monitor.installHelper() }
            }
            .padding(10)
            .background(Color(white: 0.16), in: RoundedRectangle(cornerRadius: 6))
        } else if let err = monitor.fanControlError {
            Text(err).font(.system(size: 11)).foregroundStyle(Palette.yellow)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A macOS radio button that can carry arbitrary trailing controls on its row.
struct Radio: View {
    let label: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                ZStack {
                    Circle()
                        .fill(selected ? Palette.accent : Color(white: 0.35))
                        .frame(width: 14, height: 14)
                    if selected {
                        Circle().fill(.white).frame(width: 5, height: 5)
                    }
                }
                Text(label).font(.system(size: 13))
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
