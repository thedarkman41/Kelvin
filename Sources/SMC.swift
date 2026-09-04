import Foundation
import IOKit

// MARK: - AppleSMC bridge
//
// The kernel struct is 80 bytes with C padding; Swift packs it to 76 unless the
// pad bytes are spelled out, and a short struct makes IOConnectCallStructMethod
// fail with kIOReturnBadArgument. Keep every _pad field.

struct SMCParamStruct {
    var key: UInt32 = 0
    // SMCVersion
    var major: UInt8 = 0, minor: UInt8 = 0, build: UInt8 = 0, reserved: UInt8 = 0
    var release: UInt16 = 0
    var _pad0: UInt16 = 0
    // SMCPLimitData
    var pVersion: UInt16 = 0, pLength: UInt16 = 0
    var cpuPLimit: UInt32 = 0, gpuPLimit: UInt32 = 0, memPLimit: UInt32 = 0
    // SMCKeyInfoData
    var dataSize: UInt32 = 0
    var dataType: UInt32 = 0
    var dataAttributes: UInt8 = 0
    var _pad1: UInt8 = 0, _pad2: UInt8 = 0, _pad3: UInt8 = 0
    var result: UInt8 = 0
    var status: UInt8 = 0
    var data8: UInt8 = 0
    var _pad4: UInt8 = 0
    var data32: UInt32 = 0
    var bytes: (UInt8,UInt8,UInt8,UInt8,UInt8,UInt8,UInt8,UInt8,
                UInt8,UInt8,UInt8,UInt8,UInt8,UInt8,UInt8,UInt8,
                UInt8,UInt8,UInt8,UInt8,UInt8,UInt8,UInt8,UInt8,
                UInt8,UInt8,UInt8,UInt8,UInt8,UInt8,UInt8,UInt8) =
        (0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0)
}

struct SMCKeyInfo {
    var dataSize: UInt32 = 0
    var dataType: UInt32 = 0
    var dataAttributes: UInt8 = 0
    var typeName: String { fourCCString(dataType) }
}

func fourCC(_ s: String) -> UInt32 {
    var v: UInt32 = 0
    for c in s.utf8.prefix(4) { v = (v << 8) | UInt32(c) }
    return v
}

func fourCCString(_ v: UInt32) -> String {
    let b = [UInt8((v >> 24) & 0xff), UInt8((v >> 16) & 0xff), UInt8((v >> 8) & 0xff), UInt8(v & 0xff)]
    return String(bytes: b.map { $0 == 0 ? 0x20 : $0 }, encoding: .ascii) ?? ""
}

final class SMC {
    static let shared = SMC()

    private var conn: io_connect_t = 0
    private let lock = NSLock()
    private var infoCache: [UInt32: SMCKeyInfo] = [:]

    private enum Cmd: UInt8 {
        case readBytes = 5, writeBytes = 6, readIndex = 8, readKeyInfo = 9
    }

    var isConnected: Bool { conn != 0 }

    private init() {
        let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard svc != 0 else { return }
        defer { IOObjectRelease(svc) }
        if IOServiceOpen(svc, mach_task_self_, 0, &conn) != kIOReturnSuccess { conn = 0 }
    }

    private func call(_ input: inout SMCParamStruct) -> SMCParamStruct? {
        guard conn != 0 else { return nil }
        var output = SMCParamStruct()
        var outSize = MemoryLayout<SMCParamStruct>.stride
        let rc = IOConnectCallStructMethod(conn, 2, &input,
                                           MemoryLayout<SMCParamStruct>.stride,
                                           &output, &outSize)
        guard rc == kIOReturnSuccess, output.result == 0 else { return nil }
        return output
    }

    func keyInfo(_ key: String) -> SMCKeyInfo? {
        let k = fourCC(key)
        lock.lock(); defer { lock.unlock() }
        if let cached = infoCache[k] { return cached }
        var i = SMCParamStruct(); i.key = k; i.data8 = Cmd.readKeyInfo.rawValue
        guard let o = call(&i) else { return nil }
        let info = SMCKeyInfo(dataSize: o.dataSize, dataType: o.dataType, dataAttributes: o.dataAttributes)
        infoCache[k] = info
        return info
    }

    func readBytes(_ key: String) -> (info: SMCKeyInfo, bytes: [UInt8])? {
        guard let info = keyInfo(key), info.dataSize > 0, info.dataSize <= 32 else { return nil }
        lock.lock(); defer { lock.unlock() }
        var i = SMCParamStruct()
        i.key = fourCC(key)
        i.data8 = Cmd.readBytes.rawValue
        i.dataSize = info.dataSize
        i.dataType = info.dataType
        i.dataAttributes = info.dataAttributes
        guard let o = call(&i) else { return nil }
        var arr = [UInt8](repeating: 0, count: 32)
        withUnsafeBytes(of: o.bytes) { raw in for n in 0..<32 { arr[n] = raw[n] } }
        return (info, Array(arr.prefix(Int(info.dataSize))))
    }

    /// Numeric value of a key, decoded from its SMC type (sp78, flt, ui8/16/32, …).
    func read(_ key: String) -> Double? {
        guard let (info, bytes) = readBytes(key) else { return nil }
        return SMC.decode(type: info.typeName, bytes: bytes)
    }

    /// Writing SMC keys (fan control) requires root; returns false when denied.
    @discardableResult
    func write(_ key: String, bytes: [UInt8]) -> Bool {
        guard let info = keyInfo(key), Int(info.dataSize) == bytes.count else { return false }
        lock.lock(); defer { lock.unlock() }
        var i = SMCParamStruct()
        i.key = fourCC(key)
        i.data8 = Cmd.writeBytes.rawValue
        i.dataSize = info.dataSize
        i.dataType = info.dataType
        i.dataAttributes = info.dataAttributes
        withUnsafeMutableBytes(of: &i.bytes) { raw in
            for (n, b) in bytes.enumerated() where n < 32 { raw[n] = b }
        }
        return call(&i) != nil
    }

    func write(_ key: String, value: Double) -> Bool {
        guard let info = keyInfo(key) else { return false }
        guard let bytes = SMC.encode(type: info.typeName, size: Int(info.dataSize), value: value) else { return false }
        return write(key, bytes: bytes)
    }

    /// Every key the SMC advertises, in index order.
    func allKeys() -> [String] {
        guard let (info, bytes) = readBytes("#KEY"), bytes.count >= 4 else { return [] }
        _ = info
        let count = UInt32(bytes[0]) << 24 | UInt32(bytes[1]) << 16 | UInt32(bytes[2]) << 8 | UInt32(bytes[3])
        var out: [String] = []
        out.reserveCapacity(Int(count))
        lock.lock()
        for idx in 0..<count {
            var i = SMCParamStruct()
            i.data8 = Cmd.readIndex.rawValue
            i.data32 = idx
            if let o = call(&i) { out.append(fourCCString(o.key)) }
        }
        lock.unlock()
        return out
    }

    // MARK: - type codecs

    static func decode(type: String, bytes b: [UInt8]) -> Double? {
        switch type {
        case "flt ":
            guard b.count >= 4 else { return nil }
            let bits = UInt32(b[0]) | UInt32(b[1]) << 8 | UInt32(b[2]) << 16 | UInt32(b[3]) << 24
            return Double(Float(bitPattern: bits))
        case "ui8 ": return b.count >= 1 ? Double(b[0]) : nil
        case "si8 ": return b.count >= 1 ? Double(Int8(bitPattern: b[0])) : nil
        case "ui16": return b.count >= 2 ? Double(UInt16(b[0]) << 8 | UInt16(b[1])) : nil
        case "si16": return b.count >= 2 ? Double(Int16(bitPattern: UInt16(b[0]) << 8 | UInt16(b[1]))) : nil
        case "ui32": return b.count >= 4 ? Double(UInt32(b[0]) << 24 | UInt32(b[1]) << 16 | UInt32(b[2]) << 8 | UInt32(b[3])) : nil
        default:
            // spAB / fpAB fixed point: B (hex) fraction bits, sp is signed.
            guard type.count == 4, type.hasPrefix("sp") || type.hasPrefix("fp"), b.count >= 2 else { return nil }
            let fracDigit = type[type.index(type.startIndex, offsetBy: 3)]
            guard let frac = Int(String(fracDigit), radix: 16) else { return nil }
            let raw = UInt16(b[0]) << 8 | UInt16(b[1])
            let v = type.hasPrefix("sp") ? Double(Int16(bitPattern: raw)) : Double(raw)
            return v / Double(1 << frac)
        }
    }

    static func encode(type: String, size: Int, value: Double) -> [UInt8]? {
        switch type {
        case "flt ":
            let bits = Float(value).bitPattern
            return [UInt8(bits & 0xff), UInt8((bits >> 8) & 0xff), UInt8((bits >> 16) & 0xff), UInt8((bits >> 24) & 0xff)]
        case "ui8 ": return [UInt8(clamping: Int(value))]
        case "ui16":
            let v = UInt16(clamping: Int(value))
            return [UInt8(v >> 8), UInt8(v & 0xff)]
        case "ui32":
            let v = UInt32(clamping: Int(value))
            return [UInt8(v >> 24 & 0xff), UInt8(v >> 16 & 0xff), UInt8(v >> 8 & 0xff), UInt8(v & 0xff)]
        default:
            guard type.count == 4, type.hasPrefix("sp") || type.hasPrefix("fp"),
                  let frac = Int(String(type[type.index(type.startIndex, offsetBy: 3)]), radix: 16) else { return nil }
            let scaled = value * Double(1 << frac)
            let raw = type.hasPrefix("sp") ? UInt16(bitPattern: Int16(clamping: Int(scaled)))
                                           : UInt16(clamping: Int(scaled))
            _ = size
            return [UInt8(raw >> 8), UInt8(raw & 0xff)]
        }
    }
}
