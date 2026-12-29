import Foundation

struct MTHSlot: Identifiable, Sendable, Equatable {
    let id: Int
    let slug: String
    let title: String
    let size: Int
    let crc: UInt32
}

struct MTHCatalog: Sendable, Equatable {
    let slots: [MTHSlot]
    let active: Int     // 255 表示内置主题
    let sequence: UInt32
    let transport: MTHTransport
    let limit: Int
    var storage: ThemeStorage? = nil
    var storageRequested = false
    // Some MKT2 receivers expose a read-only virtual slot directory without
    // implementing statfs. Such a list never authorizes orphan cleanup.
    var slotFiles: [ThemeStorage.Entry]? = nil
    var diagnostics: [ThemeStorage.Entry]? = nil
    var storageIssue: String? = nil
    var marketReceiver = false
    var market2 = false
    // HELLO byte 6 is a capability code. LIST byte 6 is the active slot.
    // Unknown codes still participate in identity checks and grant nothing.
    var helloCapability: UInt8 = 0
    var reportsTrueColorV1: Bool { market2 && helloCapability == 0xA1 }

    func sameDirectory(as other: MTHCatalog) -> Bool {
        sequence == other.sequence && active == other.active && slots == other.slots &&
        limit == other.limit && marketReceiver == other.marketReceiver &&
        market2 == other.market2 && helloCapability == other.helloCapability
    }
}

/// A catalog read proved storage succeeded, but the requested activation did not.
struct MTHSavedInactive: LocalizedError {
    let catalog: MTHCatalog
    let slot: Int
    var errorDescription: String? {
        "主题已保存到槽位 \(slot + 1)，尚未启用。可在该槽位点「启用」，无需重复上传。"
    }
}

/// 每个后台任务独占一个客户端。MTH1 的偏移量和进度都以字节计。
final class MTHClient {
    private enum Operation: UInt8 {
        case hello = 1, list = 2, begin = 16, data = 17, commit = 18, select = 32, delete = 33
        case fsStat = 48, fsList = 49
        case rangeGet = 64, rangeSet = 65
    }

    private enum Failure: LocalizedError {
        case link(Error), invalid(String), refused(UInt8), resource(String), inconsistent, uncertain

        var errorDescription: String? {
            switch self {
            case .link(let error): return error.localizedDescription
            case .invalid(let message), .resource(let message): return message
            case .inconsistent: return "仪表主题目录不完整或已变化，请重新刷新。"
            case .uncertain: return "无法核实仪表上的操作结果。请先刷新主题槽位，再决定是否重试。"
            case .refused(let code):
                switch code {
                case 1: return "仪表拒绝了请求，请刷新槽位并检查接收状态。"
                case 2: return "请停车挂 P 挡后再操作。"
                case 3: return "仪表主题槽位已满。"
                case 5: return "仪表校验主题数据失败。"
                case 6: return "仪表不支持此主题格式（状态 6）。请核对仪表版本和主题所需功能。"
                case 7: return "仪表忙或槽位已变化，请刷新槽位。中断后请选同一文件续传，或重新开启接收。"
                default: return "仪表拒绝了主题请求（状态 \(code)）。"
                }
            }
        }
    }

    // A legacy negative ACK may echo the request's offset and CRC. Only the
    // exact 24-byte ERR4 extension can identify a specific failure.
    private enum ResourceIssue: UInt32 {
        case directoryMemory = 1, activeSlot, uploadMemory, canvasMemory
        case temporaryFile, shortWrite, closeFile, readback, rename
        case selectionRecord, readTheme, removeTheme, insufficientStorage

        init?(reply: Data) {
            guard reply.count == 24, reply[7] == 4, MTHClient.word(reply, at: 16) == 0,
                  MTHClient.word(reply, at: 20) == 0x3452_5245 else { return nil }
            self.init(rawValue: MTHClient.word(reply, at: 12))
        }

        var reason: String {
            switch self {
            case .directoryMemory: return "仪表运行内存不足，无法读取槽位目录。"
            case .activeSlot: return "仪表无法读取当前启用的槽位。"
            case .uploadMemory: return "仪表运行内存不足，无法为整份主题分配接收缓冲区。"
            case .canvasMemory: return "仪表运行内存不足，无法创建主题校验画布。"
            case .temporaryFile: return "仪表无法创建临时文件。"
            case .shortWrite: return "仪表未能写完整个主题文件。"
            case .closeFile: return "仪表关闭或同步临时文件失败。"
            case .readback: return "临时文件未通过回读校验。"
            case .rename: return "仪表无法将临时文件保存到目标槽位。"
            case .selectionRecord: return "仪表无法保存当前主题的选择记录。"
            case .readTheme: return "仪表读取主题文件失败。"
            case .removeTheme: return "仪表删除主题文件失败。"
            case .insufficientStorage: return "仪表存储空间不足，本次未写入。请先核对存储空间和已有主题。"
            }
        }
    }

    private static func resourceHint(_ op: Operation, issue: ResourceIssue?) -> String {
        switch op {
        case .list:
            return (issue?.reason ?? "无法读取主题目录，可能是运行内存不足或当前主题读取失败。") + "请先在仪表上核对当前主题。"
        case .begin:
            if issue == .insufficientStorage { return ResourceIssue.insufficientStorage.reason }
            return (issue?.reason ?? "仪表无法准备接收，可能无法读取目录或分配接收内存。") + "请保持驻车，重新开启主题接收。"
        case .commit:
            return (issue?.reason ?? "已传完数据，但仪表未确认保存。校验内存不足或文件读写失败都有可能。") + "请先刷新槽位，避免重复上传。"
        case .select, .delete:
            return (issue?.reason ?? (op == .select ? "主题切换未获确认。" : "删除未获确认。")) + "请先刷新槽位，核对结果。"
        case .rangeGet, .rangeSet: return "仪表未能完成智能续航请求，请重新读取状态。"
        case .fsStat, .fsList: return issue?.reason ?? "仪表无法完成存储操作，请先重新读取存储信息。"
        case .hello, .data: return issue?.reason ?? "仪表未能完成主题请求，请核对接收状态。"
        }
    }

    private struct Reply {
        let slot: Int
        let offset: Int
        let length: Int
        let crc: UInt32
        let body: Data
    }

    var onStage: @Sendable (String) -> Void = { _ in }
    var onUploadPhase: @Sendable (ThemeUploadPhase) -> Void = { _ in }
    // Bound reconciliation using monotonic time. The overrides are also used
    // by offline tests that simulate delayed writes and receiver restarts.
    var commitBudget: TimeInterval = 24
    var pollInterval: TimeInterval = 1
    private var readDeadline: TimeInterval?
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    var onReconnect: @Sendable (Int, Int) -> Void = { _, _ in }
    var verifyReconnect: @Sendable () throws -> Void = { try Task.checkCancellation() }

    var verifyNetwork: (@Sendable (TimeInterval?) throws -> Void)?
    private func revalidate() throws {
        try verifyReconnect()
        try verifyNetwork?(readDeadline)
        try Task.checkCancellation()
    }

    private let open: (MTHTransport, TimeInterval?) throws -> MTHChannel
    private var channel: MTHChannel?
    private var service: Reply?
    private var helloCapability: UInt8 { UInt8(service?.slot ?? 0) }
    private var sequence = UInt32.random(in: 1...UInt32.max)
    private var limit = 0
    private var marketReceiver = false
    private var market2 = false
    private static let maximum = 1_048_576

    init(host: String) {
        open = { try MTHSocket(host: host, transport: $0, connectionBudget: $1) }
    }

    init(open: @escaping (MTHTransport) throws -> MTHChannel) {
        self.open = { mode, _ in try open(mode) }
    }

    private static func word(_ data: Data, at offset: Int) -> UInt32 {
        data[offset..<(offset + 4)].reversed().reduce(UInt32.zero) { $0 << 8 | UInt32($1) }
    }

    private static func string(_ field: Data) -> String? {
        guard let end = field.firstIndex(of: 0) else { return nil }
        return String(data: field[..<end], encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func makePacket(_ op: Operation, slot: Int, offset: Int, length: Int, crc: UInt32, payload: Data) -> Data {
        sequence &+= 1
        var packet = Data("MTH1".utf8)
        packet.append(contentsOf: [1, op.rawValue, UInt8(slot), 0])
        func append(_ value: UInt32) {
            withUnsafeBytes(of: value.littleEndian) { packet.append(contentsOf: $0) }
        }
        append(sequence)
        append(UInt32(offset))
        append(UInt32(length))
        append(crc)
        packet.append(payload)
        return packet
    }

    private func call(_ op: Operation, slot: Int = 0, offset: Int = 0, length: Int = 0,
                      crc: UInt32 = 0, payload: Data = Data()) throws -> Reply {
        try Task.checkCancellation()
        guard let channel else { throw Failure.invalid("尚未连接仪表主题服务。") }
        let packet = makePacket(op, slot: slot, offset: offset, length: length, crc: crc, payload: payload)
        let timeout: TimeInterval
        switch op {
        case .hello: timeout = 1.2
        case .commit, .select, .delete, .rangeSet: timeout = 14
        case .fsStat where slot == 1: timeout = 14
        default: timeout = channel.transport == .udp ? 3.75 : 3
        }
        func traceName() -> String {
            let name = op == .fsStat ? "FS_STAT" : op == .fsList ? "FS_LIST" : String(describing: op).uppercased()
            return op == .data ? "\(name) 字节偏移 \(offset)" : name
        }
        let bytes: Data
        do {
            let budget = readDeadline.map { min(timeout, $0 - now) } ?? timeout
            guard budget > 0 else { throw MTHSocket.Failure.timeout }
            bytes = Data(try channel.exchange(packet, timeout: budget))
            if let readDeadline, now > readDeadline { throw MTHSocket.Failure.timeout }
        } catch is CancellationError { throw CancellationError() }
        catch {
            onStage("\(traceName()) 通信失败，错误码 \((error as NSError).code)")
            guard MTHSocket.canReconnect(after: error) else { throw error }
            throw Failure.link(error)
        }
        try Task.checkCancellation()
        return try decode(bytes, for: packet, op: op, traceName: traceName())
    }

    private func decode(_ bytes: Data, for packet: Data, op: Operation, traceName: @autoclosure () -> String) throws -> Reply {
        guard (24...1200).contains(bytes.count), bytes.prefix(5) == packet.prefix(5),
              bytes[5] == (op.rawValue | 0x80), bytes[8..<12] == packet[8..<12] else {
            throw Failure.invalid("仪表主题应答与请求不符。")
        }
        guard bytes[7] == 0 else {
            if bytes[7] == 4 {
                var issue = ResourceIssue(reply: bytes)
                if issue == .insufficientStorage && op != .begin { issue = nil }
                let detail = issue.map { " ERR4=\($0.rawValue) \($0.reason)" } ?? ""
                onStage("\(traceName()) 被拒绝，status=4\(detail)")
                throw Failure.resource("\(traceName())（状态 4）\(Self.resourceHint(op, issue: issue))")
            }
            onStage("\(traceName()) 被拒绝，status=\(bytes[7])")
            throw Failure.refused(bytes[7])
        }
        return Reply(slot: Int(bytes[6]), offset: Int(Self.word(bytes, at: 12)),
                     length: Int(Self.word(bytes, at: 16)), crc: Self.word(bytes, at: 20),
                     body: Data(bytes.dropFirst(24)))
    }

    private static let chunkSize = 384

    /// Keep the stock MTH1 framing. No cumulative ACK or inferred success.
    private func sendWindow(_ data: Data, slot: Int, start: Int, end: Int,
                            using socket: MTHWindowChannel, didAccept: (Int) -> Void) throws {
        var requests: [Data] = []
        for pos in stride(from: start, to: end, by: Self.chunkSize) {
            let chunk = data.subdata(in: pos..<min(end, pos + Self.chunkSize))
            requests.append(makePacket(.data, slot: slot, offset: pos, length: chunk.count,
                                       crc: NTMFile.crc(chunk), payload: chunk))
        }
        var next = 0
        do {
            try Task.checkCancellation()
            try socket.exchangeWindow(requests, timeout: 3) { raw in
                try Task.checkCancellation()
                guard next < requests.count, raw.count == 24 else {
                    throw Failure.invalid("主题分片应答数量或长度不符。")
                }
                let packet = requests[next]
                let pos = Int(Self.word(packet, at: 12))
                let ack = try decode(Data(raw), for: packet, op: .data, traceName: "DATA 字节偏移 \(pos)")
                guard ack.slot == slot, ack.offset == pos + packet.count - 24 else {
                    throw Failure.invalid("主题分片应答的槽位或偏移量不符。")
                }
                next += 1
                didAccept(ack.offset)
            }
        } catch is CancellationError { throw CancellationError() }
        catch let error as Failure { throw error }
        catch {
            onStage("DATA 连发失败，偏移 \(start)，错误码 \((error as NSError).code)")
            guard MTHSocket.canReconnect(after: error) else { throw error }
            throw Failure.link(error)
        }
        try Task.checkCancellation()
        guard next == requests.count else { throw Failure.invalid("主题分片应答数量不符。") }
    }

    private func close() {
        channel?.close()
        channel = nil
    }

    private func finishSession() {
        close()
        service = nil
    }

    // Bind reconnects to the same authenticated vehicle, Wi-Fi and HELLO
    // identity. Never switch transport because a valid status refused us.
    private func handshake(_ mode: MTHTransport) throws {
        close()
        try Task.checkCancellation()
        if service != nil { try revalidate() }
        if let readDeadline, now >= readDeadline { throw Failure.link(MTHSocket.Failure.timeout) }
        onStage("HELLO \(mode.rawValue) \(MTHSocket.themePort)")
        do { channel = try open(mode, readDeadline.map { $0 - now }) }
        catch is CancellationError { throw CancellationError() }
        catch {
            guard MTHSocket.canReconnect(after: error) else { throw error }
            throw Failure.link(error)
        }
        let hello = try call(.hello)
        guard hello.length == 1 else { throw Failure.invalid("仪表不支持 NTM1 主题。") }
        guard hello.crc == 0x314D544E else {
            throw Failure.invalid("仪表不支持当前八槽主题服务，请核对固件版本。")
        }
        if let first = service {
            guard first.slot == hello.slot, first.offset == hello.offset, first.body == hello.body else {
                throw Failure.invalid("仪表接收服务或主题上限已改变，已停止操作。请重新核对仪表。")
            }
        } else { service = hello }
        market2 = hello.body == Data("MKT2".utf8)
        marketReceiver = market2 || hello.body == Data("MKT1".utf8)
        limit = hello.offset == 0 ? Self.maximum : min(hello.offset, Self.maximum)
    }

    private func connect() throws {
        do { try handshake(.tcp); return }
        catch Failure.link {
            try Task.checkCancellation()
            if service == nil { try revalidate() }
            onStage("TCP 未连通，尝试 UDP 备用通道")
        }
        do { try handshake(.udp) }
        catch Failure.link {
            throw Failure.invalid("未连上仪表的八槽主题服务，请核对热点及固件版本，并在仪表上手动开启接收。")
        }
    }

    func catalog() throws -> MTHCatalog {
        defer { finishSession() }
        try connect()
        return try readCatalog()
    }

    /// RANGE_SET is never retried. Require a fresh GET before the write and
    /// confirm the returned configuration with an independent read afterwards.
    func smartRange(session: VehicleSession, change: SmartRangeChange? = nil) throws -> SmartRangeSnapshot {
        if let change {
            guard change.valid, change.previous.session == session, verifyNetwork != nil else {
                throw Failure.invalid("智能续航设置无效或车辆已变化，请重新读取。")
            }
        }
        defer { finishSession() }
        try connect()
        guard market2 else { throw Failure.invalid("请使用支持智能续航 v2 的 MKT2 仪表固件。") }

        func read() throws -> SmartRangeStatus {
            do {
                let reply = try call(.rangeGet)
                guard reply.length == 32, let status = SmartRangeStatus(payload: reply.body) else {
                    throw Failure.invalid("智能续航状态格式异常，请核对仪表固件版本。")
                }
                return status
            } catch Failure.refused(let code) where code != 2 {
                throw Failure.invalid("仪表拒绝读取智能续航（状态 \(code)），请确认固件支持智能续航 v2。")
            }
        }

        onStage("正在读取智能续航状态…")
        var status = try read()
        if let change {
            let previous = change.previous
            guard previous.capability == helloCapability, previous.limit == limit,
                  previous.status.capacityDah == status.capacityDah, previous.status.seq == status.seq else {
                throw Failure.invalid("仪表或学习记录已变化，未保存。请重新读取后确认。")
            }
            try revalidate()
            onStage("正在保存智能续航设置…")
            var acknowledged = false
            do {
                let reply = try call(.rangeSet, slot: change.reset ? 1 : 0, offset: change.capacityDah)
                guard reply.length == 32, let ack = SmartRangeStatus(payload: reply.body),
                      ack.capacityDah == change.capacityDah,
                      !change.reset || ack.learnedMaturityDkm == 0 else { throw Failure.uncertain }
                acknowledged = true
                onStage("正在回读智能续航设置…")
                try revalidate()
                status = try read()
                guard status.capacityDah == ack.capacityDah, status.seq == ack.seq,
                      !change.reset || status.learnedMaturityDkm == 0 else { throw Failure.uncertain }
            } catch is CancellationError { throw CancellationError() }
            catch Failure.refused(2) where !acknowledged { throw Failure.refused(2) }
            catch Failure.refused(let code) where !acknowledged {
                throw Failure.invalid("仪表拒绝智能续航设置（状态 \(code)），请重新读取。")
            } catch {
                throw Failure.invalid("智能续航保存结果未核实，未重复写入。请重新读取后核对。")
            }
        }
        return SmartRangeSnapshot(status: status, session: session, capability: helloCapability, limit: limit)
    }

    /// Older eight-slot receivers may reject or ignore the optional FS operations.
    /// Keep the successful LIST result even if a storage extension is unavailable.
    func storage(session: VehicleSession?) throws -> MTHCatalog {
        defer { finishSession() }
        try connect()
        var result = try readCatalog()
        result.storageRequested = true
        do {
            var stats = try storageStats(session: session)
            if result.market2 && stats.orphanFiles == 0 &&
                stats.miosFiles == result.slots.count && stats.miosBytes == result.slots.reduce(0, { $0 + $1.size }) {
                do {
                    result.slotFiles = try slotEntries(for: result)
                    stats.entries = result.slotFiles
                } catch is CancellationError { throw CancellationError() }
                catch Failure.resource(let message) { result.storageIssue = message }
                catch { onStage("FS_LIST 未能核对槽位文件，已保留分区统计") }
            } else { try loadEntries(into: &stats) }
            result.storage = stats
        } catch Failure.refused(1) where result.market2 {
            // This extension deliberately omits FS_STAT when the firmware
            // cannot measure actual free space. Don't infer it from slots.
            do {
                if let entries = try slotEntries(for: result) {
                    result.slotFiles = entries
                    onStage("FS_LIST 已核对 \(entries.count) 份槽位文件，剩余容量未知")
                }
            } catch is CancellationError { throw CancellationError() }
            catch Failure.resource(let message) { result.storageIssue = message }
            catch { onStage("FS_LIST 未能核对槽位文件，已保留槽位信息") }
        } catch is CancellationError { throw CancellationError() }
        catch Failure.resource(let message) { result.storageIssue = message }
        catch { onStage("未取得存储统计，已保留槽位信息") }
        return result
    }

    private func slotEntries(for catalog: MTHCatalog) throws -> [ThemeStorage.Entry]? {
        guard let entries = try optionalEntries(slotSequence: catalog.sequence) else { return nil }
        let expected = Dictionary(uniqueKeysWithValues: catalog.slots.map { ("slot\($0.id + 1).ntm", $0.size) })
        guard entries.count == expected.count,
              entries.allSatisfy({ !$0.isDirectory && $0.tag == 0 && expected[$0.name] == $0.size })
        else { throw Failure.inconsistent }
        return entries
    }

    private func storageStats(session: VehicleSession?, cleaning: Bool = false) throws -> ThemeStorage {
        let response = try call(.fsStat, slot: cleaning ? 1 : 0)
        guard response.body.count == response.length,
              let stats = ThemeStorage(payload: response.body, session: session,
                                       reclaimedBytes: cleaning ? response.offset : 0,
                                       reclaimedFiles: cleaning ? response.slot : 0)
        else { throw Failure.invalid("仪表存储统计异常，请重新读取。") }
        return stats
    }

    private func loadEntries(into stats: inout ThemeStorage) throws {
        do { stats.entries = try optionalEntries() }
        catch is CancellationError { throw CancellationError() }
        catch {
            // Preserve valid stats for display, but don't accept a partial or malformed listing as a snapshot.
            stats.invalidateCleanup()
            onStage("主题文件列表不完整，已禁用本次清理")
        }
    }

    // MKT2's read-only /data view exposes exactly eight theme files and two
    // staging names. Never enumerate arbitrary paths or grant cleanup here.
    func diagnostics() throws -> MTHCatalog {
        defer { finishSession() }
        try connect()
        var result = try readCatalog()
        guard result.market2 else { throw Failure.invalid("此仪表未提供只读主题诊断。") }
        guard let entries = try optionalEntries(slotSequence: result.sequence, root: true) else {
            throw Failure.invalid("仪表未提供只读主题目录，请使用「读取存储空间」。")
        }
        let valid = Dictionary(uniqueKeysWithValues: result.slots.map { ("asuka\($0.id + 1).ntm", $0.size) })
        let slots = (1...8).map { "asuka\($0).ntm" }
        let temporary = ["asuka.tmp", "asuka.sel.tmp"]
        for entry in entries {
            guard !entry.isDirectory else { throw Failure.inconsistent }
            if let expected = valid[entry.name] {
                guard entry.tag == 0 && entry.size == expected else { throw Failure.inconsistent }
            } else if slots.contains(entry.name) {
                guard entry.tag == 1 else { throw Failure.inconsistent }
            } else {
                guard temporary.contains(entry.name), (1...2).contains(entry.tag) else { throw Failure.inconsistent }
            }
        }
        guard entries.filter({ $0.tag == 0 }).count == valid.count else { throw Failure.inconsistent }
        result.diagnostics = entries
        onStage("只读核对完成，主题文件 \(entries.count) 项，未更改文件")
        return result
    }

    private func optionalEntries(slotSequence: UInt32? = nil, root: Bool = false) throws -> [ThemeStorage.Entry]? {
        var entries = [ThemeStorage.Entry]()
        var names = Set<String>()
        var index = 0
        do {
            let directory = Data((root ? "/data\0" : "/data/mios\0").utf8)
            for _ in 0..<(root ? 3 : (slotSequence == nil ? 64 : 2)) {
                let page = try call(.fsList, offset: index, length: 4, payload: directory)
                if let slotSequence, page.crc != slotSequence { throw Failure.inconsistent }
                guard page.slot <= 1, page.offset <= 4, page.length == page.offset * 72,
                      page.body.count == page.length, page.offset > 0 || page.slot == 0 else { throw Failure.inconsistent }
                index += page.offset
                for i in 0..<page.offset {
                    let record = page.body.slice(i * 72, (i + 1) * 72)
                    let name = record.dropFirst(8).prefix { $0 != 0 }
                    if slotSequence == nil, name.elementsEqual(".".utf8) || name.elementsEqual("..".utf8) { continue }
                    guard let item = ThemeStorage.Entry(record: record), names.insert(item.name).inserted else {
                        throw Failure.inconsistent
                    }
                    entries.append(item)
                }
                if page.slot == 0 {
                    return entries.sorted {
                        if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
                        return $0.name < $1.name
                    }
                }
            }
        } catch Failure.refused(1) where index == 0 {
            onStage("仪表未提供主题文件列表")
            return nil
        }
        throw Failure.inconsistent
    }

    /// A confirmed cleanup is bound to a specific authenticated connection and
    /// snapshot. Never send a file path or repeat a cleanup on a lost reply.
    func cleanStorage(from expected: MTHCatalog, session: VehicleSession?) throws -> MTHCatalog {
        guard let session, let previous = expected.storage, previous.session == session, previous.canClean else {
            throw Failure.invalid("请在本次认证后重新读取存储空间，再确认清理。")
        }
        defer { finishSession() }
        try connect()
        let current = try readCatalog()
        guard current.sameDirectory(as: expected) else { throw Failure.inconsistent }
        let entries = previous.entries == nil ? nil : try optionalEntries()
        var fresh = try storageStats(session: session)
        fresh.entries = entries
        guard fresh == previous else {
            throw Failure.invalid("仪表存储内容已变化，未清理。请重新读取后确认。")
        }
        try Task.checkCancellation()
        do {
            let cleaned = try storageStats(session: nil, cleaning: true)
            guard cleaned.totalBytes == previous.totalBytes, cleaned.blockSize == previous.blockSize,
                  cleaned.reclaimedFiles <= previous.orphanFiles,
                  cleaned.reclaimedBytes <= previous.orphanBytes else { throw Failure.uncertain }
            var result: MTHCatalog
            do { result = try readCatalog() }
            catch is CancellationError { throw CancellationError() }
            catch { throw Failure.uncertain }
            guard result.sameDirectory(as: expected) else { throw Failure.uncertain }
            var stats = cleaned
            try loadEntries(into: &stats)
            result.storage = stats
            return result
        } catch is CancellationError { throw CancellationError() }
        catch Failure.resource(let message) { throw Failure.resource(message) }
        catch Failure.refused(let status) {
            throw Failure.invalid("仪表拒绝清理请求（状态 \(status)），请重新读取存储空间。")
        } catch {
            throw Failure.invalid("清理结果未核实，请先重新读取存储空间。未重复发送清理请求。")
        }
    }

    private func readCatalog() throws -> MTHCatalog {
        if channel?.transport == .tcp {
            do { return try snapshot(.tcp) }
            catch Failure.link {
                onStage("TCP 目录读取中断，切换 UDP 核对槽位")
                try handshake(.udp)
            }
        }
        for _ in 0..<2 {
            do { return try snapshot(.udp) }
            catch Failure.inconsistent { continue }
            catch Failure.link { continue }
        }
        return try snapshot(.udp)
    }

    private func snapshot(_ transport: MTHTransport) throws -> MTHCatalog {
        let first = try call(.list, length: transport == .udp ? 4 : 0)
        guard first.body.count == first.length else { throw Failure.inconsistent }
        var records = first.body
        if transport == .udp, first.length == 256 {
            let second = try call(.list, offset: 4, length: 4)
            guard second.length == 256, second.body.count == 256,
                  first.crc == second.crc, first.slot == second.slot,
                  first.offset == second.offset else { throw Failure.inconsistent }
            records.append(second.body)
        }
        guard records.count == 512 else { throw Failure.inconsistent }
        var slots: [MTHSlot] = []
        for index in 0..<8 {
            let start = index * 64
            guard records[start] != 0 else { continue }
            let size = Int(Self.word(records, at: start + 4))
            guard (129...Self.maximum).contains(size),
                  let slug = Self.string(records[(start + 12)..<(start + 32)]), !slug.isEmpty else {
                throw Failure.inconsistent
            }
            let title = Self.string(records[(start + 32)..<(start + 64)]) ?? ""
            slots.append(MTHSlot(id: index, slug: slug, title: title.isEmpty ? slug : title,
                                 size: size, crc: Self.word(records, at: start + 8)))
        }
        guard first.slot == 255 || slots.contains(where: { $0.id == first.slot }) else {
            throw Failure.inconsistent
        }
        onStage("LIST 已用 \(slots.count)/8，\(first.slot == 255 ? "内置主题" : "当前槽位 \(first.slot + 1)")")
        return MTHCatalog(slots: slots, active: first.slot, sequence: first.crc,
                          transport: transport, limit: limit, marketReceiver: marketReceiver, market2: market2,
                          helloCapability: helloCapability)
    }

    // 在写入 Flash 后丢失应答时只重新读取目录，决不补发提交、删除或清除接收缓冲区。
    private func verifiedChange(_ perform: () throws -> Void,
                                matches: (MTHCatalog) -> Bool) throws -> MTHCatalog {
        var reconnect = false
        do { try perform() }
        catch Failure.link {
            onStage("操作应答丢失，仅重新读取目录")
            reconnect = true
        }
        let result: MTHCatalog
        do {
            if reconnect { try connect() }
            do { result = try readCatalog() }
            catch Failure.link where !reconnect {
                try connect()
                result = try readCatalog()
            }
        } catch is CancellationError { throw CancellationError() }
        catch Failure.resource(let message) {
            throw Failure.resource("操作结果待核实。\(message) 请先刷新槽位，避免重复操作。")
        } catch { throw Failure.uncertain }
        guard matches(result) else { throw Failure.uncertain }
        return result
    }

    /// A valid but stale snapshot may be visible while flash settles. Every
    /// retry here is read-only, including after a lost SELECT response.
    private func readAfterWrite(stage: String, missingAck: Bool,
                                phase: ThemeUploadPhase = .reconcile,
                                timeoutMessage: String? = nil,
                                matches: (MTHCatalog) throws -> Bool) throws -> MTHCatalog {
        let deadline = now + min(24, max(0.001, commitBudget))
        readDeadline = deadline
        defer { readDeadline = nil }
        var connections = 0
        var reconnect: MTHTransport? = missingAck ? .tcp : nil
        var latestStale: TimeInterval?
        if missingAck { onUploadPhase(phase) }
        while now < deadline {
            try Task.checkCancellation()
            do {
                if let mode = reconnect {
                    guard connections < 3 else { throw Failure.uncertain }
                    connections += 1
                    onStage("\(stage) 只读回查重连 \(connections)/3")
                    try handshake(mode)
                    reconnect = nil
                }
                guard let mode = channel?.transport else { throw Failure.uncertain }
                let result = try snapshot(mode)
                if try matches(result) { return result }
                latestStale = now
            } catch is CancellationError { throw CancellationError() }
            catch Failure.link {
                let failed = reconnect ?? channel?.transport ?? .tcp
                reconnect = failed == .tcp ? .udp : .tcp
                close()
                latestStale = nil
                guard connections < 3 else { throw Failure.uncertain }
                if failed == .tcp { onUploadPhase(phase); continue }
            } catch Failure.resource(let message) {
                throw Failure.resource("操作结果待核实。\(message) 请先刷新槽位，避免重复操作。")
            }
            onUploadPhase(phase)
            let next = min(deadline, now + min(1, max(0.001, pollInterval)))
            while now < next {
                try Task.checkCancellation()
                Thread.sleep(forTimeInterval: max(0, min(0.05, next - now)))
            }
        }
        try Task.checkCancellation()
        if let latestStale, now - latestStale < 2, let timeoutMessage {
            throw Failure.invalid(timeoutMessage)
        }
        throw Failure.uncertain
    }

    private func stagedSelect(_ slot: Int, from catalog: MTHCatalog) throws -> MTHCatalog {
        try revalidate()
        let expected = catalog.slots.first { $0.id == slot }
        guard catalog.market2, slot == 255 || expected != nil else { throw Failure.inconsistent }
        var missingAck = false
        do {
            // MKT2 accepts the sequence guard even when returning to built-in.
            let reply = try call(.select, slot: slot, offset: Int(catalog.sequence),
                                 length: 1, crc: expected?.crc ?? 0)
            guard reply.slot == slot else { throw Failure.inconsistent }
        } catch Failure.link {
            missingAck = true
            onStage("SELECT 应答丢失，仅重新读取目录")
        }
        let result = try readAfterWrite(stage: "SELECT", missingAck: missingAck,
                                        phase: slot == 255 ? .prepare : .activate) { updated in
            guard updated.slots == catalog.slots else { throw Failure.inconsistent }
            if updated.active == catalog.active, updated.sequence == catalog.sequence { return false }
            guard updated.active == slot, updated.sequence == catalog.sequence &+ 1 else {
                throw Failure.inconsistent
            }
            return true
        }
        onStage(slot == 255 ? "已核实切回内置，保留原有槽位" : "已核实槽位 \(slot + 1) 已启用")
        return result
    }

    func select(_ slot: Int, from catalog: MTHCatalog) throws -> MTHCatalog {
        try change(.select, slot: slot, from: catalog)
    }

    func delete(_ slot: Int, from catalog: MTHCatalog) throws -> MTHCatalog {
        try change(.delete, slot: slot, from: catalog)
    }

    private func change(_ op: Operation, slot: Int, from catalog: MTHCatalog) throws -> MTHCatalog {
        let builtin = slot == 255 && op == .select
        let item = catalog.slots.first { $0.id == slot }
        guard builtin || ((0..<8).contains(slot) && item != nil) else {
            throw Failure.invalid("请选择有效的主题槽位。")
        }
        guard op != .delete || catalog.active != slot else {
            throw Failure.invalid("请先切换到其他主题，再删除此槽位。")
        }
        defer { finishSession() }
        try connect()
        let current = try readCatalog()
        guard current.sameDirectory(as: catalog) else { throw Failure.inconsistent }
        return try verifiedChange({
            let reply = try call(op, slot: slot, offset: builtin ? 0 : Int(current.sequence),
                                 length: builtin ? 0 : 1, crc: item?.crc ?? 0)
            if op == .select, reply.slot != slot { throw Failure.inconsistent }
        }, matches: { updated in
            let actual = updated.slots.first { $0.id == slot }
            return op == .delete ? actual == nil : updated.active == slot && actual == item
        })
    }

    func upload(_ file: NTMFile, activate: Bool, staged: Bool = false,
                journal: ThemeUploadJournal? = nil,
                progress: @escaping @Sendable (Int, Int) -> Void) throws -> MTHCatalog {
        let requiresMarket2 = file.requiresMarket2
        let total = file.data.count
        guard let slug = Self.string(file.data[28..<48]), !slug.isEmpty else {
            throw Failure.invalid("主题包缺少有效的主题标识。")
        }
        let allowed = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_-.".utf8
        guard !slug.hasPrefix("."), !slug.hasSuffix("."), !slug.contains(".."), slug.utf8.allSatisfy(allowed.contains), file.data[47] == 0, file.data[79] == 0,
              Data(slug.utf8) == file.data[28..<48].prefix(while: { $0 != 0 }) else {
            throw Failure.invalid("此主题标识或标题不符合本地仪表格式。")
        }
        var label = Data(slug.utf8)
        label.append(Data(count: 20 - label.count))
        defer { finishSession() }
        try connect()
        let legacyReason = file.manual8Incompatibility
        func checkSize() throws {
            // Check again on each reconnect, before BEGIN or a resumed DATA.
            if requiresMarket2 && !market2 { throw Failure.invalid(NTMFile.market2Reason) }
            if !marketReceiver {
                if let reason = legacyReason { throw Failure.invalid("当前八槽仪表不支持此主题。"+reason+" 未发送主题。") }
                if slug.contains(".") { throw Failure.invalid("此主题标识需要商店兼容仪表。") }
            }
            guard total <= limit else { throw Failure.invalid("主题大小超过仪表上限 \(limit) 字节。") }
        }
        try checkSize()
        let digest = sha256Hex(file.data)
        let slugDigest = sha256Hex(Data(slug.utf8))
        let pending = journal?.load()
        if let pending, pending.fileDigest != digest {
            throw Failure.invalid("有另一项上传待核对。请先核对上次上传，或清除本机记录后再上传新主题。")
        }
        if staged && (!activate || !market2) {
            throw Failure.invalid("分步启用需要 MKT2 八槽仪表。请关闭分步启用后重试。")
        }
        var before: MTHCatalog?
        if staged || pending != nil {
            let current = try readCatalog()
            if let pending {
                guard pending.size == total, pending.slugDigest == slugDigest, pending.crc == file.sum,
                      pending.sameService(as: current) else {
                    throw Failure.invalid("上次记录与当前仪表或主题不一致，未发送主题。请重新核对。")
                }
            }
            if let pending, pending.saved(in: current) {
                onStage("已核对上次任务的槽位与 CRC，未重复传输")
                journal?.clear()
                if activate, current.active != pending.slot {
                    throw MTHSavedInactive(catalog: current, slot: pending.slot)
                }
                progress(total, total)
                return current
            }
            if pending?.awaitingSave == true {
                throw Failure.invalid("上次提交尚未核实。请先刷新主题槽位，确认未保存后再清除本机记录并重新上传。")
            }
            if let pending, current.slots.contains(where: { $0.id == pending.slot }) {
                throw Failure.invalid("上次传输没有完成，原接收槽位已被占用。请核对后清除本机记录。")
            }
            guard current.slots.count < 8 else { throw Failure.refused(3) }
            if staged && current.active != 255 {
                onUploadPhase(.prepare)
                before = try stagedSelect(255, from: current)
            } else { before = current }
            try revalidate()
        }
        guard var transport = channel?.transport else { throw Failure.invalid("尚未连接仪表主题服务。") }
        let recoveryLimit = 6
        var links = 0, restarts = 0, fullRetries = 0
        var slot = 0, offset = 0, chunkRetries = 0
        var displayed = -1
        func checkpoint(saving: Bool) {
            journal?.save(.init(fileDigest: digest, slugDigest: slugDigest, size: total, crc: file.sum,
                                slot: slot, confirmed: offset, awaitingSave: saving,
                                receiverLimit: limit, marketReceiver: marketReceiver, market2: market2,
                                helloCapability: helloCapability))
        }
        func report() {
            let percent = min(99, offset * 100 / total)
            if percent != displayed {
                if displayed < 0 || displayed / 10 != percent / 10 { checkpoint(saving: false) }
                displayed = percent
                progress(min(offset, total - 1), total)
            }
        }
        func begin(resumingThrough end: Int? = nil) throws {
            let reply = try call(.begin, slot: activate && !staged ? 1 : 0, length: total, crc: file.sum, payload: label)
            if let pending, reply.offset > 0, pending.slot != reply.slot {
                throw Failure.invalid("仪表断点不属于上次记录的主题槽位，已停止续传。")
            }
            guard before?.slots.contains(where: { $0.id == reply.slot }) != true else {
                throw Failure.inconsistent
            }
            guard (0..<8).contains(reply.slot), reply.offset <= total else {
                throw Failure.invalid("仪表分配的主题槽位或断点异常。")
            }
            // Only boundaries of DATA frames from the last flight are valid on reconnect.
            // The file's last short frame is the sole exception to the 384-byte stride.
            if let end, reply.slot != slot || reply.offset < offset || reply.offset > end ||
                (reply.offset != end && (reply.offset - offset) % Self.chunkSize != 0) {
                onStage("BEGIN 断点变化，原槽 \(slot + 1) 已确认 \(offset)，回复槽 \(reply.slot + 1) 偏移 \(reply.offset)")
                throw Failure.invalid("接收槽位或断点已改变，已停止续传。请重新核对仪表和主题槽位。")
            }
            slot = reply.slot
            offset = reply.offset
            onStage("BEGIN 槽位 \(slot + 1)，断点 \(offset)/\(total)，每片 384 字节")
            if end == nil { chunkRetries = 0 }
            report()
        }
        func recover(through end: Int) throws {
            // HELLO 和 BEGIN 自身也可能丢应答，和 DATA 共用一次上传的重连上限。
            var failed = 0
            while links < recoveryLimit {
                try Task.checkCancellation()
                links += 1
                onStage("DATA 重连 \(links)/\(recoveryLimit)，已确认 \(offset)/\(total)")
                onReconnect(links, recoveryLimit)
                if failed > 0 {
                    for _ in 0..<(min(failed, 4) * 5) {
                        try Task.checkCancellation()
                        Thread.sleep(forTimeInterval: 0.05)
                    }
                }
                do {
                    // Prefer TCP, with UDP as a backup after a failed TCP
                    // handshake or repeated loss. Keep six shared attempts.
                    let mode: MTHTransport = transport == .tcp && links % 2 == 1 ? .tcp : .udp
                    try handshake(mode)
                    try checkSize()
                    try begin(resumingThrough: end)
                    transport = mode
                    onStage("已核对 \(mode.rawValue) 断点，继续上传 \(offset)/\(total)")
                    onReconnect(0, recoveryLimit)
                    return
                } catch Failure.link {
                    failed += 1
                    close()
                    onStage("重连 \(links)/\(recoveryLimit) 未取得有效断点")
                }
            }
            try Task.checkCancellation()
            onStage("DATA 已达重连上限，已确认 \(offset)/\(total)，未提交")
            throw Failure.invalid("主题上传中断，已确认 \(offset)/\(total) 字节，已重连 \(links) 次。请保持仪表接收页打开，核对热点后选择同一文件重试。")
        }
        // A1 receivers process multiple DATA frames per tick. Grow the TCP
        // window only after clean replies. Never retry an explicit batch NACK.
        var window = 4, cleanWindows = 0
        func windowChannel() -> MTHWindowChannel? {
            guard market2, helloCapability == 0xA1, transport == .tcp else { return nil }
            return channel as? MTHWindowChannel
        }
        func backOff() {
            cleanWindows = 0
            window = window > 4 ? window / 2 : 1
        }
        while true {
            try begin()
            let started = now, initial = offset
            var previousWindow = 0, lastBucket = offset * 4 / total
            onStage("DATA \(transport.rawValue) " + (windowChannel() != nil ? "自适应连发，逐片确认" : "逐片发送"))
            while offset < total {
                try Task.checkCancellation()
                let link = windowChannel()
                let count = link == nil ? 1 : window
                if previousWindow != count {
                    onStage("DATA \(transport.rawValue) 每批最多 \(count) 片")
                    previousWindow = count
                }
                let end = min(offset + Self.chunkSize * count, total)
                let sentAt = now
                let isBatch = end - offset > Self.chunkSize
                do {
                    if let link, isBatch {
                        try sendWindow(file.data, slot: slot, start: offset, end: end, using: link) { offset = $0 }
                    } else {
                        let chunk = file.data.subdata(in: offset..<end)
                        let ack = try call(.data, slot: slot, offset: offset, length: chunk.count,
                                           crc: NTMFile.crc(chunk), payload: chunk)
                        guard ack.slot == slot, ack.offset == end else {
                            throw Failure.invalid("主题分片应答的槽位或偏移量不符。")
                        }
                    }
                    try Task.checkCancellation()
                    offset = end
                    chunkRetries = 0
                    report()
                    if link != nil {
                        let elapsed = now - sentAt
                        if elapsed > 1.5 && window > 4 {
                            backOff()
                        } else if elapsed < 1 {
                            cleanWindows += 1
                            if cleanWindows >= (window == 1 ? 8 : 2) {
                                window = min(16, max(4, window * 2))
                                cleanWindows = 0
                            }
                        } else { cleanWindows = 0 }
                    }
                    if offset * 4 / total > lastBucket {
                        lastBucket = offset * 4 / total
                        let seconds = max(0.001, now - started)
                        let rate = Double(offset - initial) / seconds / 1024
                        onStage(String(format: "DATA 已确认 %d/%d 字节，%.1f 秒，平均 %.1f KiB/s", offset, total, seconds, rate))
                    }
                } catch Failure.refused(5) where !isBatch && chunkRetries < 5 {
                    chunkRetries += 1
                } catch Failure.refused(1) where !isBatch && restarts < 2 {
                    backOff()
                    restarts += 1
                    do { try begin(resumingThrough: end) }
                    catch Failure.link { try recover(through: end) }
                } catch Failure.link {
                    backOff()
                    try recover(through: end)
                }
            }
            if staged { try revalidate() }
            onUploadPhase(.save)
            checkpoint(saving: true)
            onStage("COMMIT 提交到槽位 \(slot + 1)，已传完 \(total) 字节")
            var missingAck = false
            do {
                let reply = try call(.commit, slot: slot, crc: file.sum)
                guard reply.offset == slot else { throw Failure.uncertain }
            } catch Failure.link {
                missingAck = true
                onStage("COMMIT 应答丢失，仅重新读取目录")
            } catch Failure.refused(6) where !marketReceiver && file.usesNeedleSmoothing {
                journal?.clear()
                throw Failure.invalid("仪表在提交时拒绝此主题（状态 6）。主表含平滑指针指令，早期八槽版不支持，请改用兼容主题。")
            } catch Failure.refused(5) where fullRetries < 2 {
                fullRetries += 1
                displayed = -1
                continue
            } catch Failure.refused(let status) {
                journal?.clear()
                throw Failure.refused(status)
            }
            let timeout = "回查期限内未在槽位 \(slot + 1) 发现新主题。未重复提交，请先刷新核对。"
            var result = try readAfterWrite(stage: "COMMIT", missingAck: missingAck,
                                            timeoutMessage: timeout) { updated in
                guard let item = updated.slots.first(where: { $0.id == slot }) else { return false }
                guard item.size == total, item.crc == file.sum, item.slug == slug else {
                    throw Failure.invalid("槽位 \(slot + 1) 内容与本次上传不符。已停止操作，请刷新核对。")
                }
                return true
            }
            if staged && result.active != slot {
                guard let before, result.active == 255, result.sequence == before.sequence &+ 1,
                      result.slots.filter({ $0.id != slot }) == before.slots else {
                    throw MTHSavedInactive(catalog: result, slot: slot)
                }
                onUploadPhase(.activate)
                do { result = try stagedSelect(slot, from: result) }
                catch is CancellationError { throw CancellationError() }
                catch {
                    throw Failure.invalid("主题已核实保存到槽位 \(slot + 1)。启用结果待核实，请刷新槽位，无需重复上传。\n" + error.localizedDescription)
                }
            }
            journal?.clear()
            if activate, result.active != slot {
                onStage("已核实槽位 \(slot + 1) 的内容，未启用")
                throw MTHSavedInactive(catalog: result, slot: slot)
            }
            onStage("已回读槽位 \(slot + 1) 并核对长度和 CRC")
            progress(total, total)
            return result
        }
    }
}
