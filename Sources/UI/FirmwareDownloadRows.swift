import SwiftUI

struct FirmwareDownloadRows: View {
    @ObservedObject var model: AppModel
    let isTFT: Bool
    let importing: Bool
    @State private var showHistory = false
    @State private var expandedVersions = Set<String>()

    var body: some View {
        let entries = model.firmwareEntries.filter { $0.isTFT == isTFT }
        let history = entries.filter(\.history)
        ForEach(entries.filter { !$0.history }) { item in
            row(item)
        }
        if !history.isEmpty {
            Button {
                withAnimation { showHistory.toggle() }
            } label: {
                HStack {
                    Label("历史版本", systemImage: "clock.arrow.circlepath")
                    Spacer()
                    let cached = history.filter { model.firmwareState($0) == "OK" }.count
                    Text(cached > 0 ? "\(cached) 已下载 · 共 \(history.count)" : "\(history.count) 项")
                        .font(.caption).foregroundStyle(.secondary)
                    Image(systemName: showHistory ? "chevron.up" : "chevron.down").font(.caption)
                }
            }
            .accessibilityIdentifier("firmware.history")
            if showHistory {
                let groups = Dictionary(grouping: history, by: \.version)
                ForEach(groups.keys.sorted { $0.compare($1, options: .numeric) == .orderedDescending }, id: \.self) { version in
                    let rows = groups[version] ?? []
                    if groups.count > 1 {
                        Button {
                            withAnimation {
                                if !expandedVersions.insert(version).inserted { expandedVersions.remove(version) }
                            }
                        } label: {
                            HStack {
                                Text((isTFT ? "TFT" : "DIS") + " v" + version)
                                Spacer()
                                Text("\(rows.count) 项")
                                Image(systemName: expandedVersions.contains(version) ? "chevron.up" : "chevron.down")
                            }.font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    if groups.count == 1 || expandedVersions.contains(version) {
                        ForEach(rows) { item in row(item) }
                    }
                }
            }
        }
    }

    private func row(_ item: FirmwareEntry) -> some View {
        let state = model.firmwareState(item)
        let cached = state != "未下载"
        let downloading = model.firmwareDownloadID == item.id
        let verified = state == "OK"
        let writable = verified && model.authenticated && !item.isBase
        let reason = writable ? item.writeKind.flatMap { model.writeRestriction($0, entry: item) } : nil
        let size = ByteCountFormatter.string(fromByteCount: Int64(item.size), countStyle: .file)
        let version = item.version.isEmpty || item.label.contains(item.version) ? "" : "v\(item.version) · "
        return HStack(spacing: 12) {
            Image(systemName: verified ? "checkmark.circle.fill" : (item.isTFT ? "display" : "cpu"))
                .foregroundStyle(verified ? Color.green : Color.secondary)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.label).font(.subheadline.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
                Text(version + size + (item.thirdParty ? " · 第三方" : "") + (verified ? " · 已校验" : ""))
                    .font(.caption).foregroundStyle(.secondary)
                if let reason {
                    Text(reason).font(.caption).foregroundStyle(.orange)
                } else if state == "校验失败" {
                    Text("校验失败，请重新下载").font(.caption).foregroundStyle(.red)
                }
            }
            Spacer(minLength: 0)
            if downloading || state == "校验中…" {
                ProgressView()
            } else if !verified {
                Button(cached ? "重下" : "下载") { model.downloadFirmware(item) }
                    .buttonStyle(.bordered).disabled(importing || !model.canManageFirmware)
                    .accessibilityIdentifier("firmware.download." + item.kind)
            } else if writable, let kind = item.writeKind {
                Button("写入") { model.requestWrite(kind, entry: item) }
                    .buttonStyle(.bordered).tint(.red)
                    .disabled(reason != nil || importing || !model.isOperationIdle || model.firmwareDownloadID != nil)
            } else {
                Text("已下载").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if cached && !importing && model.canManageFirmware {
                Button { model.removeFirmware(item) } label: {
                    Label("删除", systemImage: "trash")
                }.tint(.red)
                Button { model.updateFirmware(item) } label: {
                    Label("更新", systemImage: "arrow.triangle.2.circlepath")
                }.tint(.blue)
            }
        }
    }
}
