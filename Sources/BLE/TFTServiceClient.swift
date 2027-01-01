import Foundation
import Combine
import CoreBluetooth
import UIKit

/// A single NBW1 write needs both its ATT completion and its own NBR1 notification.
/// Neither receipt may finish the next exchange, regardless of callback order.
struct TFTReceipt {
    private let header: Data
    private let length: Int
    private var acknowledged = false
    private var payload: Data?

    init(request: Data, expectedIndex: UInt8, length: Int) throws {
        guard request.count >= 11, request.count <= 139,
              request.starts(with: "NBW1".utf8), Int(request[request.startIndex + 10]) == request.count - 11,
              (-1...128).contains(length) else {
            throw BLEError.message("TFT 请求帧或预期回执长度无效。")
        }
        self.length = max(0, length)
        var prefix = Data("NBR1".utf8)
        prefix.append(contentsOf: request.dropFirst(4).prefix(5))  // session token and command
        prefix.append(expectedIndex)
        prefix.append(UInt8(self.length))
        header = prefix
    }

    mutating func accept(_ frame: Data) {
        guard payload == nil, frame.count == 11 + length, frame.starts(with: header) else { return }
        payload = Data(frame.dropFirst(11))
    }

    // A matching short DBG1 status in place of the live snapshot means
    // the display has left debug mode. Never pass it off as a snapshot.
    func isDebugExit(_ frame: Data) -> Bool {
        payload == nil && length == 44 && header[8] == 0x90 && header[9] == 1 &&
            frame.count == 17 && frame.starts(with: header.prefix(10)) &&
            frame.dropFirst(10).starts(with: [6] + "DBG1".utf8)
    }

    mutating func confirmWrite() { acknowledged = true }

    var result: Data? { acknowledged ? payload : nil }
}

@MainActor
final class TFTServiceClient: NSObject, ObservableObject {
    struct Device: Identifiable {
        let id: UUID
        let name: String
        let rssi: Int
    }

    @Published private(set) var devices: [Device] = []
    @Published private(set) var connectedID: UUID?
    @Published private(set) var scanning = false
    @Published private(set) var status = "请在仪表开启相应功能，再扫描 TFT。"

    private static let serviceID = CBUUID(string: "0F8E808D-AE2D-4C13-B5E2-D5D24070D021")
    private static let writeID = CBUUID(string: "0F8E808D-AE2D-4C13-B5E2-D5D24070D022")
    private static let notifyID = CBUUID(string: "0F8E808D-AE2D-4C13-B5E2-D5D24070D023")

    private enum Phase { case idle, starting, scanning, listed, connecting, services, characteristics, subscribing, ready }
    private var phase = Phase.idle
    private var central: CBCentralManager?
    private var candidates: [UUID: CBPeripheral] = [:]
    private var peer: CBPeripheral?
    private var write: CBCharacteristic?
    private var notify: CBCharacteristic?
    private var timeout: Task<Void, Never>?
    private var generation: UInt64 = 0
    private var firstWrite = true

    private struct Pending {
        let id: UUID
        var receipt: TFTReceipt
        let continuation: CheckedContinuation<Data, Error>
    }
    private var pending: Pending?

    override init() {
        super.init()
        // Pairing can temporarily make the app inactive. Only a real background
        // transition ends the session and requires another explicit connection.
        NotificationCenter.default.addObserver(self, selector: #selector(backgrounded),
                                               name: UIApplication.didEnterBackgroundNotification, object: nil)
    }

    @objc private func backgrounded() {
        if phase != .idle { end("已进入后台，TFT 连接已停止。请回到前台重新扫描。") }
    }

    func scan() {
        guard phase == .idle || phase == .listed else { return }
        guard UIApplication.shared.applicationState != .background else { backgrounded(); return }
        end("正在准备蓝牙…")
        phase = .starting
        scanning = true
        // A fresh manager for every discovery generation isolates callbacks
        // from a cancelled session, even if the user picks the same device.
        central = CBCentralManager(delegate: self, queue: .main)
        deadline(25) { $0.end("蓝牙启动超时，请检查蓝牙权限后重试。") }
    }

    func connect(_ device: Device) {
        guard phase == .listed || phase == .scanning, let central, central.state == .poweredOn,
              let peripheral = candidates[device.id] else { return }
        guard UIApplication.shared.applicationState != .background else { backgrounded(); return }
        central.stopScan()
        phase = .connecting
        scanning = false
        peer = peripheral
        peripheral.delegate = self
        status = "正在连接 TFT…"
        central.connect(peripheral, options: nil)
        deadline(12) { $0.end("连接 TFT 超时，请重新扫描。") }
    }

    func disconnect() { end("TFT 已断开。") }

    func exchange(_ request: Data, expectedIndex: UInt8, length: Int) async throws -> Data {
        try Task.checkCancellation()
        guard phase == .ready, let peer, peer.state == .connected, let write, notify?.isNotifying == true,
              UIApplication.shared.applicationState != .background else {
            throw BLEError.message("请先在前台连接 TFT。")
        }
        guard pending == nil else { throw BLEError.message("上一条 TFT 指令尚未完成。") }
        let receipt = try TFTReceipt(request: request, expectedIndex: expectedIndex, length: length)
        // The dedicated service carries one complete packet per ATT value.
        // A long write does not imply the peer can send a matching notification.
        let capacity = peer.maximumWriteValueLength(for: .withoutResponse)
        let required = request[request.startIndex + 8] == 0x90 ? 55 : 139
        guard request.count <= peer.maximumWriteValueLength(for: .withResponse),
              capacity >= required, capacity >= max(request.count, 11 + max(0, length)) else {
            throw BLEError.message("当前蓝牙分包长度不足，请重新连接 TFT。")
        }
        let id = UUID()
        return try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                pending = Pending(id: id, receipt: receipt, continuation: continuation)
                // iOS handles encrypted characteristics and system pairing.
                deadline(firstWrite ? 25 : 6) { $0.end("等待 TFT 蓝牙写入确认超时，请检查系统配对并重连。") }
                peer.writeValue(request, for: write, type: .withResponse)
            }
        }, onCancel: { [weak self] in
            Task { @MainActor in
                guard let self, self.pending?.id == id else { return }
                self.end("已取消 TFT 操作，请重新连接。", error: CancellationError())
            }
        })
    }

    private func finishIfReady() {
        guard let response = pending?.receipt.result, let current = pending else { return }
        timeout?.cancel()
        timeout = nil
        pending = nil
        current.continuation.resume(returning: response)
    }

    private func deadline(_ seconds: UInt64, _ action: @escaping @MainActor (TFTServiceClient) -> Void) {
        timeout?.cancel()
        let tag = generation
        timeout = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: seconds * 1_000_000_000) } catch { return }
            guard let self, !Task.isCancelled, self.generation == tag else { return }
            action(self)
        }
    }

    private func end(_ message: String, error: Error? = nil) {
        generation &+= 1
        timeout?.cancel()
        timeout = nil
        let current = pending
        pending = nil
        let previous = peer
        previous?.delegate = nil
        peer = nil
        write = nil
        notify = nil
        firstWrite = true
        central?.delegate = nil
        if let central, central.state == .poweredOn {
            if central.isScanning { central.stopScan() }
            if let previous, previous.state != .disconnected { central.cancelPeripheralConnection(previous) }
        }
        central = nil
        candidates.removeAll()
        devices = []
        scanning = false
        connectedID = nil
        phase = .idle
        status = message
        current?.continuation.resume(throwing: error ?? BLEError.message(message))
    }
}

extension TFTServiceClient: @preconcurrency CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central === self.central else { return }
        switch central.state {
        case .poweredOn:
            guard phase == .starting else { return }
            phase = .scanning
            status = "正在扫描支持专用蓝牙服务的 TFT…"
            central.scanForPeripherals(withServices: [Self.serviceID],
                                       options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
            deadline(15) { client in
                central.stopScan()
                client.phase = .listed
                client.scanning = false
                client.status = client.devices.isEmpty ? "未找到可连接的 TFT，请检查仪表后重新扫描。" : "请选择要连接的 TFT。"
            }
        case .unknown where phase == .starting: break
        case .poweredOff: end("请先打开蓝牙。")
        case .unauthorized: end("请在系统设置中允许此 App 使用蓝牙。")
        case .unsupported: end("当前设备不支持低功耗蓝牙。")
        default: end("蓝牙状态已改变，请重新扫描。")
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard central === self.central, phase == .scanning,
              (advertisementData[CBAdvertisementDataIsConnectable] as? NSNumber)?.boolValue != false else { return }
        let id = peripheral.identifier
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name ?? "TFT 仪表"
        candidates[id] = peripheral
        let device = Device(id: id, name: name, rssi: RSSI.intValue)
        if let i = devices.firstIndex(where: { $0.id == id }) {
            if devices[i].rssi != device.rssi || devices[i].name != name { devices[i] = device }
        } else { devices.append(device) }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard central === self.central, peer === peripheral, phase == .connecting else { return }
        phase = .services
        status = "正在检查 TFT 服务…"
        peripheral.discoverServices([Self.serviceID])
        deadline(10) { $0.end("读取 TFT 蓝牙服务超时。") }
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard central === self.central, peer === peripheral, phase == .connecting else { return }
        end("未能连接 TFT，请重新扫描。")
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard central === self.central, peer === peripheral else { return }
        end("TFT 蓝牙已断开，请重新连接。")
    }
}

extension TFTServiceClient: @preconcurrency CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peer === peripheral, phase == .services else { return }
        guard error == nil, let service = peripheral.services?.first(where: { $0.uuid == Self.serviceID }) else {
            return end("未找到 TFT 专用蓝牙服务。")
        }
        phase = .characteristics
        peripheral.discoverCharacteristics([Self.writeID, Self.notifyID], for: service)
        deadline(10) { $0.end("读取 TFT 蓝牙特征超时。") }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peer === peripheral, phase == .characteristics, service.uuid == Self.serviceID else { return }
        guard error == nil,
              let tx = service.characteristics?.first(where: { $0.uuid == Self.writeID && $0.properties.contains(.write) }),
              let rx = service.characteristics?.first(where: { $0.uuid == Self.notifyID && $0.properties.contains(.notify) }) else {
            return end("TFT 缺少可写入或可订阅的蓝牙特征。")
        }
        write = tx
        notify = rx
        phase = .subscribing
        status = "正在订阅 TFT 回执。如系统提示配对，请确认仪表。"
        peripheral.setNotifyValue(true, for: rx)
        deadline(25) { $0.end("订阅 TFT 回执超时，请检查配对状态。") }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard peer === peripheral, notify === characteristic else { return }
        guard error == nil, characteristic.isNotifying else { return end("TFT 回执订阅失败，请检查配对后重试。") }
        guard phase == .subscribing else { return }
        timeout?.cancel()
        timeout = nil
        phase = .ready
        status = "TFT 已连接。"
        connectedID = peripheral.identifier
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peer === peripheral, write === characteristic, phase == .ready, pending != nil else { return }
        guard error == nil else { return end("TFT 蓝牙写入未获确认，请检查配对状态后重连。") }
        firstWrite = false
        pending?.receipt.confirmWrite()
        if pending?.receipt.result == nil { deadline(6) { $0.end("等待 TFT 回执超时，请重新连接。") } }
        finishIfReady()
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peer === peripheral, notify === characteristic, phase == .ready else { return }
        guard error == nil, let data = characteristic.value else { return end("接收 TFT 回执失败，请重新连接。") }
        if pending?.receipt.isDebugExit(data) == true { return end("TFT 已退出调试模式。") }
        pending?.receipt.accept(data)
        finishIfReady()
    }

    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        guard peer === peripheral, invalidatedServices.contains(where: { $0.uuid == Self.serviceID }) else { return }
        end("TFT 蓝牙服务已改变，请重新连接。")
    }
}
