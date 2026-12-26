import ImageIO
import Photos
import SwiftUI
import UniformTypeIdentifiers
import WebKit
import FileManagerCore

// Pictures of a page, fetched with its own cookies and saved or copied as the website sent them.

extension BrowserModel {
    /// Read only this tab's profile. A serial delegate appends Data chunks off the
    /// UI thread; neither an absent Content-Length nor a compressed response can
    /// grow past the cap. Cell previews never reserve the 64 MiB export budget.
    func imageData(_ url: URL, tab: UUID, page: URL?, preview: Bool = false) async throws -> Data {
        guard browsingAvailable, let view = views[tab] else { throw CancellationError() }
        let maximum = (preview ? 12 : 64) * 1_048_576
        let gate = imageGate
        try await gate.acquire(urgent: !preview)
        defer { Task { await gate.release() } }
        try Task.checkCancellation()
        guard browsingAvailable, views[tab] === view else { throw CancellationError() }
        if url.scheme?.lowercased() == "data" {
            let result = try await Self.inlineImage(url, maximum: maximum)
            try Task.checkCancellation()
            guard browsingAvailable, views[tab] === view else { throw CancellationError() }
            return result
        }
        guard Self.allowed(url), let store = dataStore(forTab: tab)?.httpCookieStore else { throw FMError.invalidData }
        let cookies = await Self.cookies(from: store)
        try Task.checkCancellation()
        guard browsingAvailable, views[tab] === view else { throw CancellationError() }
        let client = imageHTTP ?? BoundedHTTPClient(cookies: [])
        imageHTTP = client
        let context = DownloadContext(page: page, userAgent: userAgents[tab])
        let (data, response) = try await client.image(URLRequest(url: url), maximum: maximum, cookies: cookies, context: context)
        try Task.checkCancellation()
        guard browsingAvailable, views[tab] === view else { throw CancellationError() }
        guard (200..<300).contains(response.statusCode) else { throw FMError.invalidData }
        return data
    }

    private nonisolated static func inlineImage(_ url: URL, maximum: Int) async throws -> Data {
        let text = url.absoluteString
        guard text.utf8.count <= min(48 * 1_048_576, maximum * 2),
              let comma = text.firstIndex(of: ","), text[..<comma].lowercased().hasPrefix("data:image/"),
              text[..<comma].lowercased().hasSuffix(";base64") else { throw FMError.invalidData }
        let raw = text[text.index(after: comma)...]
        let base64 = raw.contains("%") ? String(raw).removingPercentEncoding : String(raw)
        guard let base64, let data = Data(base64Encoded: base64), !data.isEmpty, data.count <= maximum else { throw FMError.invalidData }
        return data
    }

    private nonisolated static func originalImageType(_ data: Data) async throws -> String {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0, let type = CGImageSourceGetType(source) as String?,
              UTType(type)?.conforms(to: .image) == true else { throw FMError.invalidData }
        return type
    }

    /// No external write is admitted after the tab closes or the private vault
    /// locks, including if a Photos authorization dialog completed in between.
    @discardableResult func exportImage(_ url: URL, tab: UUID, page: URL?,
                                        prepare: @escaping @MainActor () async throws -> Void = {},
                                        submit: @escaping @MainActor (Data, String) async throws -> Void,
                                        success: String? = nil) -> Task<Void, Never>? {
        guard browsingAvailable, let view = views[tab] else { return nil }
        guard imageExports.count < 4 else { error = "Finish the current image exports before starting another."; return nil }
        let id = UUID()
        let task = Task { [weak self, weak view] in
            defer { self?.imageExports[id] = nil }
            do {
                try Task.checkCancellation()
                try await prepare()
                try Task.checkCancellation()
                guard let self, let view, self.browsingAvailable, self.views[tab] === view else { return }
                let data = try await self.imageData(url, tab: tab, page: page)
                let type = try await Self.originalImageType(data)
                try Task.checkCancellation()
                guard self.browsingAvailable, self.views[tab] === view else { return }
                try await submit(data, type)
                if let success, self.browsingAvailable, self.views[tab] === view {
                    self.showBanner(tab, BrowserBanner(title: success, symbol: "photo.badge.checkmark"))
                }
            } catch {
                if !Task.isCancelled, let self, let view, self.browsingAvailable, self.views[tab] === view {
                    self.error = "Image export stopped: " + error.localizedDescription
                }
            }
        }
        imageExports[id] = (tab, task)
        return task
    }

    func cancelImageExports(in tab: UUID? = nil) {
        for (id, item) in imageExports where tab == nil || item.tab == tab {
            item.task.cancel(); imageExports[id] = nil
        }
    }

    func saveImageToPhotos(_ url: URL, tab: UUID, page: URL?) {
        exportImage(url, tab: tab, page: page, prepare: {
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else {
                throw FMError.unsupported("Allow File Manager to add photos in Settings › Privacy › Photos, then try again.")
            }
        }, submit: { data, _ in
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: nil)
            }
        }, success: "Saved to Photos.")
    }

    func copyImage(_ url: URL, tab: UUID, page: URL?) {
        exportImage(url, tab: tab, page: page, submit: { data, type in
            // Keep animated and high-resolution originals; no UIImage rasterization.
            UIPasteboard.general.setData(data, forPasteboardType: type)
        })
    }
}
