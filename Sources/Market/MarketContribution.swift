import SwiftUI
import Security
import WebKit

struct MarketContribution {
    struct Form {
        var author = ""
        var description = ""
        var version = "1.0"
        var firmware = "1.7.0"
        var original = false

        var valid: Bool {
            func filled(_ text: String, _ count: Int) -> Bool {
                !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && text.count <= count
                    && text.rangeOfCharacter(from: .controlCharacters) == nil
            }
            return filled(author, 64) && filled(version, 32) && filled(firmware, 32)
                && description.count <= 500 && original
        }
    }

    struct Receipt: Decodable {
        let ok: Bool
        let id, slug, ownerToken, manageToken, managementToken: String?
    }

    private static let market = MarketSource.submissions.bases[0]

    private static func key(for slug: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "NinebotDebug.ThemeMarket.Ownership",
         kSecAttrAccount as String: slug.lowercased()]
    }

    private static func token(for slug: String) throws -> String? {
        var query = key(for: slug)
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let value = result as? Data, let token = String(data: value, encoding: .utf8),
              !token.isEmpty else { throw NTMFile.Failure("钥匙串不可用，已停止投稿。") }
        return token
    }

    private static func save(_ token: String, for slug: String) -> Bool {
        let query = key(for: slug)
        let data: [String: Any] = [kSecValueData as String: Data(token.utf8),
                                  kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        let status = SecItemAdd(query.merging(data) { _, rhs in rhs } as CFDictionary, nil)
        return status == errSecSuccess || (status == errSecDuplicateItem &&
            SecItemUpdate(query as CFDictionary, data as CFDictionary) == errSecSuccess)
    }

    let theme: PersonalTheme
    let title: String
    let preview: Data

    // Multipart fields mirror the MiOSFlasher community market. Never attach
    // vehicle data, the local file path or the user's original filename.
    func request(file: NTMFile, form: Form, token: String?) throws -> URLRequest {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard form.valid, !name.isEmpty, name.count <= 64, theme.validSlug,
              name.rangeOfCharacter(from: .controlCharacters) == nil,
              preview.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]), preview.count <= 1_048_576,
              sha256Hex(file.data) == theme.id else { throw NTMFile.Failure("请核对主题、作者、预览图及原创声明。") }
        let boundary = "NinebotDebug-" + UUID().uuidString
        var body = Data()
        func append(_ value: String) { body.append(contentsOf: value.utf8) }
        func field(_ key: String, _ value: String) {
            append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(key)\"\r\n\r\n\(value)\r\n")
        }
        func asset(_ key: String, _ filename: String, _ type: String, _ bytes: Data) {
            append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(key)\"; filename=\"\(filename)\"\r\nContent-Type: \(type)\r\n\r\n")
            body.append(bytes)
            append("\r\n")
        }
        field("name", name)
        field("author", form.author.trimmingCharacters(in: .whitespaces))
        field("description", form.description)
        field("slug", theme.slug)
        field("version", form.version)
        field("firmware", form.firmware)
        field("license", "原创投稿")
        field("sha256", theme.id)
        field("size", String(file.data.count))
        field("originalDeclaration", "1")
        var request = URLRequest(url: Self.market.appendingPathComponent("submit"))
        if let token {
            guard token.utf8.count < 2048, token.utf8.allSatisfy({ (33...126).contains($0) }) else {
                throw NTMFile.Failure("本机管理令牌格式异常。")
            }
            field("ownerToken", token)
            request.setValue(token, forHTTPHeaderField: "X-Owner-Token")
        }
        asset("theme", theme.shareName, "application/octet-stream", file.data)
        asset("preview", "preview.png", "image/png", preview)
        append("--\(boundary)--\r\n")
        request.httpMethod = "POST"
        request.httpBody = body
        request.timeoutInterval = 60
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        return request
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static func submit(_ items: [Self], form: Form, library: MarketLibrary) async -> String {
        guard !items.isEmpty, items.count <= 5, form.valid,
              Set(items.map { $0.theme.slug.lowercased() }).count == items.count else {
            return "请核对资料，同一批投稿的主题 ID 不能重复。"
        }
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 80
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        func fetch(_ request: URLRequest) async throws -> Data {
            let (stream, response) = try await session.bytes(for: request)
            defer { stream.task.cancel() }
            guard let http = response as? HTTPURLResponse, response.url == request.url,
                  (200...299).contains(http.statusCode), http.expectedContentLength <= 65536 else {
                throw NTMFile.Failure("服务未确认请求，请先检查市场记录。")
            }
            var value = Data()
            for try await byte in stream {
                guard value.count < 65536 else { throw NTMFile.Failure("服务响应过大。") }
                value.append(byte)
            }
            return value
        }
        do {
            let url = market.deletingLastPathComponent().appendingPathComponent("config.json")
            let data = try await fetch(URLRequest(url: url))
            struct Switch: Decodable { struct Market: Decodable { let submitEnabled: Bool }; let market: Market }
            struct Config: Decodable { let config: Switch }
            let decoder = JSONDecoder()
            let settings = (try? decoder.decode(Config.self, from: data).config) ?? (try? decoder.decode(Switch.self, from: data))
            guard settings?.market.submitEnabled == true else { return "投稿服务未开放或配置不可用，未发送主题。" }
        } catch { return "无法确认社区投稿开关，未发送主题。" }
        var sent = 0
        do {
            for item in items {
                try Task.checkCancellation()
                let slug = item.theme.slug
                let file = try await library.openPersonal(item.theme)
                let req = try item.request(file: file, form: form, token: token(for: slug))
                let receipt = try JSONDecoder().decode(Receipt.self, from: await fetch(req))
                guard receipt.ok, (receipt.id ?? receipt.slug ?? slug) == slug else {
                    return "已确认 \(sent) 项，\(slug) 未获确认。已停止，请先查看社区记录。"
                }
                sent += 1
                if let value = receipt.ownerToken ?? receipt.manageToken ?? receipt.managementToken,
                   !value.isEmpty, !save(value, for: slug) {
                    return "已提交 \(sent) 项，但 \(slug) 的管理令牌写入钥匙串失败，请联系社区维护者。"
                }
            }
            return "服务已确认 \(sent) 项投稿，上架状态以社区列表为准。"
        } catch {
            return "已确认 \(sent) 项。其余投稿已停止，请检查账户、网络和社区记录，避免重复提交。"
        }
    }

    @MainActor static func prepare(_ theme: PersonalTheme, library: MarketLibrary) async throws -> Self {
        guard theme.validSlug else { throw NTMFile.Failure("投稿要求包内 ID 为 1 至 19 个英文字母、数字、下划线或连字符。") }
        let file = try await library.openPersonal(theme)
        let renderer = NTMPreviewRenderer()
        renderer.webView.frame = CGRect(x: 0, y: 0, width: 854, height: 480)
        renderer.start(file.data, controls: NTMPreviewControls(playing: false))
        while renderer.status == .loading { try await Task.sleep(nanoseconds: 30_000_000) }
        guard case .ready = renderer.status else { throw NTMFile.Failure("主题无法预览，已停止投稿。") }
        let result = try await renderer.webView.callAsyncJavaScript(
            "return document.getElementById('screen').toDataURL('image/png').split(',')[1]",
            arguments: [:], in: nil, contentWorld: .defaultClient)
        guard let encoded = result as? String, let png = Data(base64Encoded: encoded), png.count <= 1_048_576 else {
            throw NTMFile.Failure("未能生成 1 MiB 以内的主题封面。")
        }
        return Self(theme: theme, title: theme.name, preview: png)
    }
}

struct MarketContributionView: View {
    let themes: [PersonalTheme]
    let library: MarketLibrary
    @State private var items: [MarketContribution] = []
    @State private var form = MarketContribution.Form()
    @State private var name = ""
    @State private var notice = ""
    @State private var confirm = false
    @State private var busy = false
    @State private var finished = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            Form {
                Section {
                    if items.count != themes.count && notice.isEmpty {
                        ProgressView("本机生成封面 \(items.count)/\(themes.count)")
                    }
                    ForEach(items, id: \.theme.id) { item in
                        HStack {
                            if let image = UIImage(data: item.preview) {
                                Image(uiImage: image).resizable().scaledToFit().frame(width: 104)
                            }
                            VStack(alignment: .leading) {
                                Text(verbatim: item.title)
                                Text(verbatim: item.theme.slug).foregroundStyle(.secondary).font(.caption)
                            }
                        }
                    }
                    if themes.count == 1 { TextField("主题名称", text: $name) }
                    TextField("作者名", text: $form.author)
                    TextField("简介（可选）", text: $form.description)
                    HStack { Text("主题版本"); TextField("版本", text: $form.version).multilineTextAlignment(.trailing) }
                    HStack { Text("适用 MiOS 版本"); TextField("适用版本", text: $form.firmware).multilineTextAlignment(.trailing) }
                } footer: {
                    Text("单项名称及作者最多 64 字，简介最多 500 字，版本最多 32 字。批量投稿共用作者、简介及版本。请留意社区投稿频率限制。")
                }
                Section {
                    Toggle("我确认拥有这些原创主题的发布权", isOn: $form.original)
                    if !notice.isEmpty { Text(notice).foregroundStyle(.secondary) }
                    if busy {
                        ProgressView("正在投稿，请勿退出…")
                    } else if !finished {
                        Button("确认投稿内容") { confirm = true }
                            .disabled(!form.valid || items.count != themes.count || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || name.count > 64)
                    }
                } footer: {
                    Text("将公开提交原始主题文件、模拟封面及所填资料至 ntm-theme-market.boos6.workers.dev。若更新自己的同 ID 投稿，仅向该站附上本机钥匙串保存的管理令牌。")
                }
            }
            .disabled(busy || finished)
            .navigationTitle("提交原创主题")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) {
                Button("完成") { dismiss() }.disabled(busy)
            } }
            .confirmationDialog("向 MiOS 社区公开提交 \(themes.count) 个主题？", isPresented: $confirm, titleVisibility: .visible) {
                Button("公开投稿", role: .destructive) {
                    busy = true
                    let batch = items.count == 1 ? [MarketContribution(theme: items[0].theme, title: name, preview: items[0].preview)] : items
                    Task {
                        notice = await MarketContribution.submit(batch, form: form, library: library)
                        finished = true
                        busy = false
                    }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("同 ID 的旧投稿可能被更新。请核对封面、作者和发布权限，勿填写车辆或个人隐私信息。")
            }
        }
        .navigationViewStyle(.stack)
        .interactiveDismissDisabled(busy)
        .task {
            guard let first = themes.first, !themes.isEmpty, themes.count <= 5,
                  Set(themes.map { $0.slug.lowercased() }).count == themes.count else {
                notice = "请选择 1 至 5 个不同 ID 的原创主题。"
                return
            }
            name = first.name
            do {
                for theme in themes {
                    try Task.checkCancellation()
                    items.append(try await MarketContribution.prepare(theme, library: library))
                }
            } catch { notice = error.localizedDescription }
        }
    }
}
