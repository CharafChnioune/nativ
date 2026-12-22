import AppKit
import WebKit

/// Draws a chart or a diagram as a picture, in a web view that is in no window and loads nothing from a network.
@MainActor
final class DocumentVisualRenderer: NSObject, WKNavigationDelegate {
    static let shared = DocumentVisualRenderer()

    /// The page with Mermaid and ECharts, shipped inside the app.
    static var page: URL? {
        Bundle.main.url(forResource: "DocumentStudio", withExtension: nil)?.appendingPathComponent("document.html")
    }

    /// A web view that shows only the bundled page.
    static func makeWebView(delegate: WKNavigationDelegate) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 700, height: 500), configuration: configuration)
        view.navigationDelegate = delegate
        return view
    }

    /// Only the bundled page may load: a link in a diagram leads nowhere.
    static func allows(_ action: WKNavigationAction) -> Bool {
        action.request.url?.isFileURL == true && action.request.url?.lastPathComponent == "document.html"
            && [.other, .reload].contains(action.navigationType)
    }

    private var web: WKWebView?
    private var loading: CheckedContinuation<Void, Error>?
    /// The drawing that is awaited now, with its number: a late answer of an earlier one is ignored.
    private var pending: (number: Int, continuation: CheckedContinuation<WordDocumentWriter.Picture, Error>)?
    private var drawings = 0
    private var last: Task<Void, Never> = Task {}
    private var cache: [String: WordDocumentWriter.Picture] = [:]

    /// The picture of a chart or diagram. Throws the reason when it cannot be drawn, such as a fault in a diagram.
    func picture(for block: DocumentBlock, colors: [String]) async throws -> WordDocumentWriter.Picture {
        let key = String(decoding: (try? JSONEncoder().encode(block)) ?? Data(), as: UTF8.self) + colors.joined()
        if let cached = cache[key] { return cached }
        // One drawing at a time: the page has one place to draw in.
        let previous = last
        let work = Task { @MainActor [self] () throws -> WordDocumentWriter.Picture in
            await previous.value
            return try await draw(block, colors: colors)
        }
        last = Task { _ = try? await work.value }
        let picture = try await work.value
        if cache.count > 60 { cache.removeAll() }
        cache[key] = picture
        return picture
    }

    /// The boxes and connectors of a flowchart as it is drawn, for a drawing in another program.
    func graph(of block: DocumentBlock, colors: [String]) async throws -> VisioWriter.Drawing {
        let previous = last
        let work = Task { @MainActor [self] () throws -> VisioWriter.Drawing in
            await previous.value
            let web = try await loadedWebView()
            let data = try JSONSerialization.jsonObject(with: JSONEncoder().encode(block))
            let result = try await web.callAsyncJavaScript(
                "return await graphOf(block, colors)", arguments: ["block": data, "colors": colors], contentWorld: .page)
            guard let graph = result as? [String: Any] else {
                throw DocumentProblem(String(localized: "The picture could not be drawn."))
            }
            if let error = graph["error"] as? String { throw DocumentProblem(error) }
            return try JSONDecoder().decode(VisioWriter.Drawing.self, from: JSONSerialization.data(withJSONObject: graph))
        }
        last = Task { _ = try? await work.value }
        return try await work.value
    }

    /// The picture, or a refusal after twenty seconds: a diagram that never finishes may not hold up every later one.
    private func draw(_ block: DocumentBlock, colors: [String]) async throws -> WordDocumentWriter.Picture {
        drawings += 1
        let number = drawings
        return try await withCheckedThrowingContinuation { continuation in
            pending = (number, continuation)
            Task { @MainActor in
                do { finish(number, .success(try await render(block, colors: colors))) } catch { finish(number, .failure(error)) }
            }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(20))
                guard pending?.number == number else { return }
                // A page that hangs cannot be used again: the next picture gets a fresh one.
                web = nil
                let problem = DocumentProblem(String(localized: "The picture could not be drawn."))
                loading?.resume(throwing: problem)
                loading = nil
                finish(number, .failure(problem))
            }
        }
    }

    private func finish(_ number: Int, _ result: Result<WordDocumentWriter.Picture, Error>) {
        guard pending?.number == number else { return }
        pending?.continuation.resume(with: result)
        pending = nil
    }

    private func render(_ block: DocumentBlock, colors: [String]) async throws -> WordDocumentWriter.Picture {
        let web = try await loadedWebView()
        let data = try JSONSerialization.jsonObject(with: JSONEncoder().encode(block))
        let result = try await web.callAsyncJavaScript(
            "return await renderVisual(block, colors)", arguments: ["block": data, "colors": colors], contentWorld: .page)
        guard let size = result as? [String: Any] else {
            throw DocumentProblem(String(localized: "The picture could not be drawn."))
        }
        if let error = size["error"] as? String { throw DocumentProblem(error) }
        guard let width = size["width"] as? Int, let height = size["height"] as? Int,
            (1...4_000).contains(width), (1...6_000).contains(height)
        else { throw DocumentProblem(String(localized: "The picture could not be drawn.")) }

        web.setFrameSize(NSSize(width: width, height: height))
        let configuration = WKSnapshotConfiguration()
        configuration.rect = NSRect(x: 0, y: 0, width: width, height: height)
        // Three pixels for each point shown keeps a picture sharp in print. The snapshot counts in screen
        // points, and a Retina screen already doubles them.
        let screenScale = NSScreen.main?.backingScaleFactor ?? 2
        configuration.snapshotWidth = NSNumber(value: Double(width) * 3 / Double(screenScale))
        let image = try await web.takeSnapshot(configuration: configuration)
        guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
            let png = bitmap.representation(using: .png, properties: [:])
        else { throw DocumentProblem(String(localized: "The picture could not be drawn.")) }
        return .init(png: png, width: width, height: height)
    }

    private func loadedWebView() async throws -> WKWebView {
        if let web { return web }
        guard let page = Self.page else {
            throw DocumentProblem(String(localized: "The page that draws charts is missing from the app."))
        }
        let view = Self.makeWebView(delegate: self)
        try await withCheckedThrowingContinuation { continuation in
            loading = continuation
            view.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
        }
        web = view
        return view
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        Self.allows(navigationAction) ? .allow : .cancel
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loading?.resume()
        loading = nil
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        loading?.resume(throwing: error)
        loading = nil
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        loading?.resume(throwing: error)
        loading = nil
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        // The next picture starts a fresh page.
        web = nil
        loading?.resume(throwing: DocumentProblem(String(localized: "The picture could not be drawn.")))
        loading = nil
    }
}
