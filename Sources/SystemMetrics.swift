import Foundation
import IOKit
import Darwin

// Everything in this file is readable without privileges: Mach host statistics,
// getifaddrs, the IORegistry, SMC power rails, and two short-lived command line
// tools (nettop, diskutil) for the numbers with no public API.

// MARK: - CPU

struct CPULoad {
    var user = 0.0, system = 0.0, idle = 0.0     // percent of total ticks
    var busy: Double { min(max(user + system, 0), 100) }
    var loadAverages: (Double, Double, Double) = (0, 0, 0)
    var cores = 0
}

final class CPUSampler {
    private var previous: host_cpu_load_info?

    func sample() -> CPULoad {
        var load = CPULoad()
        load.cores = Int(ProcessInfo.processInfo.processorCount)

        var averages = [Double](repeating: 0, count: 3)
        if getloadavg(&averages, 3) == 3 {
            load.loadAverages = (averages[0], averages[1], averages[2])
        }

        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return load }
        defer { previous = info }
        guard let old = previous else { return load }

        let user = Double(info.cpu_ticks.0 &- old.cpu_ticks.0)
        let nice = Double(info.cpu_ticks.3 &- old.cpu_ticks.3)
        let system = Double(info.cpu_ticks.1 &- old.cpu_ticks.1)
        let idle = Double(info.cpu_ticks.2 &- old.cpu_ticks.2)
        let total = user + nice + system + idle
        guard total > 0 else { return load }
        load.user = (user + nice) / total * 100
        load.system = system / total * 100
        load.idle = idle / total * 100
        return load
    }
}

// MARK: - memory

struct MemoryInfo {
    var total: UInt64 = 0
    var app: UInt64 = 0          // active + inactive anonymous
    var wired: UInt64 = 0
    var compressed: UInt64 = 0
    var cached: UInt64 = 0       // file-backed pages macOS can reclaim
    var free: UInt64 = 0
    var swapUsed: UInt64 = 0
    var swapTotal: UInt64 = 0

    var used: UInt64 { app + wired + compressed }
    /// Activity Monitor's memory pressure is not public; this is the same idea:
    /// what the system can't hand back on demand, over physical memory.
    var pressure: Double { total == 0 ? 0 : Double(wired + compressed) / Double(total) * 100 }
    var usedFraction: Double { total == 0 ? 0 : Double(used) / Double(total) }
}

enum MemorySampler {
    static func sample() -> MemoryInfo {
        var info = MemoryInfo()
        info.total = ProcessInfo.processInfo.physicalMemory

        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        if result == KERN_SUCCESS {
            let page = UInt64(vm_kernel_page_size)
            let external = UInt64(stats.external_page_count)
            info.wired = UInt64(stats.wire_count) * page
            info.compressed = UInt64(stats.compressor_page_count) * page
            info.cached = external * page
            info.free = UInt64(stats.free_count) * page
            let anonymous = UInt64(stats.internal_page_count) * page
            info.app = anonymous
        }

        var swap = xsw_usage()
        var swapSize = MemoryLayout<xsw_usage>.stride
        var mib: [Int32] = [CTL_VM, VM_SWAPUSAGE]
        if sysctl(&mib, 2, &swap, &swapSize, nil, 0) == 0 {
            info.swapUsed = swap.xsu_used
            info.swapTotal = swap.xsu_total
        }
        return info
    }
}

// MARK: - GPU

struct GPUInfo {
    var utilization: Double?     // "Device Utilization %"
    var activity: Double?        // "GPU Activity(%)"
    var coreMHz: Double?
    var vramUsed: UInt64?
    var vramFree: UInt64?
    var powerWatts: Double?

    var vramTotal: UInt64? {
        guard let vramUsed, let vramFree else { return nil }
        return vramUsed + vramFree
    }
}

enum GPUSampler {
    /// The discrete GPU's IOAccelerator publishes a PerformanceStatistics dict.
    /// Pick the accelerator reporting the most VRAM — the dGPU on a machine
    /// that also has integrated graphics.
    static func sample() -> GPUInfo {
        var best = GPUInfo()
        var bestVRAM: UInt64 = 0
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault,
                                           IOServiceMatching("IOAccelerator"),
                                           &iterator) == kIOReturnSuccess else { return best }
        defer { IOObjectRelease(iterator) }

        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard let stats = IORegistryEntryCreateCFProperty(service, "PerformanceStatistics" as CFString,
                                                              kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? [String: Any] else { continue }

            func number(_ key: String) -> Double? { (stats[key] as? NSNumber)?.doubleValue }

            var info = GPUInfo()
            info.utilization = number("Device Utilization %")
            info.activity = number("GPU Activity(%)")
            info.coreMHz = number("Core Clock(MHz)")
            info.powerWatts = number("Total Power(W)")
            info.vramUsed = number("inUseVidMemoryBytes").map { UInt64($0) }
            info.vramFree = number("vramFreeBytes").map { UInt64($0) }
            let vram = info.vramTotal ?? 0
            if vram >= bestVRAM {
                bestVRAM = vram
                best = info
            }
        }
        return best
    }
}

// MARK: - power (SMC rails)

struct PowerInfo {
    var system: Double?
    var cpuPackage: Double?
    var gpu: Double?
}

enum PowerSampler {
    /// First key that exists wins; the names differ between Mac generations.
    static func sample() -> PowerInfo {
        func first(_ keys: [String]) -> Double? {
            for key in keys {
                if let v = SMC.shared.read(key), v > 0, v < 2000 { return v }
            }
            return nil
        }
        return PowerInfo(system: first(["PSTR", "PfST", "PDTR"]),
                         cpuPackage: first(["PCPT", "PfCP", "PCPC"]),
                         gpu: first(["PGTR", "PfGT", "PG0R"]))
    }
}

// MARK: - network

struct NetworkInfo {
    var downRate = 0.0           // bytes/sec
    var upRate = 0.0
    var totalIn: UInt64 = 0      // since boot, all non-loopback interfaces
    var totalOut: UInt64 = 0
    var interfaces: [String] = []
}

final class NetworkSampler {
    private var previousIn: UInt64 = 0
    private var previousOut: UInt64 = 0
    private var previousAt: Date?

    func sample() -> NetworkInfo {
        var info = NetworkInfo()
        var addresses: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addresses) == 0, let first = addresses else { return info }
        defer { freeifaddrs(addresses) }

        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            defer { pointer = current.pointee.ifa_next }
            guard let sa = current.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_LINK) else { continue }
            let name = String(cString: current.pointee.ifa_name)
            guard !name.hasPrefix("lo"), !name.hasPrefix("gif"), !name.hasPrefix("stf") else { continue }
            guard let raw = current.pointee.ifa_data else { continue }
            let data = raw.assumingMemoryBound(to: if_data.self).pointee
            guard data.ifi_ibytes > 0 || data.ifi_obytes > 0 else { continue }
            info.totalIn += UInt64(data.ifi_ibytes)
            info.totalOut += UInt64(data.ifi_obytes)
            info.interfaces.append(name)
        }

        let now = Date()
        if let previousAt, previousIn > 0 || previousOut > 0 {
            let dt = now.timeIntervalSince(previousAt)
            if dt > 0.5 {
                info.downRate = Double(info.totalIn &- min(previousIn, info.totalIn)) / dt
                info.upRate = Double(info.totalOut &- min(previousOut, info.totalOut)) / dt
            }
        }
        previousIn = info.totalIn
        previousOut = info.totalOut
        previousAt = now
        return info
    }
}

struct NetProcess: Identifiable {
    let name: String
    let pid: Int32
    let inRate: Double
    let outRate: Double
    let totalIn: UInt64
    let totalOut: UInt64
    var id: Int32 { pid }
    var rate: Double { inRate + outRate }
    /// Saturating, for the same reason as DiskUser.totalBytes.
    var totalBytes: UInt64 {
        let (sum, overflow) = totalIn.addingReportingOverflow(totalOut)
        return overflow ? .max : sum
    }
}

/// Per-process network bytes have no public API, so this shells out to nettop,
/// which reports cumulative counters and runs fine without privileges.
final class NetProcessSampler {
    private struct Snap { let inBytes: UInt64; let outBytes: UInt64 }
    private var previous: [Int32: Snap] = [:]
    private var previousAt: Date?

    func sample() -> [NetProcess] {
        guard let output = runNettop() else { return [] }
        let now = Date()
        let dt = previousAt.map { now.timeIntervalSince($0) } ?? 0
        previousAt = now

        var current: [Int32: Snap] = [:]
        var rows: [NetProcess] = []

        for line in output.split(separator: "\n").dropFirst() {
            let fields = line.split(separator: ",", omittingEmptySubsequences: false)
            guard fields.count >= 3 else { continue }
            let label = String(fields[0])                       // "Safari.1234"
            guard let dot = label.lastIndex(of: "."),
                  let pid = Int32(label[label.index(after: dot)...]),
                  let inBytes = UInt64(fields[1].trimmingCharacters(in: .whitespaces)),
                  let outBytes = UInt64(fields[2].trimmingCharacters(in: .whitespaces)) else { continue }
            let name = String(label[label.startIndex..<dot])
            let snap = Snap(inBytes: inBytes, outBytes: outBytes)
            current[pid] = snap
            guard inBytes > 0 || outBytes > 0 else { continue }

            var inRate = 0.0, outRate = 0.0
            if dt > 1, let old = previous[pid] {
                inRate = Double(inBytes &- min(old.inBytes, inBytes)) / dt
                outRate = Double(outBytes &- min(old.outBytes, outBytes)) / dt
            }
            rows.append(NetProcess(name: name, pid: pid, inRate: inRate, outRate: outRate,
                                   totalIn: inBytes, totalOut: outBytes))
        }
        previous = current

        let live = rows.filter { $0.rate > 0 }
        let ranked = live.isEmpty ? rows.sorted { $0.totalBytes > $1.totalBytes }
                                  : live.sorted { $0.rate > $1.rate }
        return Array(ranked.prefix(5))
    }

    private func runNettop() -> String? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/nettop")
        task.arguments = ["-P", "-L", "1", "-x", "-J", "bytes_in,bytes_out"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        do {
            try task.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            return String(data: data, encoding: .utf8)
        } catch {
            return nil
        }
    }
}

// MARK: - storage

struct StorageInfo {
    var volumeName = "Macintosh HD"
    var total: UInt64 = 0
    var free: UInt64 = 0
    var smart: String?
    var bytesRead: UInt64 = 0        // whole machine, since boot
    var bytesWritten: UInt64 = 0
    var used: UInt64 { total > free ? total - free : 0 }
    var usedFraction: Double { total == 0 ? 0 : Double(used) / Double(total) }
}

enum StorageSampler {
    /// Capacity and the machine-wide since-boot byte counters. Cheap enough for
    /// every refresh; SMART status is fetched separately and rarely.
    static func sample(smart: String?) -> StorageInfo {
        var info = StorageInfo(smart: smart)
        let url = URL(fileURLWithPath: "/")
        if let values = try? url.resourceValues(forKeys: [.volumeNameKey,
                                                          .volumeTotalCapacityKey,
                                                          .volumeAvailableCapacityForImportantUsageKey]) {
            info.volumeName = values.volumeName ?? info.volumeName
            info.total = UInt64(values.volumeTotalCapacity ?? 0)
            info.free = UInt64(values.volumeAvailableCapacityForImportantUsage ?? 0)
        }
        let bytes = blockStorageBytes()
        info.bytesRead = bytes.read
        info.bytesWritten = bytes.written
        return info
    }

    /// IOBlockStorageDriver keeps per-drive byte counters that reset at boot.
    private static func blockStorageBytes() -> (read: UInt64, written: UInt64) {
        var read: UInt64 = 0, written: UInt64 = 0
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault,
                                           IOServiceMatching("IOBlockStorageDriver"),
                                           &iterator) == kIOReturnSuccess else { return (0, 0) }
        defer { IOObjectRelease(iterator) }
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard let stats = IORegistryEntryCreateCFProperty(service, "Statistics" as CFString,
                                                              kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? [String: Any] else { continue }
            read += (stats["Bytes (Read)"] as? NSNumber)?.uint64Value ?? 0
            written += (stats["Bytes (Write)"] as? NSNumber)?.uint64Value ?? 0
        }
        return (read, written)
    }

    /// diskutil is the only unprivileged way to the drive's SMART verdict.
    static func smartStatus() -> String? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        task.arguments = ["info", "-plist", "/"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        do {
            try task.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
                    as? [String: Any] else { return nil }
            return plist["SMARTStatus"] as? String
        } catch {
            return nil
        }
    }
}
