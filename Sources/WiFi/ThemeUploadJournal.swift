import Foundation

/// A checkpoint never authorizes a write. Same device + authenticated serial
/// identifies a task across BLE generations. No SSID, raw identity, local URL,
/// filename or file content goes into defaults.
struct ThemeUploadJournal {
    struct Checkpoint: Codable, Equatable {
        let fileDigest: String
        let slugDigest: String
        let size: Int
        let crc: UInt32
        let slot: Int
        let confirmed: Int
        let awaitingSave: Bool
        let receiverLimit: Int
        let marketReceiver: Bool
        let market2: Bool
        // Checkpoints written before capability reporting had an implicit 0.
        var helloCapability: UInt8?

        func sameService(as catalog: MTHCatalog) -> Bool {
            catalog.limit == receiverLimit && catalog.marketReceiver == marketReceiver &&
            catalog.market2 == market2 && catalog.helloCapability == (helloCapability ?? 0)
        }

        var percent: Int { min(99, confirmed * 100 / size) }
        func saved(in catalog: MTHCatalog) -> Bool {
            guard awaitingSave, confirmed == size, sameService(as: catalog) else { return false }
            return catalog.slots.contains {
                $0.id == slot && $0.size == size && $0.crc == crc &&
                sha256Hex(Data($0.slug.utf8)) == slugDigest
            }
        }
    }

    private let defaults: UserDefaults
    private let key: String

    init(session: VehicleSession, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let scope = session.deviceID.uuidString + "." + session.serial
        key = "theme.pending.v1." + sha256Hex(Data(scope.utf8))
    }

    func load() -> Checkpoint? {
        guard let data = defaults.data(forKey: key),
              let entry = try? JSONDecoder().decode(Checkpoint.self, from: data),
              entry.fileDigest.utf8.count == 64, entry.slugDigest.utf8.count == 64,
              entry.fileDigest.allSatisfy(\.isHexDigit), entry.slugDigest.allSatisfy(\.isHexDigit),
              (0..<8).contains(entry.slot), (129...1_048_576).contains(entry.receiverLimit),
              (129...entry.receiverLimit).contains(entry.size),
              (!entry.market2 || entry.marketReceiver),
              (!entry.awaitingSave || entry.confirmed == entry.size),
              (0...entry.size).contains(entry.confirmed) else { return nil }
        return entry
    }

    func save(_ entry: Checkpoint) {
        if let data = try? JSONEncoder().encode(entry) { defaults.set(data, forKey: key) }
    }

    func clear() { defaults.removeObject(forKey: key) }
}

enum ThemeUploadPhase: Sendable {
    case prepare, save, reconcile, activate

    var description: String {
        switch self {
        case .prepare: return "正在切回内置主题，释放运行内存"
        case .save: return "数据已传完，正在保存并核对槽位"
        case .reconcile: return "正在回查仪表目录，请保持接收页面打开"
        case .activate: return "主题已保存，正在启用并复核"
        }
    }
}
