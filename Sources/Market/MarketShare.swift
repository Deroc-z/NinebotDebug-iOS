import SwiftUI
import CoreImage
import PhotosUI
import UniformTypeIdentifiers

/// MiOSFlasher W3 syntax, restricted to public URLs already in the validated
/// catalog. Pasted links can select a row, never trigger an arbitrary fetch.
extension MarketTheme {
    var catalogShareLink: URL? {
        guard let first = downloadURLs.first else { return nil }
        var components = URLComponents()
        components.scheme = "miosflasher"
        components.host = "theme"
        components.queryItems = [URLQueryItem(name: "url", value: first.absoluteString),
                                 URLQueryItem(name: "sha256", value: sha256),
                                 URLQueryItem(name: "name", value: name)]
            + downloadURLs.dropFirst().map { URLQueryItem(name: "alt", value: $0.absoluteString) }
        return components.url
    }

    static func match(_ text: String, in catalog: [MarketTheme]) -> MarketTheme? {
        guard text.utf8.count <= 4096, let parts = URLComponents(string: text),
              parts.scheme == "miosflasher", parts.host == "theme", parts.user == nil,
              parts.password == nil, parts.port == nil, parts.path.isEmpty, parts.fragment == nil,
              let items = parts.queryItems else { return nil }
        let digests = items.filter { $0.name == "sha256" }, origins = items.filter { $0.name == "url" }
        guard digests.count == 1, origins.count == 1, let hash = digests[0].value?.lowercased(),
              let source = origins[0].value else { return nil }
        return catalog.first { theme in
            theme.sha256 == hash && theme.downloadURLs.contains { $0.absoluteString == source }
        }
    }
}

struct MarketActivity: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

struct CatalogShareView: View {
    let theme: MarketTheme
    let link: URL
    @State private var share = false
    @State private var image: UIImage?

    var body: some View {
        VStack(spacing: 16) {
            Text(verbatim: theme.name).font(.headline)
            if let image {
                Image(uiImage: image).interpolation(.none).resizable().scaledToFit()
                    .frame(maxWidth: 340).padding(12).background(Color.white)
                    .accessibilityLabel("主题分享二维码")
            }
            Text("分享公开下载链接与 SHA-256。对方可在主题市场搜索栏粘贴链接，核对后再下载。")
                .font(.callout).foregroundStyle(.secondary)
            Button {
                share = true
            } label: {
                Label("分享链接", systemImage: "square.and.arrow.up")
            }.buttonStyle(.borderedProminent)
        }
        .padding()
        .navigationTitle("分享主题")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            image = MarketQR.image(link)
        }
        .sheet(isPresented: $share) {
            MarketActivity(items: [link.absoluteString] + (image.map { [$0] } ?? []))
        }
    }
}

enum MarketQR {
    static func image(_ url: URL) -> UIImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(url.absoluteString.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let code = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 6, y: 6)) else { return nil }
        let border = code.extent.insetBy(dx: -24, dy: -24)
        let source = code.composited(over: CIImage(color: .white))
        guard let cg = CIContext().createCGImage(source, from: border) else { return nil }
        return UIImage(cgImage: cg)
    }

    static func read(_ url: URL) -> String? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: 2048,
                  kCGImageSourceCreateThumbnailWithTransform: true
              ] as CFDictionary),
              let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil,
                                        options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]) else { return nil }
        let codes = detector.features(in: CIImage(cgImage: cg)).compactMap { ($0 as? CIQRCodeFeature)?.messageString }
        guard codes.count == 1, let code = codes.first, code.hasPrefix("miosflasher://") else { return nil }
        return code
    }
}

struct MarketCodePicker: UIViewControllerRepresentable {
    let receive: (String?) -> Void

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var options = PHPickerConfiguration()
        options.filter = .images
        options.selectionLimit = 1
        let picker = PHPickerViewController(configuration: options)
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(receive: receive) }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let receive: (String?) -> Void
        init(receive: @escaping (String?) -> Void) { self.receive = receive }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            picker.dismiss(animated: true)
            guard let provider = results.first?.itemProvider else { return }
            provider.loadFileRepresentation(forTypeIdentifier: UTType.image.identifier) { [receive] url, _ in
                let code = url.flatMap(MarketQR.read)
                DispatchQueue.main.async { receive(code) }
            }
        }
    }
}
