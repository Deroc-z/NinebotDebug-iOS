import Foundation

/// MTH1 RANGE_GET / RANGE_SET v2. All multi-byte fields are little endian.
struct SmartRangeStatus: Sendable, Equatable {
    enum State: UInt8, Sendable { case disabled, learning, active }

    let capacityDah: Int
    let state: State
    let flags: Int
    let qEff01mAh: Int
    let cEffDah: Int
    let fullRangeDkm: Int
    let dispRangeDkm: Int
    let targetRangeDkm: Int
    let stockRangeDkm: Int
    let learnedMaturityDkm: Int
    let ambientTempC: Int?
    let lifetimeKm: UInt32
    let liveVoltCv: Int?
    let reservePctX4: Int
    let coldWeightPct: Int
    let seq: UInt32

    var isProxyPv: Bool { flags & 1 != 0 }
    var isLiveCurrOk: Bool { flags & 8 != 0 }
    var isCharging: Bool { flags & 16 != 0 }
    var usesSOC: Bool { flags & 32 != 0 }

    init?(payload: Data) {
        guard payload.count == 32, let mode = State(rawValue: payload[payload.startIndex + 2]) else { return nil }
        capacityDah = payload.u16le(0)
        guard mode == .disabled ? capacityDah == 0 : (100...2500).contains(capacityDah) else { return nil }
        state = mode
        flags = payload.u8(3)
        qEff01mAh = payload.u16le(4)
        cEffDah = payload.u16le(6)
        fullRangeDkm = payload.u16le(8)
        dispRangeDkm = payload.u16le(10)
        targetRangeDkm = payload.u16le(12)
        stockRangeDkm = payload.u16le(14)
        learnedMaturityDkm = payload.u16le(16)
        let temp = Int(Int16(bitPattern: UInt16(payload.u16le(18))))
        ambientTempC = flags & 2 != 0 && temp > -1000 ? temp : nil
        lifetimeKm = payload.u32le(20)
        liveVoltCv = flags & 4 != 0 && payload.u16le(24) > 0 ? payload.u16le(24) : nil
        reservePctX4 = payload.u8(26)
        coldWeightPct = payload.u8(27)
        guard coldWeightPct <= 100 else { return nil }
        seq = payload.u32le(28)
    }

    static func tenths(_ value: Int) -> String { "\(value / 10).\(value % 10)" }

    /// Accept a decimal keyboard's comma or period and at most one fractional digit.
    /// Disabling has its own explicit action. Empty input and 0 must never disable.
    static func capacity(from text: String) -> Int? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: ".")
        guard text.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }) else { return nil }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), let whole = Int(parts[0]), (10...250).contains(whole) else { return nil }
        let fraction = parts.count == 2 ? parts[1] : "0"
        guard fraction.count == 1, let digit = Int(fraction), whole * 10 + digit <= 2500 else { return nil }
        return whole * 10 + digit
    }
}

/// A previous GET is required for every write, including disable and reset.
struct SmartRangeSnapshot: Sendable, Equatable {
    let status: SmartRangeStatus
    let session: VehicleSession
    let capability: UInt8
    let limit: Int
}

struct SmartRangeChange: Sendable {
    let previous: SmartRangeSnapshot
    let capacityDah: Int
    let reset: Bool

    var valid: Bool {
        (capacityDah == 0 || (100...2500).contains(capacityDah)) &&
        (reset || capacityDah != previous.status.capacityDah)
    }

    var label: String {
        if capacityDah == 0 { return "关闭智能续航" }
        return reset ? "保存并重置学习" : "保存智能续航设置"
    }

    var confirmation: String {
        let setting = capacityDah == 0
            ? "关闭智能续航，恢复原厂续航显示。"
            : "仪表估算所用容量为 \(SmartRangeStatus.tenths(capacityDah)) Ah。"
        let warning: String
        if reset {
            warning = "\n将清空已有学习记录，无法撤销。"
        } else if capacityDah > 0 {
            warning = "\n更改容量后，仪表可能清空原学习记录并重新学习。"
        } else {
            warning = ""
        }
        return setting + warning + "\n\n只更改仪表的续航估算，不写入电池管理系统。请确认已停车挂 P 挡，并保持「接收主题」页面打开。"
    }
}
