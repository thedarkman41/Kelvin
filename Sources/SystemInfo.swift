import Foundation
import IOKit
import ServiceManagement
import Darwin

// MARK: - libproc bridge (the counters Activity Monitor's Disk tab uses)

@_silgen_name("proc_listallpids")
func proc_listallpids(_ buffer: UnsafeMutableRawPointer?, _ buffersize: Int32) -> Int32

@_silgen_name("proc_pid_rusage")
func proc_pid_rusage(_ pid: Int32, _ flavor: Int32, _ buffer: UnsafeMutableRawPointer) -> Int32

@_silgen_name("proc_name")
func proc_name(_ pid: Int32, _ buffer: UnsafeMutableRawPointer, _ buffersize: UInt32) -> Int32

/// rusage_info_v2 — stable through ri_diskio_byteswritten, which is all we read.
private struct RUsageInfoV2 {
    var uuid: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
               UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) =
        (0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0)
    var userTime: UInt64 = 0
    var systemTime: UInt64 = 0
    var pkgIdleWkups: UInt64 = 0
    var interruptWkups: UInt64 = 0
    var pageins: UInt64 = 0
    var wiredSize: UInt64 = 0
    var residentSize: UInt64 = 0
    var physFootprint: UInt64 = 0
    var procStartAbstime: UInt64 = 0
    var procExitAbstime: UInt64 = 0
    var childUserTime: UInt64 = 0
    var childSystemTime: UInt64 = 0
    var childPkgIdleWkups: UInt64 = 0
    var childInterruptWkups: UInt64 = 0
    var childPageins: UInt64 = 0
    var childElapsedAbstime: UInt64 = 0
    var diskBytesRead: UInt64 = 0
    var diskBytesWritten: UInt64 = 0
}
private let RUSAGE_INFO_V2: Int32 = 2

struct DiskUser: Identifiable {
    let pid: Int32
    let name: String
    let readRate: Double      // bytes/sec over the last sample window
    let writeRate: Double
    let totalRead: UInt64     // since the process started — since boot for daemons
    let totalWritten: UInt64
    var id: Int32 { pid }
    var rate: Double { readRate + writeRate }
    /// Saturating on purpose: the kernel can hand back a counter that has
    /// wrapped to near UInt64.max, and a plain `+` here is a fatal trap —
    /// that is exactly how Kelvin died on 2026-09-03 (SIGILL in sample()).
    var totalBytes: UInt64 {
        let (sum, overflow) = totalRead.addingReportingOverflow(totalWritten)
        return overflow ? .max : sum
    }
}

/// Ranks processes by disk bytes moved between two samples. Falls back to
/// lifetime totals until a second sample exists.
final class DiskSampler {
    private struct Snap { let read: UInt64; let written: UInt64 }
    private var previous: [Int32: Snap] = [:]
    private var previousAt: Date?

    func sample() -> [DiskUser] {
        let now = Date()
        let dt = previousAt.map { now.timeIntervalSince($0) } ?? 0
        previousAt = now

        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [Int32](repeating: 0, count: Int(count) + 128)
        let n = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard n > 0 else { return [] }

        var current: [Int32: Snap] = [:]
        var users: [DiskUser] = []
        var nameBuf = [CChar](repeating: 0, count: 256)

        for i in 0..<Int(n) {
            let pid = pids[i]
            guard pid > 0 else { continue }
            var ri = RUsageInfoV2()
            let ok = withUnsafeMutableBytes(of: &ri) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0.baseAddress!) }
            guard ok == 0 else { continue }          // other users' processes: EPERM
            let snap = Snap(read: ri.diskBytesRead, written: ri.diskBytesWritten)
            current[pid] = snap
            guard snap.read > 0 || snap.written > 0 else { continue }   // no `+`: see DiskUser.totalBytes

            nameBuf[0] = 0
            _ = nameBuf.withUnsafeMutableBytes { proc_name(pid, $0.baseAddress!, 256) }
            let name = String(cString: nameBuf)

            var readRate = 0.0, writeRate = 0.0
            if dt > 0.5, let old = previous[pid] {
                readRate = Double(snap.read &- min(old.read, snap.read)) / dt
                writeRate = Double(snap.written &- min(old.written, snap.written)) / dt
            }
            users.append(DiskUser(pid: pid,
                                  name: name.isEmpty ? "pid \(pid)" : name,
                                  readRate: readRate,
                                  writeRate: writeRate,
                                  totalRead: snap.read,
                                  totalWritten: snap.written))
        }
        previous = current

        let live = users.filter { $0.rate > 0 }
        let ranked = live.isEmpty ? users.sorted { $0.totalBytes > $1.totalBytes }
                                  : live.sorted { $0.rate > $1.rate }
        return Array(ranked.prefix(5))
    }
}

struct BootInfo {
    var bootDate: Date?
    var uptime: TimeInterval = 0
    /// kernel start → WindowServer up (the machine reaching the login screen)
    var toLoginWindow: TimeInterval?
    /// kernel start → Dock up (the desktop being usable; includes any time
    /// spent sitting at the login screen)
    var toDesktop: TimeInterval?
}

enum SystemInfo {
    static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
        return String(cString: buf)
    }

    static func bootDate() -> Date? {
        var tv = timeval()
        var size = MemoryLayout<timeval>.stride
        var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
        guard sysctl(&mib, 2, &tv, &size, nil, 0) == 0 else { return nil }
        return Date(timeIntervalSince1970: Double(tv.tv_sec) + Double(tv.tv_usec) / 1e6)
    }

    static func uptime() -> TimeInterval {
        guard let b = bootDate() else { return 0 }
        return Date().timeIntervalSince(b)
    }

    /// Start time of the earliest process with this name. Walks the kernel's
    /// own proc table (KERN_PROC_ALL) rather than libproc, so processes owned
    /// by other users — WindowServer runs as _windowserver — are visible.
    private static func startDate(ofProcessNamed target: String) -> Date? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        guard sysctl(&mib, 4, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        let stride = MemoryLayout<kinfo_proc>.stride
        var procs = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 16)
        size = procs.count * stride
        guard procs.withUnsafeMutableBytes({ sysctl(&mib, 4, $0.baseAddress, &size, nil, 0) }) == 0 else { return nil }
        var best: Date?
        for i in 0..<(size / stride) {
            var proc = procs[i]
            let name = withUnsafeBytes(of: &proc.kp_proc.p_comm) { raw -> String in
                String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
            }
            guard name == String(target.prefix(16)) else { continue }
            let tv = proc.kp_proc.p_un.__p_starttime
            let date = Date(timeIntervalSince1970: Double(tv.tv_sec) + Double(tv.tv_usec) / 1e6)
            if best == nil || date < best! { best = date }
        }
        return best
    }

    static func bootInfo() -> BootInfo {
        var info = BootInfo()
        info.bootDate = bootDate()
        info.uptime = uptime()
        if let boot = info.bootDate {
            if let ws = startDate(ofProcessNamed: "WindowServer") {
                info.toLoginWindow = max(ws.timeIntervalSince(boot), 0)
            }
            if let dock = startDate(ofProcessNamed: "Dock") {
                info.toDesktop = max(dock.timeIntervalSince(boot), 0)
            }
        }
        return info
    }

    /// Marketing name where we know it, model identifier otherwise.
    static func modelName() -> String {
        let id = sysctlString("hw.model") ?? "Mac"
        let names: [String: String] = [
            "iMac20,1": "iMac (Retina 5K, 27-inch, 2020)",
            "iMac20,2": "iMac (Retina 5K, 27-inch, 2020)",
            "iMac19,1": "iMac (Retina 5K, 27-inch, 2019)",
            "iMac19,2": "iMac (Retina 4K, 21.5-inch, 2019)",
            "iMac18,3": "iMac (Retina 5K, 27-inch, 2017)",
            "iMacPro1,1": "iMac Pro (2017)",
            "MacPro7,1": "Mac Pro (2019)",
            "Macmini8,1": "Mac mini (2018)",
            "MacBookPro16,1": "MacBook Pro (16-inch, 2019)",
            "MacBookPro16,4": "MacBook Pro (16-inch, 2019)",
            "MacBookPro15,1": "MacBook Pro (15-inch, 2018)",
            "MacBookPro15,3": "MacBook Pro (15-inch, 2019)",
            "MacBookAir9,1": "MacBook Air (Retina, 13-inch, 2020)",
        ]
        return names[id] ?? id
    }

    /// Discrete GPU marketing name from the PCI device tree.
    static func gpuName() -> String {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault,
                                           IOServiceMatching("IOPCIDevice"),
                                           &iterator) == kIOReturnSuccess else { return "GPU" }
        defer { IOObjectRelease(iterator) }
        var fallback: String?
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard let data = IORegistryEntryCreateCFProperty(service, "model" as CFString,
                                                            kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? Data,
                  let raw = String(data: data, encoding: .ascii) else { continue }
            let name = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\0 "))
            if name.contains("Radeon") || name.contains("NVIDIA") || name.contains("GeForce") {
                return name
            }
            if name.contains("Graphics"), fallback == nil { fallback = name }
        }
        return fallback ?? "GPU"
    }
}

// MARK: - login item

/// "Start Kelvin at Login", so a saved fan curve is back in force after a
/// reboot without anyone opening anything.
enum LoginItem {
    static var isEnabled: Bool {
        if #available(macOS 13.0, *) { return SMAppService.mainApp.status == .enabled }
        return false
    }

    static func set(_ enabled: Bool) {
        guard #available(macOS 13.0, *) else { return }
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            NSLog("Kelvin: login item \(enabled ? "register" : "unregister") failed: \(error)")
        }
    }
}

// MARK: - formatting

enum Fmt {
    static func bytes(_ v: Double) -> String {
        let units = ["B", "KB", "MB", "GB", "TB"]
        var v = v, i = 0
        while v >= 1024, i < units.count - 1 { v /= 1024; i += 1 }
        return String(format: v >= 100 || i == 0 ? "%.0f %@" : "%.1f %@", v, units[i])
    }

    static func rate(_ v: Double) -> String { v <= 0 ? "—" : bytes(v) + "/s" }

    static func duration(_ t: TimeInterval) -> String {
        let s = Int(t.rounded())
        if s < 60 { return "\(s)s" }
        if s < 3600 { return String(format: "%dm %02ds", s / 60, s % 60) }
        let d = s / 86400, h = (s % 86400) / 3600, m = (s % 3600) / 60
        return d > 0 ? "\(d)d \(h)h \(m)m" : "\(h)h \(m)m"
    }

    static func clock(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "EEE d MMM, HH:mm"
        return f.string(from: d)
    }
}
