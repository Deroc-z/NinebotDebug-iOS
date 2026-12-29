import XCTest
@testable import NinebotDebug

private final class RangeReceiver: MTHChannel {
    let transport = MTHTransport.tcp
    var marker = "MKT2"
    var requests = [Data]()
    var ops: [UInt8] { requests.map { $0[5] } }
    var mutate: ((UInt8, inout Data) throws -> Void)?
    var payload = Data([
        0x68, 1, 2, 0x22, 0xe8, 3, 0x54, 1, 0x40, 6, 0x34, 2, 0xf5, 1, 0x66, 2,
        0x75, 3, 0xf8, 0xff, 0x78, 0x56, 0x34, 0x12, 0xb0, 0x1d, 18, 75, 0xfe, 0xff, 0xff, 0xff
    ])

    func client() -> MTHClient {
        let client = MTHClient { _ in self }
        client.verifyNetwork = { _ in }
        return client
    }

    func close() {}

    func exchange(_ request: Data, timeout: TimeInterval) throws -> Data {
        requests.append(request)
        let op = request[5]
        XCTAssertEqual(request.count, 24)
        XCTAssertEqual(request.suffix(8), Data(count: 8))
        var reply = request
        reply[5] |= 0x80
        if op == 1 {
            reply[6] = 0xa1
            reply.replaceSubrange(12..<24, with: Data.le32(1_048_576) + Data.le32(1) + Data.le32(0x314d544e))
            reply.append(Data(marker.utf8))
        } else {
            if op == 65 {
                XCTAssertEqual(timeout, 14)
                payload.replaceSubrange(0..<2, with: request[12..<14])
                payload[2] = payload.u16le(0) == 0 ? 0 : 1
                if request[6] == 1 { payload.replaceSubrange(16..<18, with: [0, 0]) }
                payload.replaceSubrange(28..<32, with: Data.le32(payload.u32le(28) &+ 1))
            } else {
                XCTAssertEqual(op, 64)
                XCTAssertEqual(request[6], 0)
                XCTAssertEqual(request.u32le(12), 0)
            }
            reply[16] = 32
            reply.append(payload)
        }
        try mutate?(op, &reply)
        return reply
    }
}

final class ThemeSmartRangeTests: XCTestCase {
    private let session = VehicleSession(deviceID: UUID(), serial: "test", generation: UUID())

    func testExactDecimalCapacityAndResponseLayout() throws {
        for (text, expected) in [("10", 100), ("10.1", 101), (" 36,7 ", 367), ("250.0", 2500)] {
            XCTAssertEqual(SmartRangeStatus.capacity(from: text), expected)
        }
        for text in ["", "0", "-1", "9.9", "250.1", "10.00", "10.", "10.1.1", "1e2", "NaN", "99999999999999999999999"] {
            XCTAssertNil(SmartRangeStatus.capacity(from: text))
        }
        let receiver = RangeReceiver()
        let value = try receiver.client().smartRange(session: session).status
        XCTAssertEqual(receiver.ops, [1, 64])
        XCTAssertEqual(value.capacityDah, 360)
        XCTAssertEqual(value.state, .active)
        XCTAssertTrue(value.usesSOC)
        XCTAssertFalse(value.isLiveCurrOk)
        XCTAssertNil(value.liveVoltCv)
        XCTAssertEqual(value.qEff01mAh, 1000)
        XCTAssertEqual(value.cEffDah, 340)
        XCTAssertEqual(value.fullRangeDkm, 1600)
        XCTAssertEqual(value.dispRangeDkm, 564)
        XCTAssertEqual(value.targetRangeDkm, 501)
        XCTAssertEqual(value.stockRangeDkm, 614)
        XCTAssertEqual(value.learnedMaturityDkm, 885)
        XCTAssertEqual(value.ambientTempC, -8)
        XCTAssertEqual(value.lifetimeKm, 0x12345678)
        XCTAssertEqual(value.reservePctX4, 18)
        XCTAssertEqual(value.coldWeightPct, 75)
        XCTAssertEqual(value.seq, 0xffff_fffe)
        receiver.payload[3] = 0x1d
        let proxy = try XCTUnwrap(SmartRangeStatus(payload: receiver.payload))
        XCTAssertTrue(proxy.isProxyPv && proxy.isLiveCurrOk && proxy.isCharging)
        XCTAssertFalse(proxy.usesSOC)
        XCTAssertNil(proxy.ambientTempC)
        XCTAssertEqual(proxy.liveVoltCv, 7600)
        receiver.payload[3] = 2
        receiver.payload[19] = 0x80
        XCTAssertNil(SmartRangeStatus(payload: receiver.payload)?.ambientTempC)
    }

    func testSetResetAndDisableUseOnlyOneWriteThenReadBack() throws {
        let receiver = RangeReceiver()
        let client = receiver.client()
        var prior = try client.smartRange(session: session)
        for (capacity, reset) in [(100, false), (2500, true), (2500, true), (0, false)] {
            receiver.requests.removeAll()
            let change = SmartRangeChange(previous: prior, capacityDah: capacity, reset: reset)
            prior = try client.smartRange(session: session, change: change)
            XCTAssertEqual(receiver.ops, [1, 64, 65, 64])
            XCTAssertEqual(receiver.requests[2][6], reset ? 1 : 0)
            XCTAssertEqual(receiver.requests[2].u32le(12), UInt32(capacity))
            XCTAssertEqual(prior.status.capacityDah, capacity)
            XCTAssertEqual(prior.status.state, capacity > 0 ? .learning : .disabled)
            if reset { XCTAssertEqual(prior.status.learnedMaturityDkm, 0) }
        }
    }

    func testMalformedUnavailableOrStaleDataNeverPermitsSet() throws {
        for failure in ["marker", "short", "extra", "length", "state", "capacity", "weight", "rejected",
                        "park", "requestID", "sequence", "session", "network", "invalid"] {
            let receiver = RangeReceiver()
            let client = receiver.client()
            let previous = try client.smartRange(session: session)
            receiver.requests.removeAll()
            if failure == "marker" { receiver.marker = "MKT1" }
            if failure == "network" { client.verifyNetwork = { _ in throw URLError(.cancelled) } }
            receiver.mutate = { op, bytes in
                guard op == 64 else { return }
                switch failure {
                case "short": bytes.removeLast()
                case "extra": bytes.append(0)
                case "length": bytes[16] = 31
                case "state": bytes[26] = 3
                case "capacity": bytes[25] = 0xff
                case "weight": bytes[51] = 101
                case "rejected": bytes[7] = 1
                case "park": bytes[7] = 2
                case "requestID": bytes[10] ^= 1
                case "sequence": bytes[52] ^= 1
                default: break
                }
            }
            let current = failure == "session"
                ? VehicleSession(deviceID: session.deviceID, serial: session.serial, generation: UUID()) : session
            let change = SmartRangeChange(previous: previous, capacityDah: failure == "invalid" ? 99 : 367, reset: false)
            XCTAssertThrowsError(try client.smartRange(session: current, change: change), failure) { error in
                if failure == "park" { XCTAssertTrue(error.localizedDescription.contains("P 挡")) }
            }
            XCTAssertFalse(receiver.ops.contains(65), failure)
        }
    }

    func testUnconfirmedSetIsNeverRepeatedOrReportedAsSuccess() throws {
        for failure in ["rejected", "lost", "ack", "reset", "readback", "readbackPark"] {
            let receiver = RangeReceiver()
            let client = receiver.client()
            let previous = try client.smartRange(session: session)
            let change = SmartRangeChange(previous: previous, capacityDah: 423, reset: true)
            receiver.mutate = { [unowned receiver] op, bytes in
                if op == 65 {
                    switch failure {
                    case "rejected": bytes[7] = 2
                    case "lost": throw MTHSocket.Failure.timeout
                    case "ack": bytes[24] ^= 1
                    case "reset": bytes[40] = 1
                    default: break
                    }
                } else if op == 64 && receiver.ops.contains(65) {
                    if failure == "readback" { bytes[52] ^= 1 }
                    if failure == "readbackPark" { bytes[7] = 2 }
                }
            }
            XCTAssertThrowsError(try client.smartRange(session: session, change: change)) { error in
                if failure == "readbackPark" { XCTAssertTrue(error.localizedDescription.contains("未核实")) }
            }
            XCTAssertEqual(receiver.ops.filter { $0 == 65 }.count, 1)
        }
    }
}

extension ThemeSmartRangeTests {
    @MainActor
    private func model(_ link: UpgradeHotspotStub) -> AppModel {
        let model = AppModel(upgradeNetwork: link.network)
        let identity = VehicleIdentity(savedKey: false, authParameter: [], serialBytes: Data(session.serial.utf8),
                                       serial: session.serial)
        model.connectedDeviceID = session.deviceID
        model.connectionGeneration = session.generation
        model.connected = true
        model.identity = identity
        model.authenticated = true
        model.selfTestOK = true
        return model
    }

    @MainActor
    func testReadsNeedAuthenticationButNeverPromptOrCheckBattery() async throws {
        let link = UpgradeHotspotStub()
        let model = model(link)
        let receiver = RangeReceiver()
        for authorized in [false, true] {
            model.authenticated = authorized
            do {
                let result = try await model.runReceiverAction(.range(nil), session: session,
                    makeClient: { _ in receiver.client() }, readBattery: { _, _ in XCTFail("只读"); return nil })
                guard case .range(let current) = result else { return XCTFail("未返回续航状态") }
                XCTAssertEqual(current.session, session)
                XCTAssertTrue(authorized)
                XCTAssertEqual(receiver.ops, [1, 64])
            } catch {
                XCTAssertFalse(authorized)
                XCTAssertTrue(receiver.ops.isEmpty)
            }
            XCTAssertNil(model.confirm)
            XCTAssertFalse(model.extraBusy)
        }
    }

    @MainActor
    func testSetChecksConfirmationConnectionAndBatteryBeforeSending() async throws {
        for scenario in ["cancel", "disconnect", "background", "hotspot", "low", "unknown", "overrideUnknown",
                         "readError", "overrideInvalid", "overrideLow", "ok", "manual"] {
            let link = UpgradeHotspotStub()
            let model = model(link)
            let receiver = RangeReceiver()
            let prior = try receiver.client().smartRange(session: session)
            receiver.requests.removeAll()
            let change = SmartRangeChange(previous: prior, capacityDah: 429, reset: true)
            let override = scenario.hasPrefix("override")
            if override {
                model.requestBatteryProtection(false)
                let prompt = try XCTUnwrap(model.confirm)
                model.confirm = nil
                prompt.onConfirm()
                XCTAssertEqual(model.batteryProtection, .disabled)
            }
            let manual = scenario == "manual" ? ManualTftHotspot(info: link.info, verification: .userConfirmedSSID) : nil
            if scenario == "hotspot" { link.verifyError = .differentNetwork }
            let task = Task {
                try await model.runReceiverAction(.range(change), session: session, manual: manual,
                    makeClient: { _ in receiver.client() }, readBattery: { _, current in
                        XCTAssertEqual(current, self.session)
                        if scenario == "readError" { throw URLError(.timedOut) }
                        if scenario == "overrideInvalid" { return 101 }
                        if scenario == "unknown" || scenario == "overrideUnknown" { return nil }
                        return (scenario == "low" || scenario == "overrideLow") ? 10 : 11
                    })
            }
            let prompt = try await waitForHotspotPrompt(model, title: change.label)
            XCTAssertTrue(prompt.message.contains("42.9 Ah"))
            XCTAssertTrue(prompt.message.contains("P 挡"))
            XCTAssertTrue(prompt.message.contains("清空"))
            XCTAssertEqual(prompt.message.contains("保护已关闭"), override)
            XCTAssertFalse(prompt.message.contains(link.info.passphrase))
            XCTAssertEqual(link.events, manual == nil ? ["read", "join"] : ["manual"])
            XCTAssertTrue(receiver.requests.isEmpty)
            switch scenario {
            case "cancel": prompt.onCancel?()
            case "disconnect": model.client.onDisconnected?(session.deviceID, "disconnect")
            case "background": task.cancel()
            default: prompt.onConfirm()
            }
            let succeeds = ["ok", "overrideLow", "manual"].contains(scenario)
            do {
                let result = try await task.value
                guard case .range(let current) = result else { return XCTFail("未回读状态") }
                XCTAssertTrue(succeeds, scenario)
                XCTAssertEqual(current.status.capacityDah, 429)
                XCTAssertEqual(receiver.ops, [1, 64, 65, 64])
                XCTAssertEqual(link.events.filter { $0 == "verify" }.count, 3)
            } catch {
                XCTAssertFalse(succeeds, "\(scenario) \(error.localizedDescription)")
                XCTAssertTrue(receiver.requests.isEmpty)
            }
            XCTAssertNil(model.confirm)
            XCTAssertFalse(model.extraBusy)
        }
    }
}
