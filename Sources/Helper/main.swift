import Foundation

// kelvin-smc-helper — the only part of Kelvin that needs root.
//
// Installed setuid root by Scripts/install-helper.sh. It accepts a fixed set of
// commands and writes only fan keys, so the privilege buys nothing beyond
// spinning the fans. Requested RPMs are clamped to the fan's own min/max.
//
//   kelvin-smc-helper mode auto     — hand every fan back to the SMC
//   kelvin-smc-helper mode max      — pin every fan at its maximum RPM
//   kelvin-smc-helper rpm <n> <rpm> — hold fan n at an RPM
//   kelvin-smc-helper auto <n>      — hand fan n back to the SMC
//   kelvin-smc-helper check         — exit 0 if SMC writes are permitted

setuid(0)   // setuid-root gives us euid 0; make the real uid match

guard SMC.shared.isConnected else {
    FileHandle.standardError.write(Data("cannot open AppleSMC\n".utf8))
    exit(2)
}

let fanCount = Int(SMC.shared.read("FNum") ?? 0)

func valid(_ index: Int) -> Bool { index >= 0 && index < fanCount }

func setRPM(_ index: Int, _ rpm: Double) -> Bool {
    guard valid(index) else { return false }
    let low = SMC.shared.read("F\(index)Mn") ?? 0
    let high = SMC.shared.read("F\(index)Mx") ?? rpm
    let clamped = min(max(rpm, low), high)
    return SMC.shared.write("F\(index)Md", value: 1)
        && SMC.shared.write("F\(index)Tg", value: clamped)
}

func setAuto(_ index: Int) -> Bool {
    guard valid(index) else { return false }
    return SMC.shared.write("F\(index)Md", value: 0)
}

func allFans(maxOut: Bool) -> Bool {
    guard fanCount > 0 else { return false }
    var ok = true
    for i in 0..<fanCount {
        if maxOut {
            ok = setRPM(i, SMC.shared.read("F\(i)Mx") ?? 0) && ok
        } else {
            ok = setAuto(i) && ok
        }
    }
    return ok
}

switch Array(CommandLine.arguments.dropFirst()) {
case ["mode", "auto"]:
    exit(allFans(maxOut: false) ? 0 : 3)
case ["mode", "max"]:
    exit(allFans(maxOut: true) ? 0 : 3)
case ["check"]:
    // Re-asserting automatic mode is a no-op on a machine already in it.
    exit(allFans(maxOut: false) ? 0 : 3)
case let args where args.count == 3 && args[0] == "rpm":
    guard let index = Int(args[1]), let rpm = Double(args[2]), rpm >= 0 else { exit(64) }
    exit(setRPM(index, rpm) ? 0 : 3)
case let args where args.count == 2 && args[0] == "auto":
    guard let index = Int(args[1]) else { exit(64) }
    exit(setAuto(index) ? 0 : 3)
default:
    FileHandle.standardError.write(
        Data("usage: kelvin-smc-helper mode auto|max | rpm <n> <rpm> | auto <n> | check\n".utf8))
    exit(64)
}
