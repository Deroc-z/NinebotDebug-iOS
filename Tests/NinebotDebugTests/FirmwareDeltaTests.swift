import XCTest
@testable import NinebotDebug

final class FirmwareDeltaTests: XCTestCase {
    func testAppContainsFirmwareMetadataWithoutImageFiles() throws {
        let root = try XCTUnwrap(Bundle.main.resourceURL)
        let contents = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        XCTAssertFalse(contents.contains { ["fw", "bin"].contains($0.pathExtension.lowercased()) })
        XCTAssertFalse(contents.contains { ["Firmware", "Market8"].contains($0.lastPathComponent) })
        for name in ["catalog.json", "deltas.json"] {
            let bytes = try Data(contentsOf: root.appendingPathComponent(name))
            XCTAssertNoThrow(try JSONSerialization.jsonObject(with: bytes))
        }
        #if THEME_STORE && !NTM_LOCAL
        XCTAssertTrue(contents.contains { $0.lastPathComponent == "NOTICE-MiOSFlasher-MIT.txt" })
        #else
        XCTAssertFalse(contents.contains { $0.lastPathComponent == "NOTICE-MiOSFlasher-MIT.txt" })
        #endif
    }

    func testAllDISImagesMatchOriginalBINAfterLoading() throws {
        var files = Set<String>()
        var derived = Set<String>()
        let fixtures = Bundle(for: FirmwareDeltaTests.self)
        for profile in FirmwareProfile.allCases {
            for asset in FirmwareCatalog.assets(for: profile) {
                guard case .plainDIS = asset.storage, files.insert(asset.fileName).inserted else { continue }
                if fixtures.url(forResource: asset.bundledFileName, withExtension: nil, subdirectory: "Firmware") == nil {
                    derived.insert(asset.fileName)
                }
                let data = try FirmwareCatalog.load(asset)
                XCTAssertEqual(data.count, asset.size, asset.fileName)
                XCTAssertEqual(sha256Hex(data), asset.sha256, asset.fileName)
            }
        }
        XCTAssertEqual(files.count, 41)
        XCTAssertEqual(derived.count, 17)
        XCTAssertFalse(derived.contains(FirmwareCatalog.lightingFirmwareV14.fileName))
        XCTAssertTrue(derived.contains(FirmwareCatalog.vzmixSpeed.fileName))
        XCTAssertTrue(derived.contains(FirmwareCatalog.mz1Speed.fileName))
    }

    func testNewProfilesOnlyOfferUserSuppliedDIS() throws {
        for profile in [FirmwareProfile.vzmix, .mz1_30] {
            let assets = FirmwareCatalog.assets(for: profile)
            XCTAssertEqual(assets.count, 2)
            XCTAssertNil(FirmwareCatalog.tft(for: profile))
            XCTAssertNotNil(profile.manualFirmwareWriteNote)
            for asset in assets {
                XCTAssertTrue(asset.thirdParty)
                XCTAssertTrue(asset.label.contains("第三方用户上传"))
                XCTAssertEqual(try FirmwareCatalog.externalFirmwareLabel(sha256: asset.sha256, isTFT: false), asset.label)
                XCTAssertNil(try FirmwareCatalog.externalFirmwareLabel(sha256: asset.sha256, isTFT: true))
            }
        }
        XCTAssertTrue(FirmwareCatalog.mz1Speed.label.contains("解速 + KW"))
    }

    func testMenuPairMatchesAndroid293() throws {
        let dis = try FirmwareCatalog.load(FirmwareCatalog.lightingFirmwareV14)
        let tft = try FirmwareCatalog.load(FirmwareCatalog.mzMixPowerPanel)
        XCTAssertEqual(sha256Hex(dis), "d1d5a17734b53d4a38e77e3d46d79dac049e7cc15a127676b6bbc0bbe0b7725a")
        XCTAssertEqual(sha256Hex(tft), "e3f5cb65efc22223859f8566849176151cc1e02caa570a92d02c31d95482faa2")
        XCTAssertNil(FirmwareDeltas.base(for: FirmwareCatalog.lightingFirmwareV14.bundledFileName))
        XCTAssertNil(FirmwareCatalog.readBundled("TFT_Z019CYX25E8C8297_v341_practical_v20_2_gear_bridge_blueEncrypt.fw"))
        let plainTFT = try NinebotTEA().decrypt(tft)
        XCTAssertEqual(sha256Hex(plainTFT), "37317a598933df9988132a7b7dee5d8a2dc9ed7795d104299125896fea8d5afe")
        XCTAssertTrue(FirmwareCatalog.isGearBridgeTFT(sha256: sha256Hex(plainTFT)))
        XCTAssertTrue(FirmwareCatalog.isGearBridgeTFT(sha256: sha256Hex(tft)))
        XCTAssertFalse(FirmwareCatalog.isGearBridgeTFT(sha256: sha256Hex(dis)))
    }

    func testSavedMenuPairRetainsBoardChecksAcrossRevisions() throws {
        for (isTFT, hash) in [
            (true, "3fe2124b494fe8e9a001c9b6fc512995f04c1e97057f73c4704e0db46cd1bed0"),
            (false, "77c36de59ecd2dcea6e660bf70fddbd4611982922536879fa5ba96feeff4fd5c"),
            (true, FirmwareCatalog.mzMixPowerPanel.sha256),
            (false, FirmwareCatalog.lightingFirmwareV14.sha256)
        ] {
            let saved = CustomFirmware(name: "renamed.bin", data: Data(), sha256: hash, knownLabel: nil, containerChecked: true)
            XCTAssertTrue(saved.isMzMixGearPair)
            XCTAssertNotNil(try FirmwareCatalog.externalFirmwareLabel(sha256: hash, isTFT: isTFT))
            XCTAssertThrowsError(try FirmwareCatalog.externalFirmwareLabel(sha256: hash, isTFT: !isTFT))
            XCTAssertEqual(FirmwareCatalog.isGearBridgeTFT(sha256: hash), hash == FirmwareCatalog.mzMixPowerPanel.sha256)
        }
    }

    func testMissingBaseCannotProduceAUsableImage() {
        let asset = FirmwareCatalog.vzmixSpeed
        XCTAssertNil(FirmwareDeltas.rebuild(asset.bundledFileName, expectedSize: asset.size - 4, readBase: { _ in nil }))
    }

    func testPatchBoundsAndFormat() {
        let base = Data([1, 2, 3, 4]).dropFirst()
        XCTAssertEqual(FirmwareDeltas.apply(base: base, patch: "c1,2;lff", expectedSize: 3), Data([3, 4, 255]))
        for patch in ["", "c-1,3", "c0,4", "c1,3", "c0,,3", "c0,3;", "c0,2;c0,2", "c0,1",
                      "c\(Int.max),3", "c1,\(Int.max)", "l1", "l00zzff", "l12345678", "x0,3"] {
            XCTAssertNil(FirmwareDeltas.apply(base: base, patch: patch, expectedSize: 3), patch)
        }
    }
}
