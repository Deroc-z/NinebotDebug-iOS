import Foundation

extension NTMFile {
    /// Describes the original file, never the capabilities of a connected receiver.
    /// Old cockpit-only receivers and motion receivers share the MKT2 wire format.
    struct Scenes: Equatable {
        let boot: Bool
        let charge: Bool
        // The new firmware recognizes this exact R7 revision and supplies
        // its own charging screen. Never infer this from the slug alone.
        let bmwCharge: Bool

        init(_ bytes: Data) {
            let flags = bytes.u32le(24)
            let count = bytes.u16le(114), directory = Int(bytes.u32le(116))
            let ops = Int(bytes.u32le(120)), total = Int(bytes.u32le(124))
            func containsProgram(_ id: Int) -> Bool {
                guard (1...16).contains(count), directory >= 128, directory <= bytes.count - count * 8,
                      (1...65535).contains(total), ops >= 128, ops <= bytes.count - total * 16 else { return false }
                var found = false
                for index in 0..<count {
                    let entry = directory + index * 8
                    guard bytes.u16le(entry) == id else { continue }
                    let start = bytes.u16le(entry + 2), length = bytes.u16le(entry + 4)
                    guard !found, (1...16384).contains(length), start + length <= total else { return false }
                    found = true
                }
                return found
            }
            boot = flags & 1 != 0 && containsProgram(0)
            charge = flags & 128 != 0 && containsProgram(8)
            bmwCharge = bytes.count == 734_208 &&
                sha256Hex(bytes) == "4423f51814ed35e168153b7ddaf696943da15788ed7dc702f45ec567e18dffcd"
        }

        var description: String {
            var names = ["主仪表"]
            if boot { names.append("开机动画") }
            if charge { names.append("充电画面") }
            return names.joined(separator: " · ")
        }
    }

    var scenes: Scenes { Scenes(data) }

    // MKT1 rejects these originals at COMMIT. The MKT2 handshake does not
    // identify the renderer revision, so keep the firmware advice visible.
    static let build137Market2Digests: Set<String> = [
        "e1b953c91f12ff22ef2df563665217918dcf1dc5671aadb7b42af33eb84bf05c", // asuka_eva
        "80c1d22d25280afc7a2347616d8b34ff9ccdfe9e8027f446e04c73ef5938a94f", // ktm
        "b3f0fc9a6b72683dc3ab61d7da03d816abf9eba7c36b3189aaad21b123581692", // interstellar_os_10
    ]

    static let build143Market2Digests: Set<String> = [
        "cc93485903d42bbb7aabf206585e3c6ad33c45f60aca3e29c26de6b88e5e6317", // gt_surge
        "2ae0834e81de2ed645cb520fe18345a46d9975b30d5dfbdebad1732e9b933995", // pulse_lcd86
    ]
    // Earlier renderers lose the speed source across two immediate min/max operations.
    static let build148Market2Digests: Set<String> = [
        "23e01e9df02c0797884f758d03a3dc650eac266b5e0197df6a046af72909599a", // vortice_v12
    ]
    static let redSeaV43Digest = "9c1b958c4ff7713a1aef0f7b8f2645c3af1e6aa7ee12735370eff0693fb5e6be"
    static let xiaomi171Digest = "d20ff38a8a3e098bbc0066a6718031218421d859d4eeade8c3e95005c401bf05"
    static let revisionSpecificDigests = build137Market2Digests
        .union(build143Market2Digests).union(build148Market2Digests).union([redSeaV43Digest, xiaomi171Digest])

    /// File names and community metadata can change independently of the actual program.
    static let market2Digests: Set<String> = revisionSpecificDigests.union([
        "70f757d3e6687dbc96f56ace361eca148474d8e1eca67d0c83c6a1ec5bdd85ae", // sao_asuna_live
        "6bfce2b6486d51de5bfbf761a129de78b257e4d16bc8621b65090e365d2e3868", // xiaomi_os 1.7.0
        "6c7fb59516074534d0b3b14eaca3068e937c5e8960c2eaea07be3344538711ac", // event_horizon
        "1ce1e802e5daa19d5df0bfbd476d4227a0d5798b4eba1dee0f82da47b3bfb6bb", // crimson_glitch
        "e31530c459e474f3ba395fb63f288000fc1b29cf418f583811457212115b0354", // chuunibyou_r30
        "51709bffe665ec2089e5b1d57e1b1e204f9c1992942534668703e595cf6464a1", // asuka_eva02
        "920cd1792ed277a1c9d0381baa3d32d9495a3c952c91e095a2b964e8226961a2", // asuka_ignition
        "c559ef74cf57e74aed892e55b084d9abd3b4ed1b32246256cb3c0d707cd051af", // rei_redsea_v41
        "0c99ad4e28f1fc13a24c490a4e5d29fbc3b6890e9a62903356a6f277ec361d2e", // horizon_os21_src
        "3371eafc74b3a6b0f22fdf2b818d89f0137cadb74936a126938b0b3bcb4ce1da", // redeye
        "fd9b581711e8310d332a0d23adec082e0036a94a389a403319e97e1c02dc73ca", // ultrazero
    ])
    var requiresMarket2: Bool { Self.market2Digests.contains(sha256Hex(data)) }
    static let market2Reason = "该主题需要 MKT2 商店八槽版。请核对仪表接收端版本，未发送主题。"

    static func marketFirmwareNotice(for digest: String) -> String? {
        if digest == xiaomi171Digest {
            return "Xiaomi OS 1.7.1 需要 Build 155 起的商店版八槽仪表固件。旧版 MKT2 也可能拒绝此主题。仅更新 App 无法升级仪表。"
        }
        if digest == redSeaV43Digest {
            return "赤潮Ⅳ.3 需要新版 MKT2。请核对商店版八槽仪表固件。2.6.2 从 Build 149 起修复充电切换卡顿，2.5.17 从 Build 148 起支持此主题。仅更新 App 无法升级仪表。"
        }
        if build148Market2Digests.contains(digest) {
            return "商店版八槽仪表固件从 Build 148 起支持此版本的 VORTICE V12。请先确认接收端兼容。仅更新 App 无法升级仪表。"
        }
        if digest == "dc7e2fbd118f2a96d6529ba3f4de33d259a3bc6825dda2a3bf5ff621fbf753d8" { // eva02_asuka
            return "商店版八槽仪表固件从 Build 148 起修复了扫光动画遮挡车速数字的问题。"
        }
        if build143Market2Digests.contains(digest) {
            return "商店版八槽仪表固件从 Build 143 起支持此主题的车速显示方式。旧版 MKT2 可能无法识别，请先确认接收端兼容。"
        }
        if build137Market2Digests.contains(digest) {
            return "需要 Build 137 商店版内置的对应 MKT2 仪表固件，或已确认兼容的版本。握手只能识别 MKT2，无法确认具体修订版。"
        }
        if digest == "9ead3cb8e1e697910223f1b53563b56e48ec3e6c5437db9c2c81ae144809c989" { // tron_prism_opt
            return "Build 137 商店版内置的仪表固件改善了此主题的充电页显示。"
        }
        return nil
    }

    /// 仅预判 Manual8 在提交时一定会拒绝的主表指令。nil 不代表已通过仪表试绘。
    var manual8Incompatibility: String? { Self.manual8Incompatibility(in: data) }

    static func manual8Incompatibility(in bytes: Data) -> String? {
        // NTM1 的外层格式、长度和 CRC 已由 NTMFile 检查。这里只读程序目录和指令表。
        guard bytes.count >= 128 else { return nil }
        let programCount = bytes.u16le(114)
        let programs = Int(bytes.u32le(116))
        let ops = Int(bytes.u32le(120))
        let opCount = Int(bytes.u32le(124))
        guard (1...16).contains(programCount), programs >= 128, programs <= bytes.count - programCount * 8,
              (1...65535).contains(opCount), ops >= 128, ops <= bytes.count - opCount * 16 else { return nil }

        // engine.h 的 valid() 仅限制 ID 1 的长度。开机动画等程序可以包含其他指令。
        for i in 0..<programCount {
            let entry = programs + i * 8
            guard bytes.u16le(entry) == 1 else { continue }
            let start = bytes.u16le(entry + 2), count = bytes.u16le(entry + 4)
            guard count > 0, start + count <= opCount else { return nil }
            guard count <= 4096 else {
                return "主题主表有 \(count) 条指令，超过 Manual8 八槽版的 4096 条上限。请选用兼容主题。"
            }
            // 三款 Manual8 接收端的 check() 允许相同指令。指令 10 只支持 iD6 R7 的两路指针。
            let isID6 = bytes.dropFirst(28).starts(with: "bmw_id6_full\0".utf8)
            for index in start..<(start + count) {
                let offset = ops + index * 16
                let opcode = bytes.u8(offset)
                switch opcode {
                case 0...9, 13...17, 19, 20, 26, 27, 31, 32, 34, 35, 38:
                    continue
                case 10:
                    let channel = (bytes.u8(offset + 1), bytes.u8(offset + 2), bytes.u8(offset + 3))
                    guard isID6, channel == (0, 2, 62) || channel == (1, 55, 63) else {
                        return "Manual8 八槽版不支持此主题的平滑指针指令（10）。请选用兼容主题。"
                    }
                default:
                    return "Manual8 八槽版不支持此主题的主表指令 \(opcode)。请选用兼容主题。"
                }
            }
            break
        }
        return nil
    }
}
