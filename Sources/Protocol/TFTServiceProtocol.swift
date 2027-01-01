import Foundation

// NBW1 is a dedicated, user-enabled instrument service. Keep its resources
// separate from TFT firmware IAP, Market8 and the vehicle command queue.
struct TFTServiceRequest {
    let command: UInt8
    let index: UInt8
    let data: Data
    let responseLength: Int

    var replyIndex: UInt8 {
        if command == 0x90 || responseLength < 0 { return index }
        return command == 0x8a ? 5 : 0
    }

    func direct(token: UInt32) throws -> Data {
        guard data.count <= 128 else { throw BLEError.message("TFT 请求过长") }
        return Data("NBW1".utf8) + Data.le32(token) + Data([command, index, UInt8(data.count)]) + data
    }

    func tunnel() throws -> Data {
        guard data.count <= 128, [0x8a, 0x76, 0x77, 0x78].contains(command) else {
            throw BLEError.message("无效的背景图请求")
        }
        return Data([0x5a, 0xa5, UInt8(data.count + 4), 0x3e, 1, 0x70, 0xf7,
                     0x57, command, index, UInt8(data.count)]) + data
    }

    func acceptsTunnel(_ reply: Data) -> Bool {
        guard (0...128).contains(responseLength), reply.count == responseLength + 11 else { return false }
        return reply.starts(with: [0x5a, 0xa5, UInt8(responseLength + 4), 1, 0x3e, 0x71, 0xf7,
                                  0x57, command, replyIndex, UInt8(responseLength)])
    }

    static func debug(_ enable: Bool?) -> Self {
        let body = enable.map { $0 ? "DBG1ON" : "DBG1OF" } ?? ""
        return .init(command: 0x90, index: enable == nil ? 1 : 0, data: Data(body.utf8), responseLength: enable == nil ? 44 : 6)
    }
}

struct TFTDebugSnapshot {
    let page, nativePage, selection, queued: Int
    let speed, power, voltage, current: String
    let tick, sequence: UInt32
    let events: [Int]

    init(_ input: Data) throws {
        guard input.count == 44, input.starts(with: [68,66,71,49,1]), input.u8(5) != 0 else {
            throw BLEError.message("调试已停止或快照格式不匹配")
        }
        func scaled(_ offset: Int, _ scale: Double, _ format: String) -> String {
            let value = input.u16le(offset)
            return value == 65535 ? "—" : String(format: format, Double(value) / scale)
        }
        page = input.u8(6)
        nativePage = input.u8(7)
        selection = input.u8(8)
        queued = input.u8(9)
        speed = scaled(10, 10, "%.1f")
        power = String(Int16(truncatingIfNeeded: input.u16le(12)))
        voltage = scaled(14, 100, "%.2f")
        current = scaled(16, 10, "%.1f")
        tick = input.u32le(18)
        sequence = input.u32le(22)
        events = (0..<min(input.u8(26), 8)).map { input.u16le(28 + 2 * $0) }.filter { $0 != 65535 }
    }
}

struct TFTWallpaper {
    static let width = 120, height = 145
    private static let size = 22_184
    let file: Data

    init(rgba: [UInt8]) throws {
        guard rgba.count == Self.width * Self.height * 4 else { throw BLEError.message("背景图尺寸不匹配") }
        var image = [UInt8](repeating: 0, count: Self.size)
        func word(_ offset: Int, _ value: Int) {
            image[offset] = UInt8(truncatingIfNeeded: value)
            image[offset + 1] = UInt8(truncatingIfNeeded: value >> 8)
        }
        image.replaceSubrange(0..<4, with: "NBG1".utf8)
        word(4, Self.width)
        word(6, Self.height)
        for n in 0..<256 {
            let r = (n >> 5) * 31 / 7, g = ((n >> 2) & 7) * 63 / 7, b = (n & 3) * 31 / 3
            word(12 + 2*n, (r << 11) | (g << 5) | b)
        }
        let matrix = [0,8,2,10,12,4,14,6,3,11,1,9,15,7,13,5]
        let end = 524 + Self.width * Self.height
        for i in 0..<(end - 524) {
            let threshold = matrix[((i / Self.width) & 3) * 4 + (i & 3)] * 255
            func channel(_ c: Int, _ steps: Int) -> Int { (Int(rgba[i*4+c]) * steps * 16 + threshold) / 4080 }
            image[524+i] = UInt8((channel(0,7) << 5) | (channel(1,7) << 2) | channel(2,3))
        }
        var a = 1, b = 0
        for byte in image[12..<end] { a = (a + Int(byte)) % 65521; b = (b + a) % 65521 }
        word(8,a)
        word(10,b)
        image.replaceSubrange((Self.size-4)..<Self.size, with: "NBG!".utf8)
        file = Data(image)
    }

    typealias Exchange = @MainActor (TFTServiceRequest) async throws -> Data

    @MainActor func upload(exchange: Exchange, progress: (Int) -> Void,
                pause: (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) }) async throws {
        let ok = Data("NBG1OK".utf8)
        func control(_ text: String) async throws -> Data {
            try await exchange(.init(command: 0x8a, index: 5, data: Data(text.utf8), responseLength: 6))
        }
        progress(0)
        guard try await control("NBG1?!") == ok else {
            throw BLEError.message("请确认仪表已开启蓝牙换图，且已安装配套背景版固件。")
        }
        do {
            let deadline = ProcessInfo.processInfo.systemUptime + 3
            var ready = try await control("NBG1ST")
            while ready == Data("NBG1WT".utf8), ProcessInfo.processInfo.systemUptime < deadline {
                try await pause(100_000_000)
                ready = try await control("NBG1ST")
            }
            guard ready == ok else { throw BLEError.message("仪表尚未准备好换图") }
            let begin = Data.le32(UInt32(file.count)) + Data([1]) + Data("NBG1".utf8) + Data([1,0]) + md5(file)
            let reply = try await exchange(.init(command: 0x76, index: 5, data: begin, responseLength: 11))
            let window = reply.u16le(1)
            guard reply.count == 11, reply.u8(0) == 1, (1...64).contains(window), reply.u32le(3) == .max else {
                throw BLEError.message("仪表返回的换图窗口无效")
            }
            for offset in stride(from: 0, to: file.count, by: 128) {
                try Task.checkCancellation()
                let end = min(offset + 128, file.count), seq = offset / 128
                let i = seq % window
                let ack = i == window-1 || end == file.count
                let receipt = try await exchange(.init(command: 0x77, index: UInt8(i),
                    data: file.slice(offset,end), responseLength: ack ? 4 : -1))
                if ack {
                    guard receipt.count == 4, receipt.u32le(0) == UInt32(seq) else {
                        throw BLEError.message("背景图第 \(seq+1) 包回执不匹配，已停止")
                    }
                    progress(4 + end * 90 / file.count)
                }
                try await pause(25_000_000)
            }
            progress(97)
            _ = try await exchange(.init(command: 0x78, index: 0, data: Data(), responseLength: 0))
            guard try await control("NBG1ON") == ok else { throw BLEError.message("仪表未确认保存背景图") }
            progress(100)
        } catch {
            _ = try? await control("NBG1AB")
            throw error
        }
    }
}
