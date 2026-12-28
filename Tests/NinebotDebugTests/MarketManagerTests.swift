import XCTest
import WebKit
@testable import NinebotDebug

final class MarketManagerTests: XCTestCase {
    private var seed: [MarketTheme] {
        get throws { try MarketCatalog.decode(MarketCatalog.seed("index")) }
    }

    func testShareMatchesOnlyPinnedCatalogSourceAndDigest() throws {
        let rows = try seed
        let first = try XCTUnwrap(rows.first)
        let link = try XCTUnwrap(first.catalogShareLink).absoluteString
        XCTAssertEqual(MarketTheme.match(link, in: rows)?.id, first.id)
        XCTAssertNil(MarketTheme.match(link, in: []))
        XCTAssertNil(MarketTheme.match(link + "&sha256=" + first.sha256, in: rows))
        XCTAssertNil(MarketTheme.match(link.replacingOccurrences(of: first.sha256, with: String(repeating: "0", count: 64)), in: rows))
        XCTAssertNil(MarketTheme.match(link.replacingOccurrences(of: "raw.githubusercontent.com", with: "example.org"), in: rows))
        XCTAssertNil(MarketCatalog.featured.first(where: \.isLocal)?.catalogShareLink)
    }

    func testQRRoundTripWithoutExternalRequests() throws {
        let theme = try XCTUnwrap(seed.first)
        let link = try XCTUnwrap(theme.catalogShareLink)
        let png = try XCTUnwrap(MarketQR.image(link)?.pngData())
        let target = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: target) }
        try png.write(to: target)
        XCTAssertEqual(MarketQR.read(target), link.absoluteString)
    }

    func testPersonalImportIsDeduplicatedAndRemovalOnlyTouchesCopy() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let lib = MarketLibrary(directory: temp)
        let source = try XCTUnwrap(seed.first?.bundled)
        let bytes = try Data(contentsOf: source)
        let first = try await lib.addPersonal(source)
        let second = try await lib.addPersonal(source)
        XCTAssertEqual(first.id, second.id)
        let stored = try await lib.personalThemes()
        XCTAssertEqual(stored.map(\.id), [first.id])
        let item = try await lib.openPersonal(first)
        XCTAssertEqual(item.data, bytes)
        try await lib.removePersonal(first)
        let remaining = try await lib.personalThemes()
        XCTAssertTrue(remaining.isEmpty)
        XCTAssertEqual(try Data(contentsOf: source), bytes)
    }

    @MainActor
    func testSubmissionRendersLocalCoverAndRequiresConsentNoNetwork() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let library = MarketLibrary(directory: temp)
        let personal = try await library.addPersonal(XCTUnwrap(seed.first?.bundled))
        let file = try await library.openPersonal(personal)
        let draft = try await MarketContribution.prepare(personal, library: library)
        let image = try XCTUnwrap(UIImage(data: draft.preview))
        XCTAssertEqual(image.size.width, 854)
        XCTAssertEqual(image.size.height, 480)
        var form = MarketContribution.Form()
        form.author = "测试"
        XCTAssertThrowsError(try draft.request(file: file, form: form, token: nil))
        form.original = true
        let request = try draft.request(file: file, form: form, token: nil)
        XCTAssertEqual(request.url?.absoluteString, "https://ntm-theme-market.boos6.workers.dev/market/submit")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertNil(request.value(forHTTPHeaderField: "X-Owner-Token"))
        XCTAssertNil(request.value(forHTTPHeaderField: "X-Admin-Token"))
        let body = try XCTUnwrap(request.httpBody)
        XCTAssertNotNil(body.range(of: file.data))
        XCTAssertNotNil(body.range(of: draft.preview))
        XCTAssertNotNil(body.range(of: Data(personal.id.utf8)))
        XCTAssertNil(body.range(of: Data(temp.path.utf8)))
        XCTAssertThrowsError(try draft.request(file: file, form: form, token: "a\r\nname: b"))
        XCTAssertThrowsError(try JSONDecoder().decode(MarketContribution.Receipt.self, from: Data("{}".utf8)))
        let duplicate = await MarketContribution.submit([draft, draft], form: form, library: library)
        XCTAssertTrue(duplicate.contains("不能重复"))
    }

    @MainActor
    func testDockProgramsAndPopupInIsolatedWebKit() async throws {
        let data = try Data(contentsOf: XCTUnwrap(seed.first?.bundled))
        let renderer = NTMPreviewRenderer()
        let web = renderer.webView
        web.frame = CGRect(x: 0, y: 0, width: 854, height: 480)
        var state = NTMPreviewControls(playing: false)
        renderer.start(data, controls: state)
        while renderer.status == .loading { try await Task.sleep(nanoseconds: 30_000_000) }
        XCTAssertEqual(Set(renderer.pages), Set([3, 4, 5, 6, 7, 9]))
        XCTAssertTrue(renderer.hasPopup)
        let check = """
        const calls = [];
        const original = window.NTMVM.NtmVM.prototype.execProg;
        window.NTMVM.NtmVM.prototype.execProg = function(id) {
            calls.push(id);
            return original.apply(this, arguments);
        };
        try { window.preview.update(state); }
        finally { window.NTMVM.NtmVM.prototype.execProg = original; }
        return calls;
        """
        for id in renderer.pages {
            state.page = id
            state.night = true
            state.weather = 12
            state.notification = 1
            let result = try await web.callAsyncJavaScript(check, arguments: ["state": state.arguments], in: nil, contentWorld: .defaultClient)
            XCTAssertEqual(result as? [Int], [1, id, 10])
        }
        state.charge = true
        let result = try await web.callAsyncJavaScript(check, arguments: ["state": state.arguments], in: nil, contentWorld: .defaultClient)
        XCTAssertEqual(result as? [Int], [8])
    }
}
