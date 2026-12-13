import SwiftUI
import WebKit

enum GatedModelAccessStatus: Equatable {
    case approved, tokenRequired, restricted(String), unavailable

    init(response: HTTPURLResponse) {
        switch response.statusCode {
        case 200..<300: self = .approved
        case 401: self = .tokenRequired
        case 403:
            self = .restricted(response.value(forHTTPHeaderField: "X-Error-Message") ?? "")
        default: self = .unavailable
        }
    }

    var message: String {
        switch self {
        case .approved: String(localized: "Access confirmed. You can download this model.")
        case .tokenRequired: String(localized: "Add the approved account’s Hugging Face token in Developer, then check access.")
        case .restricted(let detail):
            detail.isEmpty ? String(localized: "This account does not yet have access to the model.") : detail
        case .unavailable: String(localized: "Couldn’t check access. Try again.")
        }
    }
}

struct GatedModelAccessSheet: View {
    let modelURL: URL
    let token: String?
    @Environment(\.dismiss) private var dismiss
    @State private var checkID: UUID?
    @State private var status: GatedModelAccessStatus?
    @State private var checking = false
    @State private var pageError: String?
    @State private var reloadID = UUID()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Request model access").font(.headline)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text(modelURL.absoluteString).font(.caption).textSelection(.enabled)
            if let pageError {
                HStack {
                    Text(pageError)
                    Button("Retry") { self.pageError = nil; reloadID = UUID() }
                }
            }
            PublisherAccessPage(url: modelURL) { pageError = $0 }
                .id(reloadID)
            HStack {
                Button("Check download access") { checkID = UUID() }.disabled(checking)
                if checking { ProgressView().controlSize(.small) }
                if let status { Text(status.message).font(.callout).textSelection(.enabled) }
            }
        }
        .padding(16)
        .frame(minWidth: 560, idealWidth: 700, minHeight: 420, idealHeight: 600)
        .task(id: checkID) {
            guard checkID != nil else { return }
            guard let token, !token.isEmpty else { status = .tokenRequired; return }
            checking = true
            defer { checking = false }
            var endpoint = URL(string: "https://huggingface.co/api/models")!
            endpoint.append(path: modelURL.pathComponents.dropFirst().joined(separator: "/"))
            endpoint.append(path: "auth-check")
            var request = URLRequest(url: endpoint)
            request.timeoutInterval = 15
            HuggingFaceAuthentication.authorize(&request, token: token)
            do {
                let (_, response) = try await URLSession.shared.data(for: request)
                guard !Task.isCancelled else { return }
                status = (response as? HTTPURLResponse).map(GatedModelAccessStatus.init) ?? .unavailable
            } catch {
                if !Task.isCancelled { status = .unavailable }
            }
        }
    }
}

/// The publisher renders its own consent form. Web sign-in stays separate from the download token.
private struct PublisherAccessPage: NSViewRepresentable {
    let url: URL
    let onError: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onError: onError) }
    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator
        web.load(URLRequest(url: url))
        return web
    }
    func updateNSView(_ view: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate {
        let onError: (String) -> Void
        init(onError: @escaping (String) -> Void) { self.onError = onError }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            guard let url = action.request.url, url.scheme == "https" else {
                decisionHandler(.cancel)
                return
            }
            if action.targetFrame?.isMainFrame != false, url.host?.lowercased() != "huggingface.co" {
                onError(String(localized: "Use the Hugging Face sign-in form to request access here."))
                decisionHandler(.cancel)
                return
            }
            if action.targetFrame == nil {
                decisionHandler(.cancel)
                webView.load(action.request)
            } else {
                decisionHandler(.allow)
            }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
            if (error as NSError).code != NSURLErrorCancelled { onError(error.localizedDescription) }
        }
    }
}
