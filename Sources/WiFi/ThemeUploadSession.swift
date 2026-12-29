import Foundation

/// The socket client runs on a detached worker. Only the worker waits for
/// revalidation. Abort on background cancellation or a stalled SSID check.
private final class ThemeReconnectGate: @unchecked Sendable {
    private let done = DispatchSemaphore(value: 0)
    private var ok = false // written once, before signaling done

    static func check(_ validate: @escaping @MainActor @Sendable () async -> Bool,
                      until deadline: TimeInterval?) throws {
        let end = min(ProcessInfo.processInfo.systemUptime + 5, deadline ?? .infinity)
        let gate = ThemeReconnectGate()
        let task = Task { @MainActor in
            gate.ok = await validate()
            gate.done.signal()
        }
        defer { task.cancel() }
        while true {
            try Task.checkCancellation()
            let left = end - ProcessInfo.processInfo.systemUptime
            guard left > 0 else { break }
            if gate.done.wait(timeout: .now() + min(left, 0.05)) == .success {
                try Task.checkCancellation()
                if gate.ok { return }
                break
            }
        }
        throw BLEError.message("无法确认仍连接同一辆车和仪表热点，已停止主题操作。请重新连接并刷新槽位。")
    }
}

/// Only retry failures that happen before the theme service receives any bytes.
struct ThemeHotspotRecovery: LocalizedError, Identifiable {
    let id = UUID()
    let session: VehicleSession
    let hotspot: TftWiFiInfo
    let reason: TftWiFiNetwork.JoinError

    init?(session: VehicleSession, hotspot: TftWiFiInfo, reason: TftWiFiNetwork.JoinError) {
        switch reason {
        case .configurationFailed, .associationUnconfirmed, .ssidUnavailable, .differentNetwork:
            break
        case .userDenied, .notInForeground:
            return nil
        }
        self.session = session
        self.hotspot = hotspot
        self.reason = reason
    }

    var errorDescription: String? { reason.errorDescription }

    func confirmed(_ verification: TftWiFiNetwork.HotspotVerification,
                   for current: VehicleSession?) throws -> ManualTftHotspot {
        guard current == session else { throw BLEError.message("车辆连接已改变，请重新认证并核对仪表。") }
        return ManualTftHotspot(info: hotspot, verification: verification)
    }
}

extension AppModel {
    @MainActor
    func runThemeAction(_ action: ThemeAction,
                     session: VehicleSession,
                     manual: ManualTftHotspot? = nil,
                     makeClient: @escaping @Sendable (String) -> MTHClient = { MTHClient(host: $0) },
                     reconnect: @escaping @MainActor @Sendable (Int, Int) -> Void = { _, _ in },
                     phase: @escaping @MainActor @Sendable (ThemeUploadPhase) -> Void = { _ in },
                     progress: @escaping @MainActor @Sendable (Int) -> Void) async throws -> MTHCatalog {
        let result = try await runReceiverAction(.theme(action), session: session, manual: manual,
                                                 makeClient: makeClient, reconnect: reconnect, phase: phase,
                                                 progress: progress)
        guard case .theme(let catalog) = result else { throw BLEError.message("未收到主题槽位信息。") }
        return catalog
    }

    func runReceiverAction(_ request: ThemeReceiverAction,
                     session: VehicleSession,
                     manual: ManualTftHotspot? = nil,
                     makeClient: @escaping @Sendable (String) -> MTHClient = { MTHClient(host: $0) },
                     readBattery: @escaping @MainActor (VehicleBLEClient, VehicleSession) async throws -> Int? = {
                         try await $0.readVehicleBattery(for: $1.deviceID, expectedConnection: $1.generation).percentage
                     },
                     reconnect: @escaping @MainActor @Sendable (Int, Int) -> Void = { _, _ in },
                     phase: @escaping @MainActor @Sendable (ThemeUploadPhase) -> Void = { _ in },
                     rangeStage: @escaping @MainActor @Sendable (String) -> Void = { _ in },
                     progress: @escaping @MainActor @Sendable (Int) -> Void = { _ in }) async throws -> ThemeReceiverResult {
        try Task.checkCancellation()
        guard vehicleSession == session, isOperationIdle, postFlash?.pending != true else {
            throw BLEError.message("请先完成蓝牙认证并结束其他操作")
        }
        let protection = batteryProtection
        if case .range(let change?) = request {
            guard change.previous.session == session, change.valid, selfTestOK == true else {
                throw BLEError.message("请先完成协议自检，并在当前连接中重新读取智能续航。")
            }
        }
        var result: ThemeReceiverResult?
        let live = TransferLive()
        extraBusy = true
        defer {
            live.finish(success: false, message: "主题操作已停止")
            extraBusy = false
        }
        appendLog("[NTM] \(request.logLabel) · \(manual == nil ? "自动核对热点" : "手动核对热点")")
        let hotspot: TftWiFiInfo
        if let manual {
            hotspot = manual.info
        } else {
            appendLog("[NTM] 通过蓝牙读取仪表热点信息")
            do { hotspot = try await upgradeNetwork.read(client, { _ in }) }
            catch {
                appendLog("[NTM] 读取仪表热点失败")
                throw error
            }
        }
        try Task.checkCancellation()
        guard vehicleSession == session else { throw BLEError.message("请重新认证") }
        do {
            let mode = manual?.mode ?? .automatic
            try await upgradeNetwork.withHotspot(hotspot, mode, {
                self.appendLog("[NTM] " + $0)
            }) {
                try Task.checkCancellation()
                guard self.vehicleSession == session else { throw BLEError.message("请重新认证") }
                var screen: ScreenAwake?
                defer { screen?.release() }
                if case .range(let change?) = request {
                    rangeStage("请确认仪表续航设置…")
                    try await self.confirmAfterJoining(change.label, message: protection.confirmationPrefix + change.confirmation,
                                                       destructive: true, hotspot: hotspot, mode: mode)
                    guard self.vehicleSession == session, self.batteryProtection == protection,
                          self.selfTestOK == true else { throw CancellationError() }
                    rangeStage("正在检查车辆电量…")
                    do {
                        let percentage = try await readBattery(self.client, session)
                        _ = try FirmwareWriteBattery.checkedPercentage(percentage, protection: protection)
                    } catch is CancellationError { throw CancellationError() }
                    catch FirmwareWriteBattery.CheckError.tooLow(let value) {
                        throw BLEError.message("车辆电量为 \(value)%，请充电至高于 \(FirmwareWriteBattery.cutoff)% 后再保存。")
                    } catch {
                        throw BLEError.message("未读到有效的车辆电量，已阻止保存智能续航设置。")
                    }
                    try await self.upgradeNetwork.verify(hotspot, mode.verification)
                    try Task.checkCancellation()
                    guard self.vehicleSession == session, self.batteryProtection == protection,
                          self.selfTestOK == true else { throw CancellationError() }
                }
                if case .theme(let action) = request, let (file, activate, staged) = action.transfer {
                    let setting = staged
                        ? "先切回内置主题，再上传、核实保存、启用并复核。若中断，仪表可能保持内置主题。原槽位不会删除。"
                        : activate ? "上传后立即启用" : "仅保存，不自动启用"
                    let message = "「\(file.name)」\n\(file.data.count) 字节 · \(setting)\n\n将上传至仪表的空槽位。请保持 P 挡并打开「接收主题」页面。"
                    self.appendLog("[NTM] 已核对热点，等待确认上传，尚未发送主题")
                    try await self.confirmAfterJoining("确认上传", message: message, destructive: false,
                                                       hotspot: hotspot, mode: mode)
                    guard self.vehicleSession == session else { throw BLEError.message("车辆已改变，请重新认证") }
                    try await self.upgradeNetwork.verify(hotspot, mode.verification)
                    try Task.checkCancellation()
                    guard self.vehicleSession == session else { throw BLEError.message("车辆已改变，请重新认证") }
                    // Only after confirmation and hotspot verification. Backgrounding still cancels.
                    screen = ScreenAwake()
                    live.start("主题上传")
                }
                let host = hotspot.host
                let trace: @Sendable (String) -> Void = { [weak self] stage in
                    Task { @MainActor in
                        self?.appendLog("[NTM] " + stage)
                        if request.isRange { rangeStage(stage) }
                    }
                }
                let verify: @MainActor @Sendable () async -> Bool = { [weak self] in
                    guard let self, self.vehicleSession == session else { return false }
                    do {
                        try await self.upgradeNetwork.verify(hotspot, mode.verification)
                        if case .range(let change?) = request {
                            guard self.selfTestOK == true, self.batteryProtection == protection,
                                  self.postFlash?.pending != true, change.previous.session == session else { return false }
                        }
                        return !Task.isCancelled && self.vehicleSession == session
                    } catch { return false }
                }
                let job = Task.detached(priority: .userInitiated) { () throws -> ThemeReceiverResult in
                    try Task.checkCancellation()
                    let channel = makeClient(host)
                    channel.verifyNetwork = { try ThemeReconnectGate.check(verify, until: $0) }
                    let action: ThemeAction
                    switch request {
                    case .range(let change):
                        channel.onStage = trace
                        return .range(try channel.smartRange(session: session, change: change))
                    case .theme(let theme): action = theme
                    }
                    channel.onUploadPhase = { stage in
                        Task { @MainActor in
                            if stage != .prepare { live.report(99, stage.description) }
                            phase(stage)
                        }
                    }
                    channel.onReconnect = { attempt, limit in
                        Task { @MainActor in reconnect(attempt, limit) }
                    }
                    return .theme(try action.run(client: channel, session: session, onStage: trace) { value in
                        Task { @MainActor in
                            if value < 99 { live.report(value, "正在上传主题") }
                            progress(value)
                        }
                    })
                }
                result = try await withTaskCancellationHandler(operation: { try await job.value }, onCancel: { job.cancel() })
            }
            try Task.checkCancellation()
            guard self.vehicleSession == session else { throw BLEError.message("车辆已改变，请重新读取仪表状态。") }
            guard let result else { throw BLEError.message("未收到仪表信息，请重新读取。") }
            live.finish(success: true, message: "已核对主题槽位")
            return result
        } catch let reason as TftWiFiNetwork.JoinError {
            if reason == .userDenied {
                appendLog("[NTM] 已取消加入热点，未发送请求")
                throw CancellationError()
            }
            appendLog("[NTM] 热点检查中止，\(reason.localizedDescription)")
            try Task.checkCancellation()
            guard self.vehicleSession == session,
                  let retry = ThemeHotspotRecovery(session: session, hotspot: hotspot, reason: reason)
            else { throw reason }
            throw retry
        } catch let error as MTHSavedInactive {
            live.finish(success: true, message: "主题已保存，未启用")
            appendLog("[NTM] " + error.localizedDescription)
            throw error
        } catch {
            appendLog((Task.isCancelled || error is CancellationError) ? "[NTM] 已取消操作" : "[NTM] 本次操作未完成，请检查上方应答")
            throw error
        }
    }
}
