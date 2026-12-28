import SwiftUI
import WebKit

struct NTMPreviewView: View {
    let data: Data
    let name: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @StateObject private var renderer = NTMPreviewRenderer()
    @State private var controls = NTMPreviewControls()

    private var activeControls: NTMPreviewControls {
        var state = controls
        state.playing = state.playing && phase == .active
        return state
    }

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        Text(verbatim: name).font(.headline).lineLimit(2)
                        Spacer()
                        Text("模拟数据").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                            .fixedSize().padding(.horizontal, 9).padding(.vertical, 5)
                            .background(Color.secondary.opacity(0.12), in: Capsule())
                    }
                    ZStack {
                        Color.black
                        PreviewCanvas(webView: renderer.webView)
                        if renderer.status == .loading {
                            ProgressView("正在解析主题…").tint(.white).foregroundColor(.white)
                        }
                    }
                    .aspectRatio(854.0 / 480, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("模拟仪表")
                    .accessibilityValue("\(Int(controls.currentSpeed)) 公里每小时，电量 \(Int(controls.battery))%")

                    switch renderer.status {
                    case .loading: EmptyView()
                    case .ready(let boot, let charge):
                        panel(boot: boot, charge: charge)
                    case .failed(let reason):
                        Label(reason, systemImage: "exclamationmark.triangle").font(.callout)
                        Button("重新加载") { renderer.start(data, controls: activeControls) }
                            .buttonStyle(.bordered)
                    }

                    Text("使用主题自带的画面和模拟数据。实车可保留原车顶栏、设置项和重要告警。这里的操作不会发送到车辆。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                .padding()
                .frame(maxWidth: 680)
                .frame(maxWidth: .infinity)
            }
            .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("主题预览")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .navigationViewStyle(.stack)
        .onAppear { renderer.start(data, controls: activeControls) }
        .onChange(of: activeControls) { renderer.apply($0) }
    }

    @ViewBuilder
    private func panel(boot: Bool, charge: Bool) -> some View {
        HStack(spacing: 12) {
            Button { controls.playing.toggle() } label: {
                Label(controls.playing ? "暂停" : "播放", systemImage: controls.playing ? "pause.fill" : "play.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            if boot {
                Button {
                    controls.charge = false
                    controls.page = 1
                    controls.notification = 0
                    controls.boot += 1
                    controls.playing = true
                } label: {
                    Label("开机动画", systemImage: "power").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
        }
        .controlSize(.large)

        if !controls.charge && !renderer.pages.isEmpty {
            pageSelector
        }
        VStack(spacing: 12) {
            if charge {
                Toggle("充电画面", isOn: $controls.charge)
                Divider()
            }
            if !controls.charge {
                HStack {
                    Label("模拟挡位", systemImage: "gearshape.2")
                    Spacer()
                    Picker("挡位", selection: $controls.gear) {
                        ForEach(["P", "R", "H", "A", "E", "C", "F", "D", "S", "X1", "X2"], id: \.self) {
                            Text(verbatim: $0).tag($0)
                        }
                    }
                    .pickerStyle(.menu).labelsHidden()
                }
                Divider()
                HStack {
                    Label("速度", systemImage: "speedometer")
                    Spacer()
                    Text("\(Int(controls.currentSpeed)) km/h").monospacedDigit()
                }
                Slider(value: Binding(get: { controls.currentSpeed }, set: { controls.speed = $0 }),
                       in: 0...max(1, controls.maximumSpeed), step: 1)
                    .disabled(controls.maximumSpeed == 0)
                    .accessibilityLabel("模拟速度")
                Divider()
            }
            HStack {
                Label("电量", systemImage: "battery.75")
                Spacer()
                Text("\(Int(controls.battery))%").monospacedDigit()
            }
            Slider(value: $controls.battery, in: 0...100, step: 1)
                .accessibilityLabel("模拟电量")
        }
        .previewPanel()

        if !controls.charge {
            VStack(spacing: 12) {
                Toggle("夜间", isOn: $controls.night)
                Divider()
                option("天气", selection: $controls.weather,
                       values: ["无", "晴", "多云", "阴", "阵雪", "雾", "扬沙", "霾", "雷阵雨",
                                "冰雹", "雨夹雪", "小雨", "中雨", "大雨", "暴雨", "小雪", "大雪", "冻雨"])
                if controls.weather != 0 {
                    HStack {
                        Text("气温")
                        Slider(value: $controls.temp, in: -20...50, step: 1).accessibilityLabel("气温")
                        Text("\(Int(controls.temp)) °C").monospacedDigit()
                    }
                }
                Divider()
                option("转向灯", selection: $controls.signal, values: ["关闭", "左转", "右转", "双闪"])
                Toggle("氮气动效", isOn: $controls.nitro)
                    .disabled(controls.gear == "R" || controls.currentSpeed == 0)
                if renderer.hasPopup {
                    Divider()
                    option("模拟弹窗", selection: $controls.notification, values: ["关闭", "来电", "通话中", "胎压提示"])
                }
                if renderer.hasVolume {
                    HStack {
                        Text("音量")
                        Slider(value: Binding(get: { controls.volume }, set: { value in
                            controls.louder = value > controls.volume
                            controls.volume = value
                            controls.volumePulse += 1
                        }), in: 0...100, step: 5).accessibilityLabel("音量")
                        Text("\(Int(controls.volume))%").monospacedDigit()
                    }
                }
                if !renderer.hasTopbar {
                    Text("主题未声明自绘顶栏，天气和指示灯的显示取决于主题内容。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }.previewPanel()
        }
    }

    private func option(_ title: String, selection: Binding<Int>, values: [String]) -> some View {
        HStack {
            Text(title)
            Spacer()
            Picker(title, selection: selection) {
                ForEach(values.indices, id: \.self) { i in
                    Text(verbatim: values[i]).tag(i)
                }
            }.pickerStyle(.menu).labelsHidden()
        }
    }

    private var pageSelector: some View {
        let titles = [1: "主表", 3: "功率", 4: "音乐", 5: "行程", 6: "消息", 7: "导航", 9: "设置"]
        return VStack(alignment: .leading, spacing: 12) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 65))], spacing: 8) {
                ForEach([1] + renderer.pages, id: \.self) { id in
                    Button {
                        controls.page = id
                    } label: {
                        Text(titles[id] ?? "页面 \(id)").font(.subheadline.weight(.medium))
                            .frame(maxWidth: .infinity, minHeight: 38)
                            .foregroundColor(controls.page == id ? .white : .primary)
                            .background(controls.page == id ? Color.accentColor : Color.secondary.opacity(0.10),
                                        in: RoundedRectangle(cornerRadius: 10))
                    }
                    .accessibilityAddTraits(controls.page == id ? .isSelected : [])
                    .accessibilityIdentifier("themeProgram-\(id)")
                }
            }
            pageOptions
            if !renderer.eventIDs.isEmpty {
                Text("模拟主题按键").font(.subheadline)
                HStack {
                    ForEach(renderer.eventIDs, id: \.self) { code in
                        Button(String(code)) { controls.eventCounts[code - 292] += 1 }
                            .buttonStyle(.bordered)
                    }
                }
            }
        }.previewPanel()
    }

    @ViewBuilder private var pageOptions: some View {
        switch controls.page {
        case 4:
            Toggle("暂停模拟音乐", isOn: $controls.musicPaused)
        case 6:
            option("消息列表", selection: $controls.message, values: ["无消息", "胎压提示", "边撑提醒"])
        case 7:
            Toggle("模拟导航中", isOn: $controls.guiding)
            if controls.guiding {
                option("指引", selection: $controls.turn, values: ["左转", "右转", "左前方", "右前方", "左后方", "右后方", "掉头", "直行", "到达目的地"])
                HStack {
                    Text("路口")
                    Slider(value: $controls.distance, in: 0...2000, step: 50).accessibilityLabel("路口距离")
                    Text("\(Int(controls.distance)) m").monospacedDigit()
                }
            }
        case 9:
            settingsOptions
        default: EmptyView()
        }
    }

    private var settingsOptions: some View {
        let choices = [0...8, 9...13, 0...0, 14...19][controls.category]
        return VStack(spacing: 8) {
            option("设置分类", selection: Binding(get: { controls.category }, set: { value in
                controls.category = value
                controls.row = [0, 9, 0, 14][value]
            }), values: ["车辆控制", "声光与屏幕", "设备信息", "仪表设置"])
            if choices.count > 1 {
                Stepper("第 \(controls.row - choices.lowerBound + 1) 项", value: $controls.row, in: choices)
                Button("模拟按下确认键") { controls.editPulse += 1 }
            }
            Text("按主题的参考菜单预览，实际仪表选项随车型变化。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

private extension View {
    func previewPanel() -> some View {
        padding().background(Color(uiColor: .secondarySystemGroupedBackground),
                             in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

private struct PreviewCanvas: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
