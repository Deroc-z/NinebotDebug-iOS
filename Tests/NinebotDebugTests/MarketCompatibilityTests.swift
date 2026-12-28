import XCTest
@testable import NinebotDebug

final class MarketCompatibilityTests: XCTestCase {
    func testRedSeaV43RequiresNewerMKT2OnlyForTheVerifiedOriginal() throws {
        let digest = "9c1b958c4ff7713a1aef0f7b8f2645c3af1e6aa7ee12735370eff0693fb5e6be"
        XCTAssertTrue(NTMFile.market2Digests.contains(digest))
        XCTAssertTrue(NTMFile.revisionSpecificDigests.contains(digest))
        XCTAssertTrue(try XCTUnwrap(NTMFile.marketFirmwareNotice(for: digest)).contains("Build 148"))
        XCTAssertTrue(try XCTUnwrap(NTMFile.marketFirmwareNotice(for: digest)).contains("Build 149"))
        let v41 = "c559ef74cf57e74aed892e55b084d9abd3b4ed1b32246256cb3c0d707cd051af"
        XCTAssertTrue(NTMFile.market2Digests.contains(v41))
        XCTAssertFalse(NTMFile.revisionSpecificDigests.contains(v41))
        XCTAssertNil(NTMFile.marketFirmwareNotice(for: v41))
        XCTAssertFalse(NTMFile.market2Digests.contains(String(digest.dropLast()) + "0"))
    }

    func testVorticeSpeedSourceRequiresUpdatedReceiverOnlyForTestedRevision() throws {
        let vortice = "23e01e9df02c0797884f758d03a3dc650eac266b5e0197df6a046af72909599a"
        let asuna = "70f757d3e6687dbc96f56ace361eca148474d8e1eca67d0c83c6a1ec5bdd85ae"
        XCTAssertEqual(NTMFile.build148Market2Digests, [vortice])
        XCTAssertTrue(NTMFile.market2Digests.contains(vortice))
        XCTAssertTrue(NTMFile.revisionSpecificDigests.contains(vortice))
        XCTAssertTrue(try XCTUnwrap(NTMFile.marketFirmwareNotice(for: vortice)).contains("Build 148"))
        XCTAssertNil(NTMFile.marketFirmwareNotice(for: String(vortice.dropLast()) + "0"))
        XCTAssertTrue(NTMFile.market2Digests.contains(asuna))
        XCTAssertFalse(NTMFile.revisionSpecificDigests.contains(asuna))
        let eva = "dc7e2fbd118f2a96d6529ba3f4de33d259a3bc6825dda2a3bf5ff621fbf753d8"
        XCTAssertTrue(try XCTUnwrap(NTMFile.marketFirmwareNotice(for: eva)).contains("Build 148"))
        for hash in [
            "dc7e2fbd118f2a96d6529ba3f4de33d259a3bc6825dda2a3bf5ff621fbf753d8", // eva02_asuka
            "4dc3459311a68d4bdc81ac96f66927f605e32630ee53d3811dedd4cec4707358", // evaflow
            "d086aa5136f41bf36262d93f135e5193d258e7ab9b2f36316783547be793feeb", // trip_frost
        ] {
            XCTAssertFalse(NTMFile.market2Digests.contains(hash))
        }
    }

    func testBuild143SpeedFormatsRequireUpdatedMarketReceiver() throws {
        let required: Set<String> = [
            "cc93485903d42bbb7aabf206585e3c6ad33c45f60aca3e29c26de6b88e5e6317", // gt_surge
            "2ae0834e81de2ed645cb520fe18345a46d9975b30d5dfbdebad1732e9b933995", // pulse_lcd86
        ]
        XCTAssertEqual(NTMFile.build143Market2Digests, required)
        for hash in required {
            XCTAssertTrue(NTMFile.market2Digests.contains(hash))
            XCTAssertTrue(NTMFile.revisionSpecificDigests.contains(hash))
            let notice = try XCTUnwrap(NTMFile.marketFirmwareNotice(for: hash))
            XCTAssertTrue(notice.contains("Build 143 至 149"))
            XCTAssertNil(NTMFile.marketFirmwareNotice(for: String(hash.dropLast()) + "0"))
        }
    }

    func testBuild137ReceiverRequirementMatchesOnlyRejectedOriginals() throws {
        let rejected: Set<String> = [
            "e1b953c91f12ff22ef2df563665217918dcf1dc5671aadb7b42af33eb84bf05c", // asuka_eva
            "80c1d22d25280afc7a2347616d8b34ff9ccdfe9e8027f446e04c73ef5938a94f", // ktm
            "b3f0fc9a6b72683dc3ab61d7da03d816abf9eba7c36b3189aaad21b123581692", // interstellar_os_10
        ]
        XCTAssertEqual(NTMFile.build137Market2Digests, rejected)
        for digest in rejected {
            XCTAssertTrue(NTMFile.market2Digests.contains(digest))
            let note = try XCTUnwrap(NTMFile.marketFirmwareNotice(for: digest))
            XCTAssertTrue(note.contains("Build 137"))
            XCTAssertTrue(note.contains("MKT2"))
            XCTAssertTrue(note.contains("无法确认具体修订版"))
            let revised = String(digest.dropLast()) + "0"
            XCTAssertFalse(NTMFile.market2Digests.contains(revised))
            XCTAssertNil(NTMFile.marketFirmwareNotice(for: revised))
        }
        let asukaEva02 = "51709bffe665ec2089e5b1d57e1b1e204f9c1992942534668703e595cf6464a1"
        XCTAssertTrue(NTMFile.market2Digests.contains(asukaEva02))
        XCTAssertNil(NTMFile.marketFirmwareNotice(for: asukaEva02))
    }

    func testMKT1AcceptedOriginalsKeepOptionalChargingAdviceSeparate() throws {
        let tron = "9ead3cb8e1e697910223f1b53563b56e48ec3e6c5437db9c2c81ae144809c989"
        XCTAssertFalse(NTMFile.market2Digests.contains(tron))
        XCTAssertTrue(try XCTUnwrap(NTMFile.marketFirmwareNotice(for: tron)).contains("充电页"))
        for digest in [
            "37b25f3001e2779dfd0d79e8233ebe4eae660501e239765aeafb8a079d6d11ff", // feiduduniu
            "e2a82b7f2c81589dd222faacb615f171ecee420e07d29c107f83072dbba4d2bb", // holo_grid
            "63e7b2229503a691f2df97bdc8bbe077fd2e7dfe487d55e99c54425c85899de8", // ktm_990
            "3c1892a1d5e5293984f05145d135c17c290945e5b511d8144bcd2ef41e269267", // eva_r7_sys
        ] {
            XCTAssertFalse(NTMFile.market2Digests.contains(digest))
            XCTAssertNil(NTMFile.marketFirmwareNotice(for: digest))
        }
    }

    // 目录中的第一个程序为开机动画。第二个程序 ID 为 1，从指令 1 开始。
    private func programs(mainCount: Int = 1) -> Data {
        var bytes = Data(count: 144 + (mainCount + 1) * 16)
        func put(_ value: Int, _ offset: Int, size: Int = 2) {
            for i in 0..<size { bytes[offset + i] = UInt8(truncatingIfNeeded: value >> (8 * i)) }
        }
        put(2, 114)
        put(128, 116, size: 4)
        put(144, 120, size: 4)
        put(mainCount + 1, 124, size: 4)
        put(1, 132)
        put(1, 136)
        put(1, 138)
        put(mainCount, 140)
        bytes[144] = 45 // 不支持的指令仅在开机动画中
        bytes[161] = 10 // 主表操作数，不是指令
        return bytes
    }

    func testSceneFlagsRequireAnUnambiguousProgramWithValidBounds() {
        var bytes = programs()
        XCTAssertFalse(NTMFile.Scenes(bytes).boot)
        bytes[24] = 129
        XCTAssertTrue(NTMFile.Scenes(bytes).boot)
        XCTAssertFalse(NTMFile.Scenes(bytes).charge)
        bytes[136] = 8
        XCTAssertEqual(NTMFile.Scenes(bytes).description, "主仪表 · 开机动画 · 充电画面")
        bytes[138] = 2
        XCTAssertFalse(NTMFile.Scenes(bytes).charge)
        bytes[136] = 0
        XCTAssertFalse(NTMFile.Scenes(bytes).boot)
        bytes[116] = 250
        XCTAssertFalse(NTMFile.Scenes(bytes).boot)
        XCTAssertFalse(NTMFile.Scenes(Data()).charge)
    }

    func testCompatibleBMWAndProgramLimit() throws {
        XCTAssertNil(try NTMFile.bundledAlternative().manual8Incompatibility)
        XCTAssertNil(NTMFile.manual8Incompatibility(in: programs(mainCount: 4096)))
        for count in [4097, 7151, 13130] {
            let message = try XCTUnwrap(NTMFile.manual8Incompatibility(in: programs(mainCount: count)))
            XCTAssertTrue(message.contains(String(count)))
            XCTAssertTrue(message.contains("4096"))
        }
    }

    func testOnlyMainProgramOpcodesAreChecked() {
        var bytes = programs(mainCount: 3)
        for op: UInt8 in [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 13, 14, 15, 16, 17, 19, 20, 26, 27, 31, 32, 34, 35, 38] {
            bytes[192] = op
            XCTAssertNil(NTMFile.manual8Incompatibility(in: bytes))
        }
        for op: UInt8 in [11, 12, 18, 21, 22, 28, 33, 36, 37, 39, 43, 44, 45, 255] {
            bytes[192] = op
            XCTAssertNotNil(NTMFile.manual8Incompatibility(in: bytes))
        }
    }

    func testSmoothNeedlesRequireExactBMWIdentifierAndRecognizedChannels() {
        var bytes = programs(mainCount: 2)
        bytes.replaceSubrange(160..<164, with: [10, 0, 2, 62])
        bytes.replaceSubrange(176..<180, with: [10, 1, 55, 63])
        XCTAssertNotNil(NTMFile.manual8Incompatibility(in: bytes))
        bytes.replaceSubrange(28..<40, with: "bmw_id6_full".utf8)
        XCTAssertNil(NTMFile.manual8Incompatibility(in: bytes))
        bytes[40] = 65
        XCTAssertNotNil(NTMFile.manual8Incompatibility(in: bytes))
        bytes[40] = 0
        bytes[179] = 62
        XCTAssertNotNil(NTMFile.manual8Incompatibility(in: bytes))
    }

    func testIndeterminateStructureDoesNotTriggerCompatibilityClaim() {
        var bytes = programs()
        bytes[160] = 11
        for offset in [114, 116, 120, 124, 138, 140] {
            var invalid = bytes
            invalid[offset] = 255
            XCTAssertNil(NTMFile.manual8Incompatibility(in: invalid))
        }
        XCTAssertNil(NTMFile.manual8Incompatibility(in: bytes.dropLast()))
        XCTAssertNil(NTMFile.manual8Incompatibility(in: Data()))
    }
}
