import XCTest
@testable import NinebotDebug

final class TFTServiceTests: XCTestCase {
    private func wallpaper() throws -> TFTWallpaper {
        var pixels = [UInt8]()
        for i in 0..<17400 {
            var c: [UInt8] = [0,0,0,255]
            c[i / 5800] = 255
            pixels.append(contentsOf: c)
        }
        return try TFTWallpaper(rgba: pixels)
    }

    func testAndroidRGBFixture() throws {
        let file = try wallpaper().file
        XCTAssertEqual(file.count, 22184)
        XCTAssertEqual(sha256Hex(file), "8a6112d6e7ace36fc5fc6c5e9cb08f421aa14c43f1f29641d19054eec8d1a4cb")
        XCTAssertThrowsError(try TFTWallpaper(rgba: [0,0,0,255]))
    }

    @MainActor func testCompleteAndAbort() async throws {
        let image = try wallpaper()
        for window in [1,16,64,0,65,-1] {
            var progress = [Int](), data = Data(), finish = false, abort = false, waiting = true
            do {
                try await image.upload(exchange: { request in
                    switch request.command {
                    case 0x8a:
                        let t = String(decoding: request.data, as: UTF8.self)
                        if t == "NBG1AB" { abort = true }
                        if t == "NBG1ST", waiting { waiting = false; return Data("NBG1WT".utf8) }
                        if t == "NBG1ON" { XCTAssertTrue(finish) }
                        return Data("NBG1OK".utf8)
                    case 0x76:
                        XCTAssertFalse(waiting)
                        XCTAssertEqual(request.data.count, 27)
                        XCTAssertEqual(request.data.suffix(16), md5(image.file))
                        return Data([1,UInt8(abs(window)),0,255,255,255,255,0,0,0,0])
                    case 0x77:
                        let seq = data.count / 128
                        XCTAssertEqual(Int(request.index), seq % max(1,abs(window)))
                        data.append(request.data)
                        let ack = (seq+1) % max(1,abs(window)) == 0 || data.count == 22184
                        XCTAssertEqual(request.responseLength, ack ? 4 : -1)
                        return ack ? Data.le32(UInt32(window < 0 ? 11 : seq)) : Data()
                    case 0x78:
                        XCTAssertEqual(data,image.file)
                        finish = true
                        return Data()
                    default:
                        XCTFail("unexpected command")
                        return Data()
                    }
                }, progress: { progress.append($0) }, pause: { _ in })
                XCTAssertTrue((1...64).contains(window))
                XCTAssertEqual(progress.last,100)
                XCTAssertFalse(abort)
            } catch {
                XCTAssertFalse((1...64).contains(window))
                XCTAssertFalse(finish)
                XCTAssertTrue(abort)
                XCTAssertFalse(progress.contains(100))
            }
        }
    }

    func testServiceReceipts() throws {
        let request = TFTServiceRequest(command: 0x77, index: 9, data: Data([0xaa]), responseLength: -1)
        let wire = try request.direct(token: 0x04030201)
        XCTAssertEqual(wire, Data([78,66,87,49,1,2,3,4,0x77,9,1,0xaa]))
        var r = try TFTReceipt(request: wire, expectedIndex: request.replyIndex, length: -1)
        r.confirmWrite()
        for frame in [[78,66,82,49,1,2,3,5,0x77,9,0],[78,66,82,49,1,2,3,4,0x77,8,0]] as [[UInt8]] {
            r.accept(Data(frame))
            XCTAssertNil(r.result)
        }
        r.accept(Data([78,66,82,49,1,2,3,4,0x77,9,0]))
        XCTAssertEqual(r.result,Data())
        let ctl = TFTServiceRequest(command: 0x8a, index: 5, data: Data("NBG1ST".utf8), responseLength: 6)
        var receipt = try TFTReceipt(request: ctl.direct(token: 3), expectedIndex: 5, length: 6)
        let ok = Data("NBG1OK".utf8)
        receipt.accept(Data([78,66,82,49,3,0,0,0,0x8a,5,6]) + ok)
        XCTAssertNil(receipt.result)
        receipt.confirmWrite()
        XCTAssertEqual(receipt.result,ok)
        XCTAssertTrue(ctl.acceptsTunnel(Data([90,165,10,1,62,113,247,87,138,5,6]) + ok))
        XCTAssertFalse(ctl.acceptsTunnel(Data([90,165,10,1,62,113,247,87,138,4,6]) + ok))
        XCTAssertThrowsError(try TFTServiceRequest.debug(true).tunnel())
    }

    func testDebug() throws {
        var bytes = Data("DBG1".utf8) + Data([1,1,4,5,3,2,164,1,246,255,255,255,10,0])
        bytes.append(Data.le32(123))
        bytes.append(Data.le32(33))
        bytes.append(contentsOf: [2,0,1,2])
        bytes.append(Data(repeating:255,count:14))
        let s = try TFTDebugSnapshot(bytes)
        XCTAssertEqual(s.power,"-10")
        XCTAssertEqual(s.voltage,"—")
        XCTAssertEqual(s.events,[513])
        XCTAssertEqual(s.sequence,33)
        bytes[5] = 0
        XCTAssertThrowsError(try TFTDebugSnapshot(bytes))
    }
}
