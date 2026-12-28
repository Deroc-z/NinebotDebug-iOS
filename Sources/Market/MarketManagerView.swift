import SwiftUI
import UniformTypeIdentifiers

/// Operations below only affect copies in the app's library. The installed
/// instrument and the original files selected in Files are never modified.
struct MarketManagerView: View {
    let library: MarketLibrary
    let catalog: [MarketTheme]
    @Binding var saved: Set<String>
    let choose: (NTMFile) -> Void
    @State private var personal: [PersonalTheme] = []
    @State private var mine = true
    @State private var checked = Set<String>()
    @State private var picker = false
    @State private var confirmRemoval = false
    @State private var submit = false
    @State private var notice = ""
    @State private var busy = false
    @State private var loaded: Opened?
    @State private var shared: Share?
    @State private var exportFolder: URL?
    @Environment(\.dismiss) private var dismiss

    private struct Opened: Identifiable {
        let id = UUID()
        let file: NTMFile
    }
    private struct Share: Identifiable {
        let id = UUID()
        let files: [URL]
    }
    private var downloadable: [MarketTheme] { catalog.filter { $0.bundled == nil } }
    private var selected: [PersonalTheme] { personal.filter { checked.contains($0.id) } }
    private var availableIDs: Set<String> {
        mine ? Set(personal.map(\.id)) : Set(downloadable.map(\.sha256))
    }
    private var removeIDs: Set<String> { mine ? checked : checked.intersection(saved) }
    private var pending: [MarketTheme] { downloadable.filter { checked.contains($0.sha256) && !saved.contains($0.sha256) } }

    var body: some View {
        NavigationView {
            List {
                Section {
                    Picker("文件来源", selection: $mine) {
                        Text("我的导入").tag(true)
                        Text("市场下载").tag(false)
                    }.pickerStyle(.segmented)
                    if mine {
                        Button { picker = true } label: { Label("批量导入 .ntm", systemImage: "folder.badge.plus") }
                    }
                    if !availableIDs.isEmpty {
                        HStack {
                            Button(checked == availableIDs ? "取消全选" : "全选") {
                                checked = checked == availableIDs ? [] : availableIDs
                            }
                            Spacer()
                            Text("已选 \(checked.count) 项").foregroundStyle(.secondary)
                        }
                    }
                    if busy { ProgressView() }
                    if !notice.isEmpty { Text(verbatim: notice).font(.footnote).foregroundStyle(.secondary) }
                } footer: {
                    Text(mine ? "每次最多导入 32 个文件。点主题名预览，勾选后可分享原件、投稿或移除本机副本。" :
                         "批量下载会逐个核对目录哈希和主题校验值。移除本机副本不影响仪表槽位。")
                }
                if !checked.isEmpty { actions }
                if mine {
                    ForEach(personal) { theme in
                        HStack {
                            check(theme.id)
                            Button {
                                read(theme, preview: true)
                            } label: {
                                VStack(alignment: .leading) {
                                    Text(verbatim: theme.name).lineLimit(2)
                                    Text(verbatim: "\(theme.slug) · \(theme.id.prefix(8))")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Button("选用") { read(theme, preview: false) }
                        }.buttonStyle(.borderless)
                    }
                } else {
                    ForEach(downloadable) { theme in
                        Button { toggle(theme.sha256) } label: {
                            HStack {
                                Image(systemName: checked.contains(theme.sha256) ? "checkmark.circle.fill" : "circle")
                                Text(verbatim: theme.name).foregroundStyle(.primary)
                                Spacer()
                                if saved.contains(theme.sha256) {
                                    Image(systemName: "checkmark.icloud").accessibilityLabel("已下载").foregroundStyle(.green)
                                } else { Text(theme.sizeText).font(.caption).foregroundStyle(.secondary) }
                            }
                        }
                    }
                }
            }
            .disabled(busy)
            .navigationTitle("本机主题管理")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() }.disabled(busy) } }
            .onChange(of: mine) { _ in checked = []; notice = "" }
            .fileImporter(isPresented: $picker, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                switch result {
                case .success(let urls): importFiles(urls)
                case .failure: notice = "无法打开文件，请重试。"
                }
            }
            .confirmationDialog("移除所选的 \(removeIDs.count) 个本机副本？", isPresented: $confirmRemoval, titleVisibility: .visible) {
                Button("移除本机副本", role: .destructive) { remove() }
                Button("取消", role: .cancel) {}
            }
            .sheet(item: $loaded) { current in NTMPreviewView(data: current.file.data, name: current.file.name) }
            .sheet(item: $shared, onDismiss: cleanExport) { share in MarketActivity(items: share.files) }
            .sheet(isPresented: $submit) { MarketContributionView(themes: selected, library: library) }
        }
        .navigationViewStyle(.stack)
        .interactiveDismissDisabled(busy)
        .task { await reload() }
    }

    private var actions: some View {
        Section {
            if mine {
                Button { share() } label: { Label("分享选中的文件", systemImage: "square.and.arrow.up") }
                    .disabled(checked.count > 32)
                Button { submit = true } label: { Label("提交原创主题（最多 5 项）", systemImage: "person.2") }
                    .disabled(checked.count > 5)
            } else {
                Button("下载并校验 \(pending.count) 项") { download() }.disabled(pending.isEmpty)
            }
            Button("移除本机副本 \(removeIDs.count) 项", role: .destructive) { confirmRemoval = true }
                .disabled(removeIDs.isEmpty)
        }
    }

    private func check(_ id: String) -> some View {
        Button { toggle(id) } label: {
            Image(systemName: checked.contains(id) ? "checkmark.circle.fill" : "circle").frame(minWidth: 32, minHeight: 44)
        }.accessibilityLabel(checked.contains(id) ? "取消选择" : "选择")
    }

    private func toggle(_ id: String) {
        if !checked.insert(id).inserted { checked.remove(id) }
    }

    @MainActor private func reload() async {
        do { personal = try await library.personalThemes() }
        catch { notice = "本机主题目录读取失败。" }
        saved = await library.downloaded(catalog)
    }

    private func read(_ theme: PersonalTheme, preview: Bool) {
        busy = true
        Task {
            defer { busy = false }
            do {
                let file = try await library.openPersonal(theme)
                if preview { loaded = Opened(file: file) }
                else { choose(file) }
            } catch { notice = error.localizedDescription }
        }
    }

    private func importFiles(_ urls: [URL]) {
        guard !urls.isEmpty, urls.count <= 32 else { notice = "一次请选择 1 至 32 个 .ntm 文件。"; return }
        busy = true
        Task {
            defer { busy = false }
            var failure = 0
            var imported = Set<String>()
            for url in urls {
                do { imported.insert(try await library.addPersonal(url).id) }
                catch { failure += 1 }
            }
            notice = "校验通过 \(imported.count) 个不同主题，跳过 \(failure) 个无效或无法读取的文件。"
            await reload()
            checked = imported.intersection(availableIDs)
        }
    }

    private func remove() {
        busy = true
        Task {
            defer { busy = false }
            var removed = Set<String>()
            if mine {
                for item in selected {
                    do { try await library.removePersonal(item); removed.insert(item.id) } catch { continue }
                }
            } else {
                for item in downloadable where removeIDs.contains(item.sha256) {
                    do { try await library.remove(item); removed.insert(item.sha256) } catch { continue }
                }
            }
            notice = "已移除 \(removed.count) 项，失败 \(removeIDs.subtracting(removed).count) 项。"
            checked.subtract(removed)
            await reload()
        }
    }

    private func download() {
        let entries = pending
        busy = true
        Task {
            defer { busy = false }
            var failed = Set<String>()
            for (index, theme) in entries.enumerated() {
                notice = "正在校验 \(index + 1)/\(entries.count)　\(theme.name)"
                do {
                    _ = try await library.load(theme)
                    saved.insert(theme.sha256)
                } catch { failed.insert(theme.sha256) }
            }
            checked = failed
            notice = "下载成功 \(entries.count - failed.count) 项，失败 \(failed.count) 项。"
        }
    }

    private func share() {
        busy = true
        Task {
            defer { busy = false }
            do {
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                exportFolder = folder
                var files = [URL]()
                for item in selected {
                    let data = try await library.openPersonal(item).data
                    let url = folder.appendingPathComponent("\(files.count + 1)-\(item.shareName)")
                    try data.write(to: url, options: .atomic)
                    files.append(url)
                }
                shared = Share(files: files)
            } catch { cleanExport(); notice = "无法导出，请核对文件。" }
        }
    }

    private func cleanExport() {
        if let folder = exportFolder { try? FileManager.default.removeItem(at: folder) }
        exportFolder = nil
    }
}
