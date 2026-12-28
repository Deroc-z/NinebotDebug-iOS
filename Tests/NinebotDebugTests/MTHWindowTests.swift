import Foundation
import XCTest
@testable import NinebotDebug

private extension Data {
    mutating func windowWord(_ value: UInt32, at index: Int) {
        replaceSubrange(index..<(index + 4), with: Data.le32(value))
    }
}

/// In-memory receiver. A new channel forgets the stream but retains the bytes
/// actually accepted by the previous connection.
private final class WindowReceiver {
    private class Link: MTHChannel {
        let receiver: WindowReceiver
        let transport: MTHTransport
        var closed = false

        init(_ receiver: WindowReceiver, _ transport: MTHTransport) {
            self.receiver = receiver
            self.transport = transport
        }

        func close() { closed = true }

        func exchange(_ request: Data, timeout: TimeInterval) throws -> Data {
            XCTAssertFalse(closed)
            if request[5] == 17 { receiver.singleFrames += 1 }
            return try receiver.answer(request)
        }
    }

    private final class BatchLink: Link, MTHWindowChannel {
        func exchangeWindow(_ requests: [Data], timeout: TimeInterval,
                            onReply: (Data) throws -> Void) throws {
            XCTAssertFalse(closed)
            XCTAssertEqual(transport, .tcp)
            XCTAssertTrue(timeout.isFinite && timeout > 0)
            XCTAssertTrue((2...16).contains(requests.count))
            XCTAssertTrue(requests.allSatisfy { $0[5] == 17 })
            for (previous, next) in zip(requests, requests.dropFirst()) {
                XCTAssertEqual(next.u32le(8), previous.u32le(8) &+ 1)
                XCTAssertEqual(next.u32le(12), previous.u32le(12) + 384)
            }
            receiver.windows.append(requests.count)
            if let intercept = receiver.intercept {
                for reply in try intercept(receiver, requests) {
                    receiver.offeredReplies += 1
                    try onReply(reply)
                    if receiver.dropAfterFirstACK && receiver.offeredReplies == 1 {
                        throw MTHSocket.Failure.closed
                    }
                }
            } else {
                for request in requests { try onReply(receiver.answer(request)) }
            }
        }
    }

    let file: NTMFile
    var profile = "MKT2"
    var capability: UInt8 = 0xa1
    var connections = [MTHTransport]()
    var controls = [UInt8]()
    var windows = [Int]()
    var singleFrames = 0
    var offeredReplies = 0
    var dropAfterFirstACK = false
    var received = Data()
    var intercept: ((WindowReceiver, [Data]) throws -> [Data])?
    var adjust: ((Data, inout Data) -> Void)?
    private var sequences = Set<UInt32>()

    init(_ size: Int = 384 * 40 + 23) throws {
        var bytes = Data(count: 128)
        bytes.append(contentsOf: (128..<size).map { UInt8($0 % 251) })
        bytes.windowWord(0x314d544e, at: 0)
        bytes.windowWord(0x10080, at: 4)
        bytes.windowWord(UInt32(size), at: 8)
        bytes.windowWord(NTMFile.crc(bytes.dropFirst(128)), at: 12)
        bytes.windowWord(854 + (480 << 16), at: 20)
        bytes.replaceSubrange(28..<32, with: "demo".utf8)
        bytes.windowWord(NTMFile.crc(bytes.prefix(128)), at: 16)
        file = try NTMFile(data: bytes, name: "demo.ntm")
    }

    func client(plain: Bool = false, unavailableTCP: Set<Int> = []) -> MTHClient {
        MTHClient { mode in
            self.connections.append(mode)
            if mode == .tcp && unavailableTCP.contains(self.connections.count) {
                throw MTHSocket.Failure.timeout
            }
            if plain { return Link(self, mode) }
            return BatchLink(self, mode)
        }
    }

    func answer(_ request: Data) throws -> Data {
        XCTAssertEqual(request.prefix(5), Data("MTH1\u{1}".utf8))
        XCTAssertEqual(request[7], 0)
        XCTAssertTrue(sequences.insert(request.u32le(8)).inserted)
        let op = request[5]
        if op != 17 { controls.append(op) }
        var reply = Data(request.prefix(12)) + Data(count: 12)
        reply[5] |= 0x80
        switch op {
        case 1:
            reply[6] = capability
            reply.windowWord(1_048_576, at: 12)
            reply.windowWord(1, at: 16)
            reply.windowWord(0x314d544e, at: 20)
            reply.append(contentsOf: profile.utf8)
        case 16:
            XCTAssertEqual(request[6], 0)
            XCTAssertEqual(request.u32le(16), UInt32(file.data.count))
            XCTAssertEqual(request.u32le(20), file.sum)
            XCTAssertEqual(request.dropFirst(24), file.data[28..<48])
            reply[6] = 3
            reply.windowWord(UInt32(received.count), at: 12)
        case 17:
            let body = Data(request.dropFirst(24))
            XCTAssertEqual(request[6], 3)
            XCTAssertEqual(Int(request.u32le(12)), received.count)
            XCTAssertEqual(Int(request.u32le(16)), body.count)
            XCTAssertEqual(body.count, min(384, file.data.count - received.count))
            XCTAssertEqual(request.u32le(20), NTMFile.crc(body))
            received.append(body)
            reply.windowWord(UInt32(received.count), at: 12)
        case 18:
            XCTAssertEqual(request[6], 3)
            XCTAssertEqual(request.u32le(20), file.sum)
            XCTAssertEqual(received, file.data)
            reply.windowWord(3, at: 12)
        case 2:
            XCTAssertTrue(controls.contains(18))
            var records = Data(count: 512)
            let slot = 3 * 64
            records[slot] = 1
            records.windowWord(UInt32(file.data.count), at: slot + 4)
            records.windowWord(file.sum, at: slot + 8)
            records.replaceSubrange((slot + 12)..<(slot + 16), with: "demo".utf8)
            let start = Int(request.u32le(12)) * 64
            let count = connections.last == .udp ? 256 : 512
            reply[6] = 255
            reply.windowWord(UInt32(count), at: 16)
            reply.windowWord(7, at: 20)
            reply.append(records[start..<(start + count)])
        default:
            XCTFail("Unexpected operation \(op)")
            throw MTHSocket.Failure.framing
        }
        adjust?(request, &reply)
        return reply
    }
}

final class MTHWindowTests: XCTestCase {
    func testHealthyTCPGrowsWindowAndKeepsEveryFrameAndReadback() throws {
        let receiver = try WindowReceiver(384 * 256 + 1)
        let completed = expectation(description: "One verified completion")
        let result = try receiver.client().upload(receiver.file, activate: false) { sent, total in
            if sent == total { completed.fulfill() }
        }
        wait(for: [completed], timeout: 1)
        XCTAssertEqual(receiver.windows.first, 4)
        XCTAssertEqual(receiver.windows.max(), 16)
        XCTAssertLessThan(receiver.windows.count + receiver.singleFrames, 32)
        XCTAssertEqual(receiver.windows.reduce(0, +) + receiver.singleFrames, 257)
        XCTAssertEqual(receiver.controls, [1, 16, 18, 2])
        XCTAssertEqual(result.slots.first?.crc, receiver.file.sum)
        XCTAssertEqual(result.slots.first?.size, receiver.file.data.count)
    }

    func testShortAndExactFinalFrames() throws {
        for size in [129, 384, 385, 4 * 384 - 1, 4 * 384, 4 * 384 + 1] {
            let receiver = try WindowReceiver(size)
            _ = try receiver.client().upload(receiver.file, activate: false) { _, _ in }
            XCTAssertEqual(receiver.windows.reduce(0, +) + receiver.singleFrames, (size + 383) / 384)
            XCTAssertEqual(receiver.controls, [1, 16, 18, 2])
        }
    }

    func testOlderReceiversUDPAndPlainChannelsKeepSingleFrameExchange() throws {
        for (profile, code, plain, udp): (String, UInt8, Bool, Bool) in [
            ("MKT1", 0xa1, false, false), ("", 0xa1, false, false),
            ("MKT2", 0, false, false), ("MKT2", 0xa2, false, false),
            ("MKT2_extra", 0xa1, false, false), ("MKT2", 0xa1, true, false),
            ("MKT2", 0xa1, false, true)
        ] {
            let receiver = try WindowReceiver(384 * 8 + 1)
            receiver.profile = profile
            receiver.capability = code
            let client = receiver.client(plain: plain, unavailableTCP: udp ? [1] : [])
            let result = try client.upload(receiver.file, activate: false) { _, _ in }
            XCTAssertEqual(result.transport, udp ? .udp : .tcp)
            XCTAssertTrue(receiver.windows.isEmpty)
            XCTAssertEqual(receiver.singleFrames, 9)
        }
    }

    func testLossResumesAtStartMiddleOrEndOfWindowAfterRevalidation() throws {
        for accepted in [0, 2, 4] {
            let receiver = try WindowReceiver()
            receiver.intercept = { peer, requests in
                peer.intercept = nil
                guard accepted > 0 else { throw MTHSocket.Failure.closed }
                peer.dropAfterFirstACK = true
                return try requests.prefix(accepted).map(peer.answer)
            }
            let verified = expectation(description: "Revalidate before reopening")
            let client = receiver.client()
            client.verifyReconnect = { verified.fulfill() }
            _ = try client.upload(receiver.file, activate: false) { _, _ in }
            wait(for: [verified], timeout: 1)
            XCTAssertEqual(receiver.connections, [.tcp, .tcp])
            XCTAssertEqual(receiver.offeredReplies, accepted == 0 ? 0 : 1)
            XCTAssertEqual(receiver.controls, [1, 16, 1, 16, 18, 2])
            XCTAssertEqual(receiver.received, receiver.file.data)
        }
    }

    func testLostFinalWindowAcceptsExactUnalignedEndWithoutSendingAgain() throws {
        let receiver = try WindowReceiver(3 * 384 + 1)
        receiver.intercept = { peer, requests in
            _ = try requests.map(peer.answer)
            throw MTHSocket.Failure.timeout
        }
        _ = try receiver.client().upload(receiver.file, activate: false) { _, _ in }
        XCTAssertEqual(receiver.windows, [4])
        XCTAssertEqual(receiver.singleFrames, 0)
        XCTAssertEqual(receiver.controls, [1, 16, 1, 16, 18, 2])
    }

    func testLossAtFullSpeedReducesWindowThenCleanRepliesRestoreIt() throws {
        let receiver = try WindowReceiver(384 * 160)
        receiver.intercept = { peer, requests in
            guard requests.count == 16 else { return try requests.map(peer.answer) }
            peer.intercept = nil
            _ = try requests.prefix(7).map(peer.answer)
            throw MTHSocket.Failure.closed
        }
        _ = try receiver.client().upload(receiver.file, activate: false) { _, _ in }
        let loss = try XCTUnwrap(receiver.windows.firstIndex(of: 16))
        let resumed = receiver.windows.dropFirst(loss + 1)
        XCTAssertLessThan(try XCTUnwrap(resumed.first), 16)
        XCTAssertTrue(resumed.contains(16))
        XCTAssertEqual(receiver.controls, [1, 16, 1, 16, 18, 2])
    }

    func testFailedTCPReopenResumesPartialWindowOverSingleFrameUDP() throws {
        let receiver = try WindowReceiver(384 * 9)
        receiver.intercept = { peer, requests in
            _ = try requests.prefix(2).map(peer.answer)
            throw MTHSocket.Failure.closed
        }
        let client = receiver.client(unavailableTCP: [2])
        let result = try client.upload(receiver.file, activate: false) { _, _ in }
        XCTAssertEqual(receiver.connections, [.tcp, .tcp, .udp])
        XCTAssertEqual(result.transport, .udp)
        XCTAssertEqual(receiver.windows, [4])
        XCTAssertEqual(receiver.singleFrames, 7)
        XCTAssertEqual(receiver.controls, [1, 16, 1, 16, 18, 2, 2])
    }

    func testFailedRevalidationStopsBeforeOpeningAnotherSocket() throws {
        let receiver = try WindowReceiver()
        receiver.intercept = { _, _ in throw MTHSocket.Failure.closed }
        let client = receiver.client()
        client.verifyReconnect = { throw URLError(.cancelled) }
        XCTAssertThrowsError(try client.upload(receiver.file, activate: false) {
            XCTAssertLessThan($0, $1)
        })
        XCTAssertEqual(receiver.connections, [.tcp])
        XCTAssertEqual(receiver.windows, [4])
        XCTAssertEqual(receiver.controls, [1, 16])
    }

    func testReconnectRejectsChangedIdentitySlotOrImpossibleOffset() throws {
        enum Fault: CaseIterable { case capability, slot, rewind, unaligned, pastWindow, unsentEnd }
        for fault in Fault.allCases {
            let receiver = try WindowReceiver()
            receiver.intercept = { peer, requests in
                if peer.windows.count == 1 { return try requests.map(peer.answer) }
                let start = peer.received.count
                let end = start + requests.count * 384
                let total = peer.file.data.count
                _ = try requests.prefix(2).map(peer.answer)
                peer.adjust = { request, reply in
                    if request[5] == 1 && fault == .capability { reply[6] = 0 }
                    guard request[5] == 16 else { return }
                    switch fault {
                    case .capability: XCTFail("BEGIN sent after capability change")
                    case .slot: reply[6] = 4
                    case .rewind: reply.windowWord(UInt32(start - 384), at: 12)
                    case .unaligned: reply.windowWord(UInt32(start + 1), at: 12)
                    case .pastWindow: reply.windowWord(UInt32(end + 384), at: 12)
                    case .unsentEnd: reply.windowWord(UInt32(total), at: 12)
                    }
                }
                throw MTHSocket.Failure.timeout
            }
            XCTAssertThrowsError(try receiver.client().upload(receiver.file, activate: false) {
                XCTAssertLessThan($0, $1)
            }, "\(fault)")
            XCTAssertEqual(receiver.windows.count, 2, "\(fault)")
            XCTAssertEqual(receiver.controls, fault == .capability ? [1, 16, 1] : [1, 16, 1, 16], "\(fault)")
        }
    }

    func testEveryACKMustBePresentOrderedValidAndSuccessfulBeforeCommit() throws {
        enum Fault: CaseIterable {
            case missing, extra, short, oversized, swapped, version, operation, sequence, slot, offset, refused
            case restart, crcFailure, fatalAfterRetryable
        }
        for fault in Fault.allCases {
            let receiver = try WindowReceiver(4 * 384)
            receiver.intercept = { peer, requests in
                var replies = try requests.map(peer.answer)
                guard replies.count == 4 else { throw MTHSocket.Failure.framing }
                switch fault {
                case .missing: replies.removeLast()
                case .extra: replies.append(replies[3])
                case .short: replies[1].removeLast()
                case .oversized: replies[1].append(0)
                case .swapped: replies.swapAt(1, 2)
                case .version: replies[1][4] ^= 1
                case .operation: replies[1][5] ^= 1
                case .sequence: replies[1][8] ^= 1
                case .slot: replies[1][6] ^= 1
                case .offset: replies[1][12] ^= 1
                case .refused: replies[1][7] = 2
                case .restart: replies[1][7] = 1
                case .crcFailure: replies[1][7] = 5
                case .fatalAfterRetryable:
                    replies[1][7] = 5
                    replies[2][7] = 2
                }
                return replies
            }
            XCTAssertThrowsError(try receiver.client().upload(receiver.file, activate: false) {
                XCTAssertLessThan($0, $1)
            }, "\(fault)")
            XCTAssertEqual(receiver.windows, [4], "\(fault)")
            XCTAssertEqual(receiver.controls, [1, 16], "\(fault)")
            if [.refused, .restart, .crcFailure, .fatalAfterRetryable].contains(fault) {
                XCTAssertEqual(receiver.offeredReplies, 2, "Read past negative ACK: \(fault)")
            }
        }
    }

    func testCancellationAndFramingErrorsNeverTriggerRecoveryOrCommit() throws {
        for error: Error in [CancellationError(), MTHSocket.Failure.framing] {
            let receiver = try WindowReceiver()
            receiver.intercept = { _, _ in throw error }
            XCTAssertThrowsError(try receiver.client().upload(receiver.file, activate: false) {
                XCTAssertLessThan($0, $1)
            }) { XCTAssertEqual($0 is CancellationError, error is CancellationError) }
            XCTAssertEqual(receiver.connections, [.tcp])
            XCTAssertEqual(receiver.windows, [4])
            XCTAssertEqual(receiver.controls, [1, 16])
        }
    }

    func testTaskCancelledDuringFinalWindowCannotReportOrSaveIt() async throws {
        let receiver = try WindowReceiver(4 * 384)
        receiver.intercept = { peer, requests in
            let replies = try requests.map(peer.answer)
            withUnsafeCurrentTask { $0?.cancel() }
            return replies
        }
        let upload = Task {
            try receiver.client().upload(receiver.file, activate: false) { sent, _ in
                XCTAssertEqual(sent, 0)
            }
        }
        do {
            _ = try await upload.value
            XCTFail("Unexpected completion after cancellation")
        } catch is CancellationError {}
        XCTAssertEqual(receiver.windows, [4])
        XCTAssertEqual(receiver.controls, [1, 16])
    }

    func testCorruptReadbackCannotReportCompletionOrRepeatCommit() throws {
        let receiver = try WindowReceiver()
        receiver.adjust = { request, reply in
            if request[5] == 2 { reply[24 + 3 * 64 + 8] ^= 1 }
        }
        XCTAssertThrowsError(try receiver.client().upload(receiver.file, activate: false) {
            XCTAssertLessThan($0, $1)
        })
        XCTAssertEqual(receiver.controls, [1, 16, 18, 2])
    }
}
