import AppKit
import Foundation
import os

// Diagnostics — the always-on breadcrumbs for debugging Kelvin after the fact.
//
// macOS files a cpu_resource.diag against Kelvin when it sits above 50% CPU
// for three minutes. It has, twice (2026-08-28 and 2026-09-02), both times
// with the heaviest stack in AppKit window layout rather than the sensor
// loop. Those reports say *where* the time went but not what the app was
// doing: which windows were open, how often views re-rendered, whether the
// process had grown. This file records exactly that, cheaply, all the time.
//
//   ~/Library/Logs/Kelvin/kelvin.log      rotating text log (2 MB, one .1 kept)
//   log show --predicate 'subsystem == "com.darkstar.Kelvin"' --last 2d
//
// What gets written:
//   * a launch line: version, pid, arguments, and whether the previous run
//     ended cleanly (a crash or SIGKILL leaves the `running` sentinel behind);
//   * a heartbeat every 5 min: own CPU %, main-thread CPU %, physical
//     footprint, thread count, main run-loop turns per second, SwiftUI body
//     evaluations per view, main-thread stalls, the 5-minute peaks, plus a
//     context line from Monitor and Caffeinator and the NSWindow inventory;
//   * a SPIKE report the moment own CPU tops 30% over a 2 s window (then one
//     every 10 s while it lasts) with the same numbers, the previous 60 s of
//     samples, and every NSWindow with its view count — the piece the
//     system's diag cannot tell us;
//   * a SPIKE-over line with duration and peak;
//   * refresh() phase timings whenever one refresh takes over 250 ms;
//   * a clean-exit line on normal termination.

// MARK: - log sink

/// Every line goes to the unified log (persisted at Default/Error level) and
/// to ~/Library/Logs/Kelvin/kelvin.log, which — unlike the launch agent's
/// /tmp/kelvin-agent.log — survives a reboot.
enum DiagLog {
    static let subsystem = "com.darkstar.Kelvin"
    static let directory = URL(fileURLWithPath: NSHomeDirectory())
        .appendingPathComponent("Library/Logs/Kelvin", isDirectory: true)
    static let file = directory.appendingPathComponent("kelvin.log")

    private static let logger = Logger(subsystem: subsystem, category: "diag")
    private static let queue = DispatchQueue(label: "com.darkstar.Kelvin.diaglog", qos: .utility)
    private static let maxBytes: UInt64 = 2 * 1024 * 1024
    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    static func log(_ message: String) { write(message, level: .default) }
    /// Error level: kept by the unified log longer than Default, so spikes
    /// outlive the heartbeats around them.
    static func warn(_ message: String) { write(message, level: .error) }

    /// Blocks until everything queued so far is on disk — for the exit path.
    static func flush() { queue.sync {} }

    private static func write(_ message: String, level: OSLogType) {
        logger.log(level: level, "\(message, privacy: .public)")
        let at = Date()
        queue.async { append("\(stamp.string(from: at)) \(message)\n") }
    }

    private static func append(_ line: String) {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        if let size = (try? fm.attributesOfItem(atPath: file.path))?[.size] as? UInt64, size > maxBytes {
            let old = directory.appendingPathComponent("kelvin.log.1")
            try? fm.removeItem(at: old)
            try? fm.moveItem(at: file, to: old)
        }
        guard let data = line.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: file) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
            try? handle.close()
        } else {
            try? data.write(to: file)
        }
    }
}

// MARK: - counters

/// Main-thread activity counters, drained by the watchdog every sample.
enum Churn {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var counts: [String: Int] = [:]

    /// `let _ = Churn.mark("SomeView")` at the top of a View's body makes the
    /// watchdog report how many times that body was evaluated per 2 s window.
    /// Monitor also feeds it milliseconds spent in refresh() ("refresh.ms").
    static func mark(_ key: String, by n: Int = 1) {
        lock.lock()
        counts[key, default: 0] += n
        lock.unlock()
    }

    static func drain() -> [String: Int] {
        lock.lock()
        defer { lock.unlock() }
        let out = counts
        counts = [:]
        return out
    }
}

/// Main run-loop iterations between samples: an idle app turns its loop a
/// few times a second; one redrawing in a storm turns it hundreds of times.
final class TurnCounter {
    private let lock = NSLock()
    private var value = 0
    func increment() { lock.lock(); value += 1; lock.unlock() }
    func drain() -> Int { lock.lock(); defer { lock.unlock() }; let v = value; value = 0; return v }
}

/// Pings the main queue once a second from a background timer and counts the
/// replies that take longer than half a second — the beachball-shaped
/// symptom of a layout storm, measured rather than guessed.
final class StallDetector {
    private let lock = NSLock()
    private let threshold: TimeInterval = 0.5
    private var pendingSince: Date?
    private var count = 0
    private var worst: TimeInterval = 0
    private var source: DispatchSourceTimer?

    func start() {
        let s = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "com.darkstar.Kelvin.stall", qos: .utility))
        s.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(100))
        s.setEventHandler { [weak self] in self?.ping() }
        s.resume()
        source = s
    }

    private func ping() {
        let now = Date()
        lock.lock()
        if let since = pendingSince {              // last ping still unanswered
            worst = max(worst, now.timeIntervalSince(since))
            lock.unlock()
            return                                 // don't stack pings on a busy thread
        }
        pendingSince = now
        lock.unlock()
        DispatchQueue.main.async { [weak self] in self?.answered(sentAt: now) }
    }

    private func answered(sentAt: Date) {
        let latency = Date().timeIntervalSince(sentAt)
        lock.lock()
        pendingSince = nil
        if latency >= threshold {
            count += 1
            worst = max(worst, latency)
        }
        lock.unlock()
    }

    func drain() -> (count: Int, worstMs: Int) {
        lock.lock()
        defer { lock.unlock() }
        let out = (count, Int(worst * 1000))
        count = 0
        worst = 0
        return out
    }
}

// MARK: - watchdog

/// Samples Kelvin's own cost every 2 s and writes the story around any CPU
/// spike, so the next cpu_resource.diag can be read next to what the app was
/// actually doing at the time.
@MainActor
final class ChurnWatchdog {
    static let shared = ChurnWatchdog()

    private struct Sample {
        let at: Date
        let cpu: Double            // % of one core, whole process
        let main: Double           // % of one core, main thread only
        let footprintMB: Double
        let threads: Int
        let turnsPerSec: Double
        let stalls: Int
        let worstStallMs: Int
        let counts: [String: Int]

        var line: String {
            let bodies = counts.keys.sorted().map { "\($0):\(counts[$0]!)" }.joined(separator: " ")
            return "cpu=\(r0(cpu))% main=\(r0(main))% foot=\(r0(footprintMB))MB thr=\(threads) "
                 + "turns=\(r0(turnsPerSec))/s stalls=\(stalls)/\(worstStallMs)ms {\(bodies)}"
        }
    }

    private let interval: TimeInterval = 2
    private let spikeStart = 30.0            // % CPU over a sample that opens a spike…
    private let spikeEnd = 15.0              // …and below which it closes
    private let spikeRepeat: TimeInterval = 10
    private let heartbeatEvery: TimeInterval = 300
    private let historyLength = 30           // ≈ 60 s of samples

    private let launchedAt = Date()
    private var started = false
    private var timer: Timer?
    private var termSource: DispatchSourceSignal?
    private var mainThread: thread_t = 0
    private var runLoopObserver: CFRunLoopObserver?
    private let turns = TurnCounter()
    private let stalls = StallDetector()
    private var contexts: [() -> String] = []
    private var ownsSentinel = false

    private var lastAt = Date()
    private var lastProcessSeconds = 0.0
    private var lastMainSeconds = 0.0
    private var history: [Sample] = []
    private var spikeSince: Date?
    private var spikePeak = 0.0
    private var lastSpikeReport = Date.distantPast
    private var lastHeartbeat = Date()
    private var windowPeakCPU = 0.0          // since the last heartbeat
    private var windowPeakMain = 0.0
    private var windowStalls = 0
    private var windowWorstStallMs = 0

    private static let clock: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    /// Extra state for every report; Monitor and Caffeinator each add one.
    func addContext(_ provider: @escaping () -> String) { contexts.append(provider) }

    func start() {
        guard !started else { return }
        started = true
        mainThread = pthread_mach_thread_np(pthread_self())
        lastAt = Date()
        lastProcessSeconds = processSeconds()
        lastMainSeconds = mainSeconds()
        logLaunch()

        let observer = CFRunLoopObserverCreateWithHandler(kCFAllocatorDefault,
                                                          CFRunLoopActivity.beforeWaiting.rawValue,
                                                          true, 0) { [turns] _, _ in turns.increment() }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        runLoopObserver = observer
        stalls.start()

        // .common so sampling carries on through menu tracking and slider
        // drags — exactly the moments a layout storm is likely.
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sample() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t

        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.logExit() }
        }

        // SIGTERM (shipit.sh, launchctl kill, pkill) would otherwise end the
        // process without AppKit's terminate path — no willTerminate, so no
        // clean-exit line, caffeinate left to its -w timeout, and the sentinel
        // left behind to be misread as a crash. Route it through NSApp.terminate.
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler {
            DiagLog.log("SIGTERM received: terminating cleanly")
            NSApp.terminate(nil)
        }
        source.resume()
        termSource = source
    }

    // MARK: sampling

    private func sample() {
        let now = Date()
        let wall = now.timeIntervalSince(lastAt)
        guard wall > 0.5 else { return }
        let proc = processSeconds()
        let main = mainSeconds()
        let stall = stalls.drain()
        let s = Sample(at: now,
                       cpu: (proc - lastProcessSeconds) / wall * 100,
                       main: (main - lastMainSeconds) / wall * 100,
                       footprintMB: Double(footprintBytes()) / 1_048_576,
                       threads: threadCount(),
                       turnsPerSec: Double(turns.drain()) / wall,
                       stalls: stall.count,
                       worstStallMs: stall.worstMs,
                       counts: Churn.drain())
        lastAt = now
        lastProcessSeconds = proc
        lastMainSeconds = main
        history.append(s)
        if history.count > historyLength { history.removeFirst(history.count - historyLength) }
        windowPeakCPU = max(windowPeakCPU, s.cpu)
        windowPeakMain = max(windowPeakMain, s.main)
        windowStalls += s.stalls
        windowWorstStallMs = max(windowWorstStallMs, s.worstStallMs)

        if s.cpu >= spikeStart {
            spikePeak = max(spikePeak, s.cpu)
            if spikeSince == nil {
                spikeSince = now
                lastSpikeReport = now
                let recent = history.dropLast()
                    .map { "    \(Self.clock.string(from: $0.at)) \($0.line)" }
                    .joined(separator: "\n")
                DiagLog.warn("SPIKE start: \(s.line)\n  \(context())\n  windows: \(windows())\n"
                             + "  previous \(history.count - 1) samples:\n\(recent)")
            } else if now.timeIntervalSince(lastSpikeReport) >= spikeRepeat {
                lastSpikeReport = now
                let age = Int(now.timeIntervalSince(spikeSince ?? now))
                DiagLog.warn("SPIKE ongoing \(age)s: \(s.line)\n  \(context())\n  windows: \(windows())")
            }
        } else if let since = spikeSince, s.cpu < spikeEnd {
            DiagLog.warn("SPIKE over: \(Int(now.timeIntervalSince(since))) s, peak \(r0(spikePeak))% — now \(s.line)")
            spikeSince = nil
            spikePeak = 0
        }

        if now.timeIntervalSince(lastHeartbeat) >= heartbeatEvery {
            lastHeartbeat = now
            DiagLog.log("heartbeat: \(s.line) | 5min peak cpu=\(r0(windowPeakCPU))% main=\(r0(windowPeakMain))% "
                        + "stalls=\(windowStalls)/\(windowWorstStallMs)ms | \(context()) | windows: \(windows())")
            windowPeakCPU = 0
            windowPeakMain = 0
            windowStalls = 0
            windowWorstStallMs = 0
        }
    }

    // MARK: launch / exit

    private func logLaunch() {
        let fm = FileManager.default
        try? fm.createDirectory(at: DiagLog.directory, withIntermediateDirectories: true)
        let sentinel = DiagLog.directory.appendingPathComponent("running")
        let pid = ProcessInfo.processInfo.processIdentifier
        var previous = "clean"
        if let text = try? String(contentsOf: sentinel, encoding: .utf8),
           let old = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
            if old != pid, kill(old, 0) == 0 {
                previous = "another Kelvin (pid \(old)) is still running"   // leave its sentinel alone
            } else {
                previous = "pid \(old) did NOT exit cleanly (crash or kill — see DiagnosticReports)"
                ownsSentinel = true
            }
        } else {
            ownsSentinel = true
        }
        if ownsSentinel { try? "\(pid)\n".write(to: sentinel, atomically: true, encoding: .utf8) }

        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        let commit = info?["KelvinGitCommit"] as? String ?? "?"
        let args = CommandLine.arguments.dropFirst().joined(separator: " ")
        DiagLog.log("launch: Kelvin \(version) build \(build) (\(commit)) pid=\(pid) args=[\(args)] "
                    + "macOS \(ProcessInfo.processInfo.operatingSystemVersionString) "
                    + "path=\(Bundle.main.bundlePath) | previous run: \(previous)")
    }

    private func logExit() {
        if ownsSentinel {
            try? FileManager.default.removeItem(at: DiagLog.directory.appendingPathComponent("running"))
        }
        DiagLog.log("exit: clean shutdown after \(Fmt.duration(Date().timeIntervalSince(launchedAt)))")
        DiagLog.flush()
    }

    // MARK: context

    private func context() -> String {
        let policy = NSApp.activationPolicy() == .regular ? "regular" : "accessory"
        let app = "app: \(NSApp.isActive ? "active" : "inactive") policy=\(policy) "
                + "up=\(Fmt.duration(Date().timeIntervalSince(launchedAt)))"
        return ([app] + contexts.map { $0() }).joined(separator: " | ")
    }

    /// Every NSWindow the app owns, visible or not, with the size of its view
    /// tree — a hidden MenuBarExtra content window that keeps laying out, or
    /// a view tree that grows between heartbeats, shows up here.
    private func windows() -> String {
        let rows = NSApp.windows.map { w -> String in
            var bits = [String(describing: type(of: w))]
            if let id = w.identifier?.rawValue, !id.isEmpty { bits.append("id=\(id)") }
            if !w.title.isEmpty { bits.append("'\(w.title)'") }
            bits.append("\(Int(w.frame.width))x\(Int(w.frame.height))")
            bits.append("views=\(Self.viewCount(w.contentView))")
            if w.isVisible { bits.append("VISIBLE") }
            if w.isKeyWindow { bits.append("key") }
            return bits.joined(separator: " ")
        }
        return rows.isEmpty ? "(none)" : rows.joined(separator: "; ")
    }

    private static func viewCount(_ view: NSView?) -> Int {
        guard let view else { return 0 }
        return 1 + view.subviews.reduce(0) { $0 + viewCount($1) }
    }

    // MARK: process metrics

    /// User + system seconds for the whole process.
    private func processSeconds() -> Double {
        var ru = rusage()
        guard getrusage(RUSAGE_SELF, &ru) == 0 else { return lastProcessSeconds }
        return Double(ru.ru_utime.tv_sec) + Double(ru.ru_utime.tv_usec) / 1e6
             + Double(ru.ru_stime.tv_sec) + Double(ru.ru_stime.tv_usec) / 1e6
    }

    /// User + system seconds for the main thread alone — the one AppKit
    /// layout runs on.
    private func mainSeconds() -> Double {
        var info = thread_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                thread_info(mainThread, thread_flavor_t(THREAD_BASIC_INFO), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return lastMainSeconds }
        return Double(info.user_time.seconds) + Double(info.user_time.microseconds) / 1e6
             + Double(info.system_time.seconds) + Double(info.system_time.microseconds) / 1e6
    }

    /// Physical footprint, the number Activity Monitor calls Memory.
    private func footprintBytes() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? info.phys_footprint : 0
    }

    private func threadCount() -> Int {
        var list: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list else { return 0 }
        for i in 0..<Int(count) { mach_port_deallocate(mach_task_self_, list[i]) }
        vm_deallocate(mach_task_self_, vm_address_t(bitPattern: list),
                      vm_size_t(count) * vm_size_t(MemoryLayout<thread_t>.stride))
        return Int(count)
    }
}

private func r0(_ v: Double) -> String { String(Int(v.rounded())) }
