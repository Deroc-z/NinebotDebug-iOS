import Foundation
import XCTest
@testable import NinebotDebug

private final class StorageChannel: MTHChannel {
    let transport: MTHTransport = .udp
    var requests: [Data] = []
    var sequence: UInt32 = 123
    var orphanBytes: UInt32 = 512
    var firstName = "demo.ntm"
    var unsupported = false
    var listUnsupported = false
    var requestRoot = false
    var malformed = false
    var marketSlotCount: Int?
    var alterFiles: ((Int, inout Data) -> Void)?
    var dropCleanupReply = false
    var cleanups: Int { requests.filter { $0[5] == 48 && $0[6] == 1 }.count }

    func close() {}

    func exchange(_ request: Data, timeout: TimeInterval) throws -> Data {
        requests.append(request)
        var reply = Data(request.prefix(12)) + Data(count: 12)
        reply[5] |= 0x80
        switch request[5] {
        case 1:
            reply.replaceSubrange(12..<24, with: Data.le32(1048576) + Data.le32(1) + Data.le32(0x314d544e))
            if marketSlotCount != nil { reply.append(Data("MKT2".utf8)) }
        case 2:
            reply[6] = 255
            reply.replaceSubrange(16..<24, with: Data.le32(256) + Data.le32(sequence))
            reply.append(Data(count: 256))
            let index = Int(request.u32le(12))
            for slot in index..<(index + 4) where slot < marketSlotCount ?? 0 {
                let offset = 24 + (slot - index) * 64
                reply[offset] = 1
                reply.replaceSubrange((offset + 4)..<(offset + 8), with: Data.le32(UInt32(slot + 900)))
                reply.replaceSubrange((offset + 12)..<(offset + 16), with: "demo".utf8)
            }
        case 48:
            XCTAssertEqual(request.count, 24)
            XCTAssertTrue(request[12..<24].allSatisfy { $0 == 0 })
            XCTAssertLessThanOrEqual(request[6], 1)
            if unsupported { reply[7] = 1; return reply }
            if request[6] == 1 {
                XCTAssertEqual(timeout, 14)
                if dropCleanupReply { throw URLError(.timedOut) }
                reply[6] = 1
                reply.replaceSubrange(12..<16, with: Data.le32(orphanBytes))
                orphanBytes = 0
            }
            reply.replaceSubrange(16..<20, with: Data.le32(malformed ? 25 : 24))
            if let count = marketSlotCount {
                let total = UInt32((0..<count).reduce(0) { $0 + $1 + 900 })
                for value: UInt32 in [13_611_008, 12_562_432, 1_048_576, total, 0] {
                    reply.append(Data.le32(value))
                }
                reply.append(contentsOf: [0, 16, UInt8(count), 0])
                return reply
            }
            let used: UInt32 = 4096 + orphanBytes
            for value in [8192, 8192 - used, used, 1024 + orphanBytes, orphanBytes] {
                reply.append(Data.le32(value))
            }
            reply.append(contentsOf: [0, 2, 2, orphanBytes > 0 ? 1 : 0])
        case 49:
            if listUnsupported { reply[7] = 1; return reply }
            XCTAssertEqual(request[6], 0)
            XCTAssertEqual(request.u32le(16), 4)
            XCTAssertEqual(Data(request.dropFirst(24)), Data((requestRoot ? "/data\0": "/data/mios\0").utf8))
            let index = Int(request.u32le(12))
            if let count = marketSlotCount {
                let end = min(index + 4, count)
                reply[6] = end < count ? 1 : 0
                reply.replaceSubrange(12..<24, with: Data.le32(UInt32(end - index)) + Data.le32(UInt32(end - index) * 72) + Data.le32(sequence))
                for slot in index..<end {
                    let name = (requestRoot ? "asuka" : "slot") + "\(slot + 1).ntm"
                    reply.append(Data.le32(UInt32(slot + 900)) + Data(count: 4))
                    reply.append(Data(name.utf8) + Data(count: 64 - name.utf8.count))
                }
                alterFiles?(index, &reply)
                return reply
            }
            XCTAssertLessThan(index, 2)
            reply[6] = index == 0 ? 1 : 0
            reply.replaceSubrange(12..<20, with: Data.le32(1) + Data.le32(72))
            let name = index == 0 ? firstName : "themes"
            let header = Data.le32(1024) + Data([UInt8(index), 0, 0, 0])
            reply.append(header + Data(name.utf8) + Data(count: 64 - name.utf8.count))
        default:
            XCTFail("只允许读取槽位、存储统计和主题文件列表，或单次清理残留")
        }
        return reply
    }
}

final class ThemeStorageTests: XCTestCase {
    private let session = VehicleSession(deviceID: UUID(), serial: "example", generation: UUID())
    private let receiver = StorageChannel()

    private func run(_ action: ThemeAction) throws -> MTHCatalog {
        try action.run(client: MTHClient { [receiver] _ in receiver }, session: session) { _ in }
    }

    func testRefreshDoesNotProbeAndUnsupportedFirmwareStillShowsSlots() throws {
        XCTAssertNil(try run(.refresh).storage)
        XCTAssertEqual(receiver.requests.map { $0[5] }, [1, 2, 2])
        receiver.unsupported = true
        let catalog = try run(.storage)
        XCTAssertEqual(catalog.sequence, receiver.sequence)
        XCTAssertNil(catalog.storage)
        XCTAssertThrowsError(try run(.cleanStorage(catalog)))
        XCTAssertEqual(receiver.cleanups, 0)
    }

    func testStatsListAndSingleConfirmedCleanup() throws {
        let catalog = try run(.storage)
        let stats = try XCTUnwrap(catalog.storage)
        XCTAssertEqual(stats.totalBytes, 8192)
        XCTAssertEqual(stats.usedFraction, 4608.0 / 8192)
        XCTAssertEqual(stats.blockSize, 512)
        XCTAssertTrue(stats.canClean)
        XCTAssertEqual(stats.entries?.map(\.name), ["themes", "demo.ntm"])
        XCTAssertEqual(receiver.cleanups, 0)
        let updated = try run(.cleanStorage(catalog))
        XCTAssertEqual(updated.storage?.reclaimedBytes, 512)
        XCTAssertEqual(updated.storage?.reclaimedFiles, 1)
        XCTAssertEqual(updated.storage?.canClean, false)
        let pos = try XCTUnwrap(receiver.requests.firstIndex { $0[5] == 48 && $0[6] == 1 })
        XCTAssertEqual(Array(receiver.requests[pos - 1][5...6]), [48, 0])
        XCTAssertThrowsError(try run(.cleanStorage(updated)))
        XCTAssertEqual(receiver.cleanups, 1)
    }

    func testMKT2WithoutStatFSOffersOnlyVerifiedSlotFiles() throws {
        receiver.unsupported = true
        for count in [0, 1, 4, 5, 8] {
            receiver.requests.removeAll()
            receiver.marketSlotCount = count
            let catalog = try run(.storage)
            XCTAssertNil(catalog.storage)
            XCTAssertEqual(catalog.slotFiles?.count, count)
            XCTAssertEqual(catalog.slotFiles?.map(\.size), catalog.slots.map(\.size))
            XCTAssertEqual(receiver.requests.map { $0[5] }, count <= 4 ? [1, 2, 2, 48, 49] : [1, 2, 2, 48, 49, 49])
            XCTAssertThrowsError(try run(.cleanStorage(catalog)))
            XCTAssertEqual(receiver.cleanups, 0)
        }
    }

    func testMKT2UnverifiedSlotDirectoryCannotEnableDeletionOrInventCapacity() throws {
        receiver.unsupported = true
        receiver.marketSlotCount = 8
        for field in [7, 20, 24, 28, 29, 32] {
            receiver.alterFiles = { index, reply in
                if index == 4 { reply[field] ^= 1 }
            }
            let catalog = try run(.storage)
            XCTAssertNil(catalog.storage)
            XCTAssertNil(catalog.slotFiles)
            XCTAssertEqual(catalog.slots.count, 8)
            XCTAssertThrowsError(try run(.cleanStorage(catalog)))
        }
        receiver.alterFiles = { _, reply in reply[7] = 1 }
        XCTAssertNil(try run(.storage).slotFiles)
        XCTAssertEqual(receiver.cleanups, 0)
    }

    func testMKT2MalformedStatsDoNotProbeDirectory() throws {
        receiver.marketSlotCount = 4
        receiver.malformed = true
        let catalog = try run(.storage)
        XCTAssertNil(catalog.slotFiles)
        XCTAssertNil(catalog.storage)
        XCTAssertFalse(receiver.requests.contains { $0[5] == 49 })
    }

    func testMKT2PartitionAndSlotTotalsRemainDistinct() throws {
        receiver.marketSlotCount = 6
        let catalog = try run(.storage)
        let stats = try XCTUnwrap(catalog.storage)
        XCTAssertEqual(stats.totalBytes, 13_611_008)
        XCTAssertEqual(stats.freeBytes, 12_562_432)
        XCTAssertEqual(stats.usedBytes, 1_048_576)
        XCTAssertEqual(stats.miosBytes, 5415)
        XCTAssertEqual(catalog.slotFiles?.map(\.name), (1...6).map { "slot\($0).ntm" })
        XCTAssertEqual(stats.entries, catalog.slotFiles)
        XCTAssertFalse(stats.canClean)
        XCTAssertThrowsError(try run(.cleanStorage(catalog)))
        receiver.alterFiles = { index, reply in
            if index == 4 { reply[20] ^= 1 }
        }
        let stale = try run(.storage)
        XCTAssertNil(stale.slotFiles)
        XCTAssertNil(stale.storage?.entries)
        XCTAssertEqual(stale.storage?.freeBytes, stats.freeBytes)
        XCTAssertEqual(receiver.cleanups, 0)
    }

    func testChangedSessionCatalogDirectoryOrStatsPreventCleanup() throws {
        let catalog = try run(.storage)
        let client = MTHClient { _ in XCTFail("会话不匹配时不应发出请求"); throw URLError(.cancelled) }
        let stale = VehicleSession(deviceID: session.deviceID, serial: session.serial, generation: UUID())
        XCTAssertThrowsError(try ThemeAction.cleanStorage(catalog).run(client: client, session: stale) { _ in })
        XCTAssertThrowsError(try ThemeAction.cleanStorage(catalog).run(client: client) { _ in })
        receiver.sequence += 1
        XCTAssertThrowsError(try run(.cleanStorage(catalog)))
        receiver.sequence -= 1
        receiver.firstName = "other.ntm"
        XCTAssertThrowsError(try run(.cleanStorage(catalog)))
        receiver.firstName = "demo.ntm"
        receiver.orphanBytes += 1
        XCTAssertThrowsError(try run(.cleanStorage(catalog)))
        XCTAssertEqual(receiver.cleanups, 0)
    }

    func testMalformedResponseOrInvalidPathIsNotShown() throws {
        receiver.firstName = "../bad"
        let result = try run(.storage)
        XCTAssertNotNil(result.storage)
        XCTAssertNil(result.storage?.entries)
        XCTAssertEqual(result.storage?.canClean, false)
        XCTAssertThrowsError(try run(.cleanStorage(result)))
        receiver.malformed = true
        let malformed = try run(.storage)
        XCTAssertNil(malformed.storage)
        XCTAssertThrowsError(try run(.cleanStorage(malformed)))
        XCTAssertEqual(receiver.cleanups, 0)
    }

    func testLosingAcknowledgementNeverTriggersAnotherCleanup() throws {
        let catalog = try run(.storage)
        receiver.dropCleanupReply = true
        XCTAssertThrowsError(try run(.cleanStorage(catalog)))
        XCTAssertEqual(receiver.cleanups, 1)
    }

    func testStatsWithoutFileListingCanNeverAuthorizeCleanup() throws {
        receiver.listUnsupported = true
        let catalog = try run(.storage)
        XCTAssertEqual(catalog.storage?.orphanFiles, 1)
        XCTAssertEqual(catalog.storage?.canClean, false)
        XCTAssertThrowsError(try run(.cleanStorage(catalog)))
        XCTAssertEqual(receiver.cleanups, 0)
    }
}

extension ThemeStorageTests {
    func testDiagnosticsUseOnlyReadOnlyRootAndVerifySequenceAndPhysicalNames() throws {
        receiver.marketSlotCount = 8
        receiver.requestRoot = true
        let list = try run(.diagnostics)
        XCTAssertEqual(list.diagnostics?.count, 8)
        XCTAssertEqual(list.diagnostics?.first?.name, "asuka1.ntm")
        XCTAssertNil(list.storage)
        XCTAssertEqual(receiver.requests.map { $0[5] }, [1, 2, 2, 49, 49])
        receiver.alterFiles = { _, page in page[20] ^= 1 }
        XCTAssertThrowsError(try run(.diagnostics))
        receiver.alterFiles = { _, page in page[32] = 0x77 }
        XCTAssertThrowsError(try run(.diagnostics))
        XCTAssertEqual(receiver.cleanups, 0)
    }
}
