import Darwin
import Foundation

enum MTHTransport: String, Sendable {
    case udp = "UDP", tcp = "TCP"
}

protocol MTHChannel: AnyObject {
    var transport: MTHTransport { get }
    func exchange(_ request: Data, timeout: TimeInterval) throws -> Data
    func close()
}

/// Optional, ordered TCP DATA requests only. Control operations remain single-flight.
protocol MTHWindowChannel: MTHChannel {
    func exchangeWindow(_ requests: [Data], timeout: TimeInterval, onReply: (Data) throws -> Void) throws
}

/// MTH1 主题服务。由一个后台任务串行使用，取消任务即可中断轮询。
final class MTHSocket: MTHWindowChannel {
    static let themePort: UInt16 = 16869
    private static let magicAndVersion: [UInt8] = [0x4d, 0x54, 0x48, 0x31, 1]
    private static let frameSize = 24...1200
    private static var now: TimeInterval { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

    enum Failure: LocalizedError {
        case address, wifi, closed, timeout, framing, io(Int32)

        var errorDescription: String? {
            switch self {
            case .address: return "仪表主题服务的局域网地址无效。"
            case .wifi: return "无法使用 Wi-Fi 接口，请确认已连接仪表热点。"
            case .closed: return "仪表主题连接已断开。"
            case .timeout: return "等待仪表主题服务应答超时。"
            case .framing: return "仪表主题消息格式或长度异常。"
            case .io(let code): return "仪表主题通信失败（网络错误 \(code)）。"
            }
        }
    }

    /// Only transport loss is recoverable. In particular, a permissions
    /// failure or malformed stream must never trigger a protocol switch.
    static func canReconnect(after error: Error) -> Bool {
        if let socketError = error as? Failure {
            switch socketError {
            case .timeout, .closed: return true
            case .io(let code):
                return [ECONNREFUSED, ECONNRESET, ECONNABORTED, EPIPE, ENOTCONN,
                        ETIMEDOUT, EHOSTUNREACH, ENETUNREACH, ENETDOWN].contains(code)
            case .address, .wifi, .framing: return false
            }
        }
        guard let urlError = error as? URLError else { return false }
        return [.cannotConnectToHost, .networkConnectionLost, .timedOut].contains(urlError.code)
    }

    let transport: MTHTransport
    private var fd: Int32 = -1

    convenience init(host: String, transport: MTHTransport, connectionBudget: TimeInterval? = nil) throws {
        var ip = in_addr()
        guard !host.utf8.contains(0), inet_pton(AF_INET, host, &ip) == 1 else { throw Failure.address }
        let value = UInt32(bigEndian: ip.s_addr)
        let local = value >> 24 == 10 || value >> 20 == 0xac1 ||
            value >> 16 == 0xc0a8 || value >> 16 == 0xa9fe
        guard local, value & 255 != 0, value & 255 != 255 else { throw Failure.address }
        try self.init(ip: ip, port: Self.themePort, transport: transport, interface: "en0", connectionBudget: connectionBudget)
    }

    #if DEBUG
    convenience init(loopbackPort: UInt16, transport: MTHTransport) throws {
        try self.init(ip: in_addr(s_addr: INADDR_LOOPBACK.bigEndian),
                      port: loopbackPort, transport: transport, interface: "lo0")
    }
    #endif

    private init(ip: in_addr, port: UInt16, transport: MTHTransport, interface: String,
                 connectionBudget: TimeInterval? = nil) throws {
        let budget = min(connectionBudget ?? 2.5, transport == .tcp ? 0.9 : 2.5)
        guard budget > 0 else { throw Failure.timeout }
        let deadline = Self.now + budget
        self.transport = transport
        try Task.checkCancellation()
        fd = socket(AF_INET, transport == .udp ? SOCK_DGRAM : SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure.io(errno) }
        do {
            var index = if_nametoindex(interface)
            guard index != 0, setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &index,
                                         socklen_t(MemoryLayout.size(ofValue: index))) == 0 else { throw Failure.wifi }
            var on: Int32 = 1
            guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
                  setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on,
                             socklen_t(MemoryLayout.size(ofValue: on))) == 0 else { throw Failure.io(errno) }
            if transport == .tcp {
                // Small control frames and the last short DATA must not wait behind a previous write.
                _ = setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, socklen_t(MemoryLayout.size(ofValue: on)))
            }
            var peer = sockaddr_in()
            peer.sin_family = sa_family_t(AF_INET)
            peer.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            peer.sin_addr = ip
            peer.sin_port = port.bigEndian
            let size = socklen_t(MemoryLayout<sockaddr_in>.size)
            let result = withUnsafePointer(to: &peer) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, size) }
            }
            if result != 0 {
                guard errno == EINPROGRESS else { throw Failure.io(errno) }
                // Most older dashboards have UDP only. Keep the TCP probe short.
                try waitFor(Int16(POLLOUT), until: deadline)
                var code: Int32 = 0
                var length = socklen_t(MemoryLayout.size(ofValue: code))
                guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &code, &length) == 0 else { throw Failure.io(errno) }
                guard code == 0 else { throw Failure.io(code) }
            }
        } catch {
            close()
            throw error
        }
    }

    deinit { close() }

    func close() {
        guard fd >= 0 else { return }
        Darwin.close(fd)
        fd = -1
    }

    private func waitFor(_ events: Int16, until deadline: TimeInterval) throws {
        var p = pollfd(fd: fd, events: events, revents: 0)
        while true {
            try Task.checkCancellation()
            let remaining = deadline - Self.now
            guard remaining > 0 else { throw Failure.timeout }
            let ms = Int32(min(50, ceil(remaining * 1000)))
            let n = poll(&p, 1, ms)
            if n < 0 {
                if errno == EINTR { continue }
                throw Failure.io(errno)
            }
            if n == 0 { continue }
            // 对端断开前可能已发出最后一帧，此时仍应读完缓冲区。
            guard p.revents & events != 0 else {
                var code: Int32 = 0
                var size = socklen_t(MemoryLayout.size(ofValue: code))
                guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &code, &size) == 0 else { throw Failure.io(errno) }
                if code != 0 { throw Failure.io(code) }
                throw Failure.closed
            }
            return
        }
    }

    private func write(_ bytes: Data, until deadline: TimeInterval) throws {
        try bytes.withUnsafeBytes { buffer in
            var sent = 0
            while sent < buffer.count {
                try waitFor(Int16(POLLOUT), until: deadline)
                let n = Darwin.send(fd, buffer.baseAddress!.advanced(by: sent), buffer.count - sent, 0)
                if n < 0 {
                    if errno == EINTR || errno == EAGAIN { continue }
                    throw Failure.io(errno)
                }
                guard n > 0, transport == .tcp || n == buffer.count else { throw Failure.closed }
                sent += n
            }
        }
    }

    private func read(_ count: Int, until deadline: TimeInterval) throws -> Data {
        var data = Data(count: count)
        let length = try data.withUnsafeMutableBytes { buffer -> Int in
            var received = 0
            repeat {
                try waitFor(Int16(POLLIN), until: deadline)
                let n = Darwin.recv(fd, buffer.baseAddress!.advanced(by: received), count - received, 0)
                if n < 0 {
                    if errno == EINTR || errno == EAGAIN { continue }
                    throw Failure.io(errno)
                }
                if transport == .udp { return n }
                guard n > 0 else { throw Failure.closed }
                received += n
            } while received < count
            return received
        }
        data.count = length
        return data
    }

    private func readTCP(until deadline: TimeInterval) throws -> Data {
        let prefix = try read(4, until: deadline)
        let count = prefix.reversed().reduce(0) { $0 << 8 | Int($1) }
        guard Self.frameSize.contains(count) else { throw Failure.framing }
        let response = try read(count, until: deadline)
        guard response.starts(with: Self.magicAndVersion) else { throw Failure.framing }
        return response
    }

    // One contiguous write, but each frame still has its own length, sequence and CRC.
    // Limit the entire flight to one timeout. A partial stream may never be reused.
    func exchangeWindow(_ requests: [Data], timeout: TimeInterval, onReply: (Data) throws -> Void) throws {
        try Task.checkCancellation()
        guard fd >= 0 else { throw Failure.closed }
        guard timeout.isFinite, timeout > 0 else { throw Failure.timeout }
        guard transport == .tcp, (2...16).contains(requests.count) else { throw Failure.framing }
        let deadline = Self.now + timeout
        var batch = Data(capacity: requests.count * 412)
        for request in requests {
            guard request.startIndex == 0, (25...408).contains(request.count),
                  request.starts(with: Self.magicAndVersion), request[5] == 17,
                  request[7] == 0 else { throw Failure.framing }
            var size = UInt32(request.count).littleEndian
            withUnsafeBytes(of: &size) { batch.append(contentsOf: $0) }
            batch.append(request)
        }
        do {
            try write(batch, until: deadline)
            for _ in requests {
                // Validate before reading the next reply. A rejection must not
                // be hidden by a later timeout or EOF on this TCP stream.
                try onReply(readTCP(until: deadline))
            }
        } catch {
            close()
            throw error
        }
    }

    private func reply(to request: Data, until deadline: TimeInterval) throws -> Data {
        while true {
            let response: Data
            switch transport {
            case .udp:
                // 多读一字节，避免把超长数据报截断后当作合法消息。
                response = try read(Self.frameSize.upperBound + 1, until: deadline)
            case .tcp:
                response = try readTCP(until: deadline)
                if response[8..<12] == request[8..<12], response[5] != request[5] | 0x80 {
                    throw Failure.framing
                }
            }
            // 先核对请求序号与操作。响应的槽位可能由仪表分配，状态码交由上层处理。
            guard Self.frameSize.contains(response.count), response.starts(with: Self.magicAndVersion),
                  response[5] == request[5] | 0x80, response[8..<12] == request[8..<12] else { continue }
            return response
        }
    }

    func exchange(_ request: Data, timeout: TimeInterval) throws -> Data {
        try Task.checkCancellation()
        guard fd >= 0 else { throw Failure.closed }
        guard timeout.isFinite, timeout > 0 else { throw Failure.timeout }
        guard Self.frameSize.contains(request.count), request.starts(with: Self.magicAndVersion) else {
            throw Failure.framing
        }
        let packet = Data(request)
        let deadline = Self.now + timeout
        if transport == .tcp {
            var length = UInt32(packet.count).littleEndian
            var framed = withUnsafeBytes(of: &length) { Data($0) }
            framed.append(packet)
            do {
                try write(framed, until: deadline)
                return try reply(to: packet, until: deadline)
            } catch {
                // 超时可能发生在半帧，禁止在同一字节流上继续发包。
                close()
                throw error
            }
        }

        // COMMIT, SELECT, DELETE, RANGE_SET and FS_STAT slot 1 can change flash. A lost
        // reply must be reconciled by reading the result, never by replay.
        if [UInt8(18), 32, 33, 65].contains(packet[5]) || (packet[5] == 48 && packet[6] == 1) {
            try write(packet, until: deadline)
            return try reply(to: packet, until: deadline)
        }
        let probe = packet[5] == 1 && timeout <= 1.2
        let interval = probe ? 0.6 : 0.75
        for _ in 0..<(probe ? 2 : 5) {
            let end = min(deadline, Self.now + interval)
            // 超时重发同一份数据报，使用同一个请求序号。
            try write(packet, until: end)
            do {
                return try reply(to: packet, until: end)
            } catch Failure.timeout {
                if Self.now >= deadline { break }
            }
        }
        throw Failure.timeout
    }
}
