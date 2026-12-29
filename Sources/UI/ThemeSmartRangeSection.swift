import SwiftUI

struct ThemeSmartRangeSection: View {
    let snapshot: SmartRangeSnapshot?
    let enabled: Bool
    let selfTestOK: Bool
    let protection: WriteBatteryProtection
    let run: (SmartRangeChange?) -> Void

    @State private var capacity = ""
    @State private var reset = false
    @FocusState private var editing: Bool

    var body: some View {
        Section {
            Button { run(nil) } label: {
                Label(snapshot == nil ? "读取智能续航" : "刷新智能续航", systemImage: "gauge")
            }
            if let snapshot {
                status(snapshot.status)
                configuration(snapshot)
            }
        } header: {
            Text("智能续航 v2")
        } footer: {
            Text("需支持智能续航的 MKT2 固件。请停车挂 P 挡，手动开启「接收主题」。容量只用于仪表估算，不改变电池管理系统。")
        }
        .disabled(!enabled)
        .onChange(of: snapshot) { updated in
            let value = updated?.status.capacityDah ?? 0
            capacity = value > 0 ? SmartRangeStatus.tenths(value) : ""
            reset = false
        }
    }

    @ViewBuilder
    private func status(_ value: SmartRangeStatus) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            switch value.state {
            case .disabled:
                Text("已关闭 · 使用原厂续航").font(.headline)
            case .learning:
                Text("学习中或数据不足 · 显示原厂续航").font(.headline)
            case .active:
                Text("智能续航已启用").font(.headline)
            }
            if value.usesSOC {
                Text("仪表依据电量百分比的下降和行驶里程学习，不依赖实时电流。")
                    .font(.footnote).foregroundStyle(.secondary)
            } else if value.isProxyPv {
                Text("仪表按功率和电压估算电流。").font(.footnote).foregroundStyle(.secondary)
            } else if !value.isLiveCurrOk || value.liveVoltCv == nil {
                Text("仪表未提供完整的实时电压和电流，数据不足时沿用原厂续航。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if value.isCharging {
                Label("正在充电", systemImage: "bolt.fill").font(.footnote)
            }
        }
        metric("表显续航", km(value.state == .active ? value.dispRangeDkm : value.stockRangeDkm))
        if value.state == .active {
            metric("原厂续航", km(value.stockRangeDkm))
            metric("估算满电续航", km(value.fullRangeDkm))
        }
        metric("已学习里程", km(value.learnedMaturityDkm))
        DisclosureGroup("查看估算数据") {
            if value.capacityDah > 0 { metric("设定容量", SmartRangeStatus.tenths(value.capacityDah) + " Ah") }
            if value.cEffDah > 0 { metric("有效容量", SmartRangeStatus.tenths(value.cEffDah) + " Ah") }
            if value.qEff01mAh > 0 {
                metric("每公里耗电", SmartRangeStatus.tenths(value.qEff01mAh) + " mAh/km")
            }
            if value.state == .active { metric("目标续航", km(value.targetRangeDkm)) }
            metric("累计学习里程", "\(value.lifetimeKm) km")
            metric("环境温度", value.ambientTempC.map { "\($0) °C" } ?? "暂无数据")
            metric("实时电压", value.liveVoltCv.map { String(format: "%.2f V", Double($0) / 100) } ?? "暂无数据")
            metric("预留电量", String(format: "%.2f%%", Double(value.reservePctX4) / 4))
            metric("低温权重", "\(value.coldWeightPct)%")
        }.font(.subheadline)
    }

    @ViewBuilder
    private func configuration(_ current: SmartRangeSnapshot) -> some View {
        let validated = SmartRangeStatus.capacity(from: capacity)
        let change = SmartRangeChange(previous: current, capacityDah: validated ?? -1, reset: reset)
        HStack {
            Text("电池容量")
            TextField("10.0–250.0", text: $capacity)
                .keyboardType(.decimalPad).multilineTextAlignment(.trailing)
                .focused($editing).accessibilityLabel("电池容量，单位安时")
            Text("Ah").foregroundStyle(.secondary)
        }
        if !capacity.isEmpty && validated == nil {
            Text("请填写 10.0–250.0 Ah，最多一位小数。").font(.footnote).foregroundStyle(.orange)
        }
        if let validated, current.status.capacityDah != validated, current.status.learnedMaturityDkm > 0 {
            Text("更改容量后，仪表可能清空已有记录并重新学习。")
                .font(.footnote).foregroundStyle(.orange)
        }
        Toggle("保存时重置学习记录", isOn: $reset)
        if !selfTestOK {
            Text("请先在设置中完成协议自检。").font(.footnote).foregroundStyle(.orange)
        } else if protection == .disabled {
            Text(protection.warning).font(.footnote).foregroundStyle(.orange)
        } else {
            Text("车辆电量须高于 \(FirmwareWriteBattery.cutoff)%。低电量保护可在「设置」中调整。")
                .font(.footnote).foregroundStyle(.secondary)
        }
        Button(change.label) {
            editing = false
            run(change)
        }.disabled(!change.valid || !selfTestOK)
        if current.status.capacityDah > 0 {
            Button("关闭智能续航，恢复原厂显示", role: .destructive) {
                editing = false
                run(SmartRangeChange(previous: current, capacityDah: 0, reset: false))
            }.disabled(!selfTestOK)
        }
    }

    private func km(_ value: Int) -> String { SmartRangeStatus.tenths(value) + " km" }

    private func metric(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(verbatim: value).monospacedDigit().foregroundStyle(.secondary)
        }.font(.subheadline)
    }
}
