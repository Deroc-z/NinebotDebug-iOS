import SwiftUI
import UniformTypeIdentifiers

struct ThemeUploadView: View {
    @ObservedObject var model: AppModel
    @Binding var file: NTMFile?
    @State private var info = ""
    @State private var market = false
    @State private var preview = false
    @State private var picking = false
    @State private var sending: Task<Void, Never>?
    @State private var percent: Int?
    @State private var recovery: ThemeHotspotRecovery?
    @State private var pending: ThemeReceiverAction?
    @State private var rangeSnapshot: SmartRangeSnapshot?
    @State private var checkingRange = false
    @State private var catalog: MTHCatalog?
    @State private var activate = false
    @State private var staged = false
    @State private var checkpoint: ThemeUploadJournal.Checkpoint?
    @State private var clearingRecord = false
    @State private var removing: MTHSlot?
    @State private var manualRetry: (VehicleSession, ManualTftHotspot)?
    @Environment(\.scenePhase) private var scenePhase
    @State private var jobID = UUID()

    private var enabled: Bool {
        sending == nil && model.vehicleSession != nil && model.isOperationIdle && model.postFlash?.pending != true
    }

    var body: some View {
        Form {
            Section {
                Button { market = true } label: {
                    HStack(spacing: 14) {
                        Image(systemName: "paintpalette.fill")
                            .font(.title2).foregroundStyle(.white)
                            .frame(width: 46, height: 46)
                            .background(LinearGradient(colors: [.indigo, .purple], startPoint: .topLeading,
                                                       endPoint: .bottomTrailing), in: RoundedRectangle(cornerRadius: 12))
                        VStack(alignment: .leading, spacing: 3) {
                            Text("主题市场").font(.headline).foregroundStyle(.primary)
                            Text("浏览、下载和模拟预览").font(.subheadline).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right").font(.footnote).foregroundStyle(.secondary)
                    }.padding(.vertical, 4)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("openMarket")
                .disabled(sending != nil)
            }
            if model.vehicleSession == nil {
                Section {
                    Label("可以先选择 .ntm 文件。请返回首页连接车辆并完成认证，再上传主题或管理槽位。", systemImage: "info.circle")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Section {
                #if !NTM_LOCAL
                if model.profile == .mmax2 {
                    Text("MMAX2 110P 的八槽测试版位于「刷机 → TFT」对应版本分组。原厂版和仅有小窗开关的版本不支持主题上传。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                #endif
                Text("停车挂 P 挡，在仪表「设置 → 接收主题」按右键开启接收。操作完成后按左键停止接收。")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("刷新主题槽位") { start(.refresh) }.disabled(!enabled)
            } header: { Text("接收仪表") }
            .disabled(sending != nil)

            if sending == nil, let checkpoint { interrupted(checkpoint) }

            if sending != nil || !info.isEmpty {
                Section {
                    if let percent {
                        ProgressView(value: Double(percent), total: 100) {
                            Text(percent == 100 ? "已核对主题槽位" : "传输进度  \(percent)%")
                        }
                    }
                    if checkingRange {
                        ProgressView { Text(info).font(.footnote) }
                    } else if !info.isEmpty {
                        Text(info).font(.footnote)
                    }
                    if sending != nil {
                        Button("取消操作", role: .cancel) { sending?.cancel() }
                    }
                }
            }

            ThemeSmartRangeSection(snapshot: rangeSnapshot, enabled: enabled, selfTestOK: model.selfTestOK == true,
                                   protection: model.batteryProtection) { change in
                startReceiver(.range(change))
            }

            Section {
                Button(file?.name ?? "选择 .ntm 文件") {
                    picking = true
                }
                if let selected = file {
                    Button { preview = true } label: {
                        Label("预览所选主题", systemImage: "play.rectangle")
                    }.accessibilityIdentifier("previewSelected")
                    let digest = sha256Hex(selected.data)
                    let needsMarket2 = NTMFile.market2Digests.contains(digest)
                    ThemeSceneSummary(scenes: selected.scenes, digest: digest)
                    if needsMarket2 && !NTMFile.revisionSpecificDigests.contains(digest) && catalog?.market2 != true {
                        Text("需要 MKT2 商店八槽版。点「刷新主题槽位」可查看接收端版本。")
                            .font(.footnote).foregroundStyle(.secondary)
                    } else if !needsMarket2 && selected.manual8Incompatibility != nil && catalog?.marketReceiver != true {
                        Text("需要商店八槽版 MKT1 或 MKT2，上传前会自动核对。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Toggle("上传后启用", isOn: $activate)
                if activate {
                    Toggle("分步启用（MKT2）", isOn: $staged)
                    if staged {
                        Text("适合大主题。先切回内置主题释放内存，再上传、验证和启用。中途停止可能保留内置主题，原槽位不会删除。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Button("上传到仪表") {
                    if let file { start(activate && staged ? .stagedUpload(file) : .upload(file, activate)) }
                }.disabled(!enabled || file == nil)
            } header: { Text("上传主题") }
            footer: {
                Text("连接仪表热点并确认后上传。优先使用 TCP，支持连发的仪表每批最多 16 片，逐片确认。UDP 备用。请保持 App 在前台，断线后会核对断点。")
            }
            .disabled(sending != nil)
            ThemeStorageView(catalog: catalog, enabled: enabled, run: { start($0) })
            if let catalog {
                if catalog.market2 { diagnostics(catalog) }
                slots(catalog)
            }
        }
        .navigationTitle("主题市场与上传")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $market) {
            ThemeMarketView { selected in
                file = selected
                info = "已选择「\(selected.name)」，未上传。"
                model.appendLog("[NTM] 已选择商店主题，文件校验通过")
            }
        }
        .sheet(isPresented: $preview) {
            if let file { NTMPreviewView(data: file.data, name: file.name) }
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.data]) { result in
            file = nil
            do {
                let selected = try NTMFile(url: result.get())
                file = selected
                model.appendLog("[NTM] 文件校验通过，\(selected.data.count) 字节，主表指令 10=\(selected.usesNeedleSmoothing)")
                info = "文件校验通过  ·  \(selected.data.count) 字节"
            } catch {
                model.appendLog("[NTM] 未导入主题文件")
                info = error.localizedDescription
            }
        }
        .sheet(item: $recovery, onDismiss: {
            // 等手动连接页完全关闭再显示确认框，避免同时呈现 sheet 和 alert。
            defer { pending = nil; manualRetry = nil }
            guard let (session, manual) = manualRetry, session == model.vehicleSession,
                  let action = pending else {
                model.awaitingThemeRetry = false
                if pending != nil { info = "已取消连接，未向仪表发送请求。" }
                return
            }
            startReceiver(action, manual: manual)
        }) { request in
            TftManualHotspotView(hotspot: request.hotspot,
                                 failureMessage: request.localizedDescription,
                                 localNetworkDenied: false,
                                 onContinue: { verification in
                guard recovery?.id == request.id, pending != nil else { return }
                do {
                    let manual = try request.confirmed(verification, for: model.vehicleSession)
                    manualRetry = (request.session, manual)
                } catch { info = error.localizedDescription }
                recovery = nil
            }, onUseBluetooth: nil, themeAction: pending?.label)
        }
        .onAppear { reloadCheckpoint() }
        .onDisappear {
            sending?.cancel()
            if recovery == nil {
                manualRetry = nil
                model.awaitingThemeRetry = false
            }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background {
                manualRetry = nil
                if sending != nil { model.appendLog("[NTM] App 已进入后台，停止当前操作") }
                sending?.cancel()
            }
        }
        .onChange(of: model.vehicleSession) { _ in
            if sending != nil { model.appendLog("[NTM] 蓝牙认证会话已变化，停止当前操作") }
            reset()
            reloadCheckpoint()
        }
    }

    private func reloadCheckpoint() {
        checkpoint = model.vehicleSession.flatMap { ThemeUploadJournal(session: $0).load() }
    }

    private func interrupted(_ entry: ThemeUploadJournal.Checkpoint) -> some View {
        Section {
            Label("槽位 \(entry.slot + 1) · \(entry.size) 字节", systemImage: "clock.arrow.circlepath")
            Text(entry.awaitingSave
                 ? "上次传输已结束，保存或启用结果待核实。先查槽位，找到相同主题就无需重传。"
                 : "上次记录到 \(entry.percent)%。请选择原文件并重新确认上传，断点由仪表核准。若接收缓存已失效，会从头上传。")
                .font(.footnote).foregroundStyle(.secondary)
            Text("SHA-256  \(entry.fileDigest.prefix(16))…").font(.caption.monospaced())
            if let file {
                Text(sha256Hex(file.data) == entry.fileDigest ? "已选中同一文件" : "当前选中的是另一份主题")
                    .font(.footnote)
            }
            Button("核对上次上传") { start(.refresh) }.disabled(!enabled)
            Button("清除本机记录", role: .destructive) { clearingRecord = true }
                .alert("清除本机记录？", isPresented: $clearingRecord) {
                    Button("取消", role: .cancel) {}
                    Button("清除", role: .destructive) {
                        guard let session = model.vehicleSession else { return }
                        let journal = ThemeUploadJournal(session: session)
                        if journal.load() == entry { journal.clear() }
                        reloadCheckpoint()
                    }
                } message: { Text("只清除此手机上的任务记录。仪表上的槽位和缓存不会改变。") }
        } header: { Text("上次上传待核对") }
    }

    private func diagnostics(_ list: MTHCatalog) -> some View {
        Section {
            Button("只读核对主题文件") { start(.diagnostics) }.disabled(!enabled)
            if let files = list.diagnostics {
                if files.isEmpty { Text("没有主题文件").foregroundStyle(.secondary) }
                ForEach(files) { entry in
                    HStack {
                        Text(verbatim: entry.name)
                        Spacer()
                        Text(entry.tag == 2 ? "临时" : entry.tag == 1 ? "未关联" : "已核对")
                            .foregroundStyle(.secondary)
                        Text("\(entry.size) B").monospacedDigit()
                    }.font(.footnote)
                }
            }
        } header: { Text("主题文件诊断") }
        footer: { Text("只显示仪表提供的八槽文件与临时文件。未关联文件可能损坏或未完整写入，核对时不会删除。") }
    }

    private func slots(_ list: MTHCatalog) -> some View {
        Section {
            if list.marketReceiver {
                Label(list.market2 ? "商店八槽版 · MKT2" : "商店八槽版 · MKT1", systemImage: "checkmark.seal").foregroundStyle(.green)
            }
            if list.market2 {
                if list.reportsTrueColorV1 {
                    VStack(alignment: .leading, spacing: 5) {
                        Label("第一代真彩主题页 · A1", systemImage: "paintpalette")
                            .font(.subheadline.weight(.medium))
                        Text("切换槽位复用缓冲区，支持只读目录核对和 TCP、UDP 传输。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                } else {
                    Text("仪表未提供可识别的绘图能力信息，请以仪表实际显示为准。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            if list.active == 255 {
                Label("内置主题使用中", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            } else {
                Button("恢复内置主题") { start(.select(255, list)) }
            }
            ForEach(0..<8, id: \.self) { id in
                if let item = list.slots.first(where: { $0.id == id }) {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(id + 1)  \(item.title.isEmpty ? item.slug : item.title)").lineLimit(2)
                            Text("\(item.slug) · \(item.size) B").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if id == list.active {
                            Text("使用中").foregroundStyle(.green).font(.footnote)
                        } else {
                            Menu {
                                Button("启用") { start(.select(id, list)) }
                                Button("删除", role: .destructive) { removing = item }
                            } label: {
                                Image(systemName: "ellipsis.circle").frame(width: 42, height: 36)
                            }.accessibilityLabel("管理槽位 \(id + 1)")
                        }
                    }
                } else {
                    Text("\(id + 1)  空槽位").foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("主题槽位   \(list.slots.count)/8  ·  \(list.transport.rawValue)")
        } footer: {
            Text("单个主题上限 \(list.limit) 字节，可用数量取决于仪表剩余空间。删除正在使用的主题前，请先切换到其他主题。")
        }
        .disabled(!enabled)
        .alert(item: $removing) { item in
            let action = ThemeAction.delete(item, list)
            return Alert(title: Text(action.label + "？"), message: Text("删除后需要重新上传。"),
                         primaryButton: .destructive(Text("删除")) { start(action) },
                         secondaryButton: .cancel(Text("取消")))
        }
    }

    private func reset() {
        sending?.cancel()
        recovery = nil
        pending = nil
        removing = nil
        manualRetry = nil
        activate = false
        staged = false
        clearingRecord = false
        rangeSnapshot = nil
        catalog = nil
        percent = nil
        info = ""
    }

    @MainActor private func start(_ action: ThemeAction) {
        startReceiver(.theme(action))
    }

    @MainActor private func startReceiver(_ request: ThemeReceiverAction, manual: ManualTftHotspot? = nil) {
        guard enabled, let session = model.vehicleSession else {
            if manual != nil {
                model.awaitingThemeRetry = false
                info = "当前连接正忙或已改变，请重新核对仪表后重试。"
            }
            return
        }
        let token = UUID()
        jobID = token
        checkingRange = request.isRange
        if checkingRange { rangeSnapshot = nil }
        info = "正在连接仪表热点…"
        sending = Task { @MainActor in
            defer { sending = nil; checkingRange = false; percent = nil; reloadCheckpoint() }
            if manual != nil { model.awaitingThemeRetry = false }
            do {
                let response = try await model.runReceiverAction(request, session: session, manual: manual,
                    reconnect: { n, limit in
                        guard jobID == token, sending != nil, model.vehicleSession == session else { return }
                        info = n == 0 ? "已核对断点，正在续传…" : "正在重连仪表 \(n)/\(limit)，请保持接收页打开。"
                    }, phase: { stage in
                        guard jobID == token, sending != nil, model.vehicleSession == session else { return }
                        info = stage.description
                        if stage != .prepare { percent = 99 }
                    }, rangeStage: { stage in
                        guard jobID == token, sending != nil, model.vehicleSession == session else { return }
                        info = stage
                    }) { pct in
                    guard jobID == token, sending != nil, model.vehicleSession == session else { return }
                    if percent != pct {
                        percent = pct
                        info = pct == 100 ? "请保持接收页面打开。" : "正在上传主题…"
                    }
                }
                try Task.checkCancellation()
                guard model.vehicleSession == session else { return }
                if case .range(let snapshot) = response {
                    rangeSnapshot = snapshot
                    info = request.label + "已完成。"
                    return
                }
                guard case .theme(let result) = response, case .theme(let action) = request else { return }
                catalog = result
                let current = result.active == 255 ? "内置主题" : "槽位 \(result.active + 1)"
                let journal = ThemeUploadJournal(session: session)
                if case .refresh = action, let entry = journal.load(), entry.saved(in: result) {
                    journal.clear()
                    info = "已在槽位 \(entry.slot + 1) 核对到匹配的主题。当前使用\(current)，无需重复上传。"
                } else if case .refresh = action, let entry = journal.load() {
                    info = entry.sameService(as: result)
                        ? "目前未核实上次保存。请核对仪表提示和槽位，未重新提交。"
                        : "接收端与上次记录不同，请重新核对。"
                } else if let issue = result.storageIssue {
                    info = issue
                } else if result.storageRequested && result.storage == nil {
                    info = result.slotFiles != nil
                        ? "已核对槽位文件。仪表未提供分区容量。"
                        : "已读取槽位。仪表未提供有效的存储统计。"
                } else {
                    info = "\(action.label)已完成。当前使用\(current)。"
                }
            } catch is CancellationError {
                guard model.vehicleSession == session else { return }
                if Task.isCancelled {
                    if !request.isRange { catalog = nil }
                    info = "已取消。请在仪表上核对当前状态。"
                } else {
                    info = "已取消，未向仪表发送请求。"
                }
            } catch let saved as MTHSavedInactive {
                guard !Task.isCancelled, model.vehicleSession == session else { return }
                catalog = saved.catalog
                info = saved.localizedDescription
            } catch let retry as ThemeHotspotRecovery {
                guard !Task.isCancelled, model.vehicleSession == session else { return }
                info = "请手动连接并核对仪表热点。"
                model.awaitingThemeRetry = true
                pending = request
                recovery = retry
            } catch {
                guard model.vehicleSession == session else { return }
                if !request.isRange { catalog = nil }
                info = Task.isCancelled ? "已取消。请在仪表上核对当前状态。" : error.localizedDescription
            }
        }
    }
}
