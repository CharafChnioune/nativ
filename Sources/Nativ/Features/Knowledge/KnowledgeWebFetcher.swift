import Foundation

/// Fetches a public web page for a library, on this Mac and without any service in between.
enum KnowledgeWebFetcher {
    static let maximumBytes = 5 << 20
    static let timeout: TimeInterval = 20

    struct Page: Equatable, Sendable {
        let url: String
        let title: String
        let text: String
    }

    enum Failure: LocalizedError, Equatable {
        case notPublic
        case notAPage
        case tooLarge
        case noText
        case unreachable(String)

        var errorDescription: String? {
            switch self {
            case .notPublic: String(localized: "Only public web addresses (http or https) can be added.")
            case .notAPage: String(localized: "This address does not lead to a web page.")
            case .tooLarge: String(localized: "This page is larger than 5 MB.")
            case .noText: String(localized: "No readable text was found on this page.")
            case .unreachable(let reason): String(localized: "The page could not be fetched: \(reason)")
            }
        }
    }

    static func fetch(_ address: String) async throws -> Page {
        let typed = address.contains("://") ? address : "https://" + address
        guard let normalized = WebReadURLPolicy.normalizedURL(typed), let url = URL(string: normalized) else {
            throw Failure.notPublic
        }
        let (data, response) = try await bytes(from: url, accept: "text/html,application/xhtml+xml,text/plain;q=0.8")

        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw Failure.unreachable(HTTPURLResponse.localizedString(forStatusCode: (response as? HTTPURLResponse)?.statusCode ?? 0))
        }
        let type = (http.mimeType ?? "").lowercased()
        let finalURL = response.url?.absoluteString ?? normalized
        if type == "text/plain" {
            let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw Failure.noText }
            return Page(url: finalURL, title: url.host() ?? finalURL, text: text)
        }
        guard type.isEmpty || type.contains("html") else { throw Failure.notAPage }
        let page = readable(html: data)
        guard page.text.count >= 40 else { throw Failure.noText }
        return Page(url: finalURL, title: page.title.isEmpty ? (url.host() ?? finalURL) : page.title, text: page.text)
    }

    /// Studio attachments use this same bounded, credential-free transfer,
    /// including the address checks on each redirect and the final connection.
    static func bytes(from url: URL, accept: String) async throws -> (Data, URLResponse) {
        guard WebReadURLPolicy.normalizedURL(url.absoluteString) != nil, await isPublic(url) else {
            throw Failure.notPublic
        }
        try Task.checkCancellation()
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.setValue(accept, forHTTPHeaderField: "Accept")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForResource = timeout
        let transfer = Transfer()
        let session = URLSession(configuration: configuration, delegate: transfer, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        return try await transfer.run(request, in: session)
    }

    /// The title and the readable text of an HTML page: navigation, scripts, forms and the like left out.
    /// A tolerant text pass instead of an HTML parser: the system's parser predates HTML5 and keeps the
    /// text of elements it does not know, such as navigation and footers.
    static func readable(html: Data) -> (title: String, text: String) {
        var page = String(decoding: html, as: UTF8.self)
        func first(_ pattern: String, in text: String) -> String? {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]),
                  let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let range = Range(match.range(at: 1), in: text) else { return nil }
            return String(text[range])
        }
        func replace(_ pattern: String, with template: String) {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return }
            page = regex.stringByReplacingMatches(in: page, range: NSRange(page.startIndex..., in: page), withTemplate: template)
        }
        let title = decode(first("<title[^>]*>(.*?)</title>", in: page) ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        replace("<!--.*?-->", with: " ")
        if let main = first("<main\\b[^>]*>(.*)</main>", in: page) ?? first("<body\\b[^>]*>(.*)</body>", in: page) { page = main }
        for tag in skipped {
            replace("<\(tag)\\b[^>]*>.*?</\(tag)\\s*>", with: "\n")
            replace("<\(tag)\\b[^>]*/>", with: " ")
        }
        replace("<li\\b[^>]*>", with: "\n• ")
        replace("</?(?:\(blocks.joined(separator: "|")))\\b[^>]*>|<br\\b[^>]*>", with: "\n")
        replace("<[^>]+>", with: "")
        let lines = decode(page).components(separatedBy: "\n")
            .map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
            .filter { !$0.isEmpty && $0 != "•" }
        return (title, lines.joined(separator: "\n"))
    }

    private static let skipped = [
        "script", "style", "noscript", "nav", "footer", "header", "aside", "form", "svg", "iframe", "template", "button", "select",
        "canvas", "video", "audio", "picture", "figure", "head",
    ]
    private static let blocks = [
        "p", "div", "h1", "h2", "h3", "h4", "h5", "h6", "tr", "section", "article", "blockquote", "pre", "table", "ul", "ol",
        "dl", "dt", "dd", "main", "td", "th", "caption", "li",
    ]

    /// The characters behind HTML entities such as `&amp;` and `&#233;`.
    static func decode(_ text: String) -> String {
        guard text.contains("&") else { return text }
        let named = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ", "euro": "€", "copy": "©",
                     "hellip": "…", "mdash": "—", "ndash": "–", "rsquo": "’", "lsquo": "‘", "rdquo": "”", "ldquo": "“"]
        var result = ""
        var rest = Substring(text)
        while let ampersand = rest.firstIndex(of: "&") {
            result += rest[..<ampersand]
            let tail = rest[rest.index(after: ampersand)...]
            guard let semicolon = tail.prefix(10).firstIndex(of: ";") else {
                result += "&"
                rest = tail
                continue
            }
            let name = String(tail[..<semicolon])
            var character: String?
            if name.hasPrefix("#x") || name.hasPrefix("#X") {
                character = UInt32(name.dropFirst(2), radix: 16).flatMap(Unicode.Scalar.init).map { String(Character($0)) }
            } else if name.hasPrefix("#") {
                character = UInt32(name.dropFirst()).flatMap(Unicode.Scalar.init).map { String(Character($0)) }
            } else {
                character = named[name.lowercased()]
            }
            if let character {
                result += character
                rest = tail[tail.index(after: semicolon)...]
            } else {
                result += "&"
                rest = tail
            }
        }
        return result + rest
    }

    /// Whether every address the name of `url` stands for is public: a public name can point inside the user's network.
    static func isPublic(_ url: URL) async -> Bool {
        guard let host = url.host() else { return false }
        return await Task.detached {
            var hints = addrinfo(ai_flags: 0, ai_family: AF_UNSPEC, ai_socktype: SOCK_STREAM, ai_protocol: 0, ai_addrlen: 0,
                                 ai_canonname: nil, ai_addr: nil, ai_next: nil)
            var list: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo(host, nil, &hints, &list) == 0, let first = list else { return false }
            defer { freeaddrinfo(list) }
            var cursor: UnsafeMutablePointer<addrinfo>? = first
            while let entry = cursor {
                var name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                guard getnameinfo(entry.pointee.ai_addr, entry.pointee.ai_addrlen, &name, socklen_t(name.count), nil, 0, NI_NUMERICHOST) == 0
                else { return false }
                let address = String(cString: name).split(separator: "%").first.map(String.init) ?? ""
                if WebReadURLPolicy.normalizedURL("http://" + (address.contains(":") ? "[\(address)]" : address) + "/") == nil { return false }
                cursor = entry.pointee.ai_next
            }
            return true
        }.value
    }

    /// One download. It stops as soon as the page is larger than `maximumBytes`, refuses redirects to
    /// anything but a public address, and hands over the page only once it is known which address the
    /// connection really went to: a name can be made to point inside the user's network after it was checked.
    private final class Transfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        private var response: URLResponse?
        private var failure: Failure?
        private var transportError: Error?
        private var completed = false
        private var addressesChecked = false
        private var continuation: CheckedContinuation<(Data, URLResponse), Error>?

        func run(_ request: URLRequest, in session: URLSession) async throws -> (Data, URLResponse) {
            let task = session.dataTask(with: request)
            do {
                let result = try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { continuation in
                        lock.withLock { self.continuation = continuation }
                        finishIfReady()
                        task.resume()
                    }
                } onCancel: { task.cancel() }
                try Task.checkCancellation()
                return result
            } catch {
                try Task.checkCancellation()
                throw error
            }
        }

        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest
        ) async -> URLRequest? {
            guard let target = request.url, WebReadURLPolicy.normalizedURL(target.absoluteString) != nil, await isPublic(target) else {
                fail(.notPublic, task)
                return nil
            }
            return request
        }

        func urlSession(
            _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse
        ) async -> URLSession.ResponseDisposition {
            guard response.expectedContentLength <= Int64(maximumBytes) else {
                fail(.tooLarge, dataTask)
                return .cancel
            }
            lock.withLock { self.response = response }
            return .allow
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            let tooLarge = lock.withLock {
                self.data.append(data)
                return self.data.count > maximumBytes
            }
            if tooLarge { fail(.tooLarge, dataTask) }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
            for transaction in metrics.transactionMetrics {
                guard let address = transaction.remoteAddress else { continue }
                let host = address.split(separator: "%").first.map(String.init) ?? address
                if WebReadURLPolicy.normalizedURL("http://" + (host.contains(":") ? "[\(host)]" : host) + "/") == nil {
                    fail(.notPublic, nil)
                }
            }
            lock.withLock { addressesChecked = true }
            finishIfReady()
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            lock.withLock {
                completed = true
                transportError = error
            }
            finishIfReady()
            // Metrics arrive with the completion; should they not, the page is refused rather than trusted.
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let self else { return }
                let waiting = self.lock.withLock { !self.addressesChecked }
                if waiting {
                    self.fail(.notPublic, nil)
                    self.lock.withLock { self.addressesChecked = true }
                    self.finishIfReady()
                }
            }
        }

        private func fail(_ failure: Failure, _ task: URLSessionTask?) {
            lock.withLock { self.failure = self.failure ?? failure }
            task?.cancel()
        }

        private func finishIfReady() {
            let outcome: (CheckedContinuation<(Data, URLResponse), Error>, Result<(Data, URLResponse), Error>)? = lock.withLock {
                guard completed, addressesChecked, let continuation else { return nil }
                self.continuation = nil
                if let failure { return (continuation, .failure(failure)) }
                if let transportError { return (continuation, .failure(Failure.unreachable(transportError.localizedDescription))) }
                guard let response else { return (continuation, .failure(Failure.unreachable(String(localized: "no response")))) }
                return (continuation, .success((data, response)))
            }
            if let (continuation, result) = outcome { continuation.resume(with: result) }
        }
    }
}
