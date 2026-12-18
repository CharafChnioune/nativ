import AppKit
import WebKit

/// The foreground pane's existing WKWebView owns element identity. Keep a separate
/// reference map so a voice observation never invalidates a normal chat tool call.
@MainActor
struct ComputerBrowserPage {
    let scene: ComputerScene
    private let revision: String
    private let identity: Identity

    struct Identity: Equatable {
        let url: URL
        let window: Int
        let foreground: pid_t
        let document: String

        private func matchesLocation(_ url: URL, _ destination: URL) -> Bool {
            func canonical(_ value: URL) -> String {
                guard value.path.isEmpty, var parts = URLComponents(url: value, resolvingAgainstBaseURL: false) else {
                    return value.absoluteString
                }
                parts.path = "/"
                return parts.string ?? value.absoluteString
            }
            return canonical(url) == canonical(destination)
        }

        func matches(_ current: Self, navigation: URL?) -> Bool {
            guard window == current.window, foreground == current.foreground else { return false }
            if let navigation { return matchesLocation(current.url, navigation) }
            return self == current
        }

        @MainActor func waitForNavigation(to destination: URL, in browser: ChatWorkBrowser) async throws {
            // A navigation receipt arrives before WebKit commits. Wait without
            // observing any new document until its approved URL is verifiable.
            for _ in 0..<100 {
                try await Task.sleep(for: .milliseconds(50))
                guard ComputerBrowserPage.visible(browser), browser.webView.window?.windowNumber == window,
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == foreground,
                      browser.errorMessage == nil else { throw ComputerActionError.stale }
                guard !browser.isLoading, !browser.webView.isLoading, let current = browser.webView.url else { continue }
                if matchesLocation(current, destination) { return }
                if !matchesLocation(current, url) { throw ComputerActionError.stale }
            }
            throw ComputerActionError.unavailable
        }
    }

    static func documentID(_ view: WKWebView) async throws -> String {
        // A refresh can load a different document at exactly the same URL.
        let value = try await view.callAsyncJavaScript(
            "return document.__amsiPageID ??= nonce", arguments: ["nonce": UUID().uuidString],
            in: nil, contentWorld: .defaultClient)
        guard let id = value as? String else { throw ComputerActionError.stale }
        return id
    }

    static func identify(_ browser: ChatWorkBrowser) async throws -> Identity {
        let (url, window, foreground) = try check(browser)
        let document = try await documentID(browser.webView)
        guard try check(browser) == (url, window, foreground) else { throw ComputerActionError.stale }
        return Identity(url: url, window: window, foreground: foreground, document: document)
    }

    static func visible(_ browser: ChatWorkBrowser) -> Bool {
        let view = browser.webView
        guard let window = view.window, window.isVisible, !window.isMiniaturized,
              window.occlusionState.contains(.visible), !view.isHiddenOrHasHiddenAncestor,
              !view.visibleRect.isEmpty, !browser.profile.isClearingWebsiteData else { return false }
        return true
    }

    private static func check(_ browser: ChatWorkBrowser) throws -> (URL, Int, pid_t) {
        try Task.checkCancellation()
        guard visible(browser), let window = browser.webView.window, !browser.webView.isLoading,
              !browser.isLoading, browser.errorMessage == nil, let url = browser.webView.url,
              let foreground = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              foreground == ProcessInfo.processInfo.processIdentifier,
              let host = url.host, ComputerSafety.plain(host, limit: 150),
              (try? ChatWorkState.webURL(url.absoluteString)) != nil else { throw ComputerActionError.unavailable }
        guard !ComputerSafety.sensitive((host + url.path).removingPercentEncoding ?? host) else {
            throw ComputerActionError.blocked
        }
        return (url, window.windowNumber, foreground)
    }

    static func observe(_ browser: ChatWorkBrowser, boundTo identity: Identity) async throws -> Self {
        guard try await identify(browser) == identity else { throw ComputerActionError.stale }
        let revision = UUID().uuidString
        let scene = try await inspect(view: browser.webView, host: identity.url.host ?? "", revision: revision)
        guard try await identify(browser) == identity else { throw ComputerActionError.stale }
        return Self(scene: scene, revision: revision, identity: identity)
    }

    func perform(_ command: ComputerCommand, in browser: ChatWorkBrowser) async throws -> URL? {
        guard try await Self.identify(browser) == identity else { throw ComputerActionError.stale }
        return try await Self.apply(command, view: browser.webView, revision: revision)
    }

    static func inspect(view: WKWebView, host: String, revision: String) async throws -> ComputerScene {
        let result = try await view.callAsyncJavaScript(script, arguments: [
            "revision": revision, "action": "observe", "target": "", "text": "",
        ], in: nil, contentWorld: .defaultClient)
        guard let rows = result as? [[String: String]] else { throw ComputerActionError.blocked }
        var scene = ComputerScene(title: "Amsi browser · " + host)
        for row in rows {
            guard let label = row["label"], ComputerSafety.plain(label, limit: 150),
                  !ComputerSafety.sensitive(label), let id = row["id"], let actions = row["actions"] else { continue }
            let keys = (row["keys"] ?? "").split(separator: ",").map(String.init)
            scene.controls.append(ComputerControl(id: id, label: label, actions: actions.split(separator: ",").map(String.init), keys: keys))
        }
        return scene
    }

    @discardableResult
    static func apply(_ command: ComputerCommand, view: WKWebView, revision: String) async throws -> URL? {
        try Task.checkCancellation()
        let result = try await view.callAsyncJavaScript(script, arguments: [
            "revision": revision, "action": command.action, "target": command.target ?? "", "text": command.text ?? "",
        ], in: nil, contentWorld: .defaultClient)
        if ["press", "key"].contains(command.action), let address = result as? String {
            return try ChatWorkState.webURL(address)
        }
        guard result as? Bool == true else { throw ComputerActionError.stale }
        return nil
    }

    // Isolated client world. Never interpolate model output in JavaScript, expose form values,
    // target frames, or reuse a reference after a document/visibility/field change.
    private static let script = #"""
        const blocked = /password|wachtwoord|passcode|passkey|(?:log|sign)[ -]?in|inloggen|aanmelden|authenticat|terminal|shell|console|credit.?card|cc-|one.?time|verificati|verificatio|security.?code|secret|token|\b(?:otp|pin|cvv|cvc|iban|2fa|mfa)\b/i;
        const sensitive = el => blocked.test([el.type, el.id, el.name, el.autocomplete, el.placeholder,
            el.getAttribute('aria-label'), el.labels?.[0]?.innerText, el.form?.action].join(' '));
        const active = el => {
            const r = el.getBoundingClientRect(), style = getComputedStyle(el);
            return el.isConnected && r.width && r.height && style.visibility === 'visible' &&
                style.display !== 'none' && style.opacity !== '0' && !el.closest('[hidden],[inert],[aria-hidden=true]');
        };
        if (blocked.test(document.title) || [...document.querySelectorAll('input,textarea')].some(el => active(el) &&
            (el.type === 'password' || sensitive(el) || getComputedStyle(el).webkitTextSecurity !== 'none' &&
                getComputedStyle(el).webkitTextSecurity))) return false;
        const searchAddress = el => {
            const form = el.form;
            if (!form || form.method !== 'get' || !el.name || !el.value || el.value.length > 512 ||
                blocked.test(el.value) || !['search','text'].includes(el.type) ||
                !(el.type === 'search' || el.name === 'q' || form.getAttribute('role') === 'search') ||
                [...form.elements].some(item => item !== el && item.name)) return null;
            const url = new URL(form.action, location.href);
            if (url.protocol !== 'https:' || url.origin !== location.origin || url.username || url.password) return null;
            url.search = new URLSearchParams([[el.name, el.value]]).toString();
            return url.href;
        };
        const describe = el => {
            if (!active(el) || sensitive(el) || el.matches(':disabled,[aria-disabled=true]') ||
                el.closest('[contenteditable=true],[role=application],.xterm,.monaco-editor,.cm-editor')) return;
            const r = el.getBoundingClientRect();
            const top = document.elementFromPoint(r.left+r.width/2, r.top+r.height/2);
            if (!top || !el.contains(top)) return;
            const input = ['search','text','textarea'].includes(el.type) && el.matches('input,textarea');
            if (input && el.readOnly || el.tagName === 'INPUT' && !input &&
                !['submit','button','checkbox','radio'].includes(el.type)) return;
            if (el.tagName === 'A' && (!['https:', 'http:'].includes(el.protocol) || el.hasAttribute('download')
                    || el.username || el.password || blocked.test(el.pathname))) return;
            if (el.form && (el.form.querySelector('input[type=password],input[type=file]') ||
                el.formAction && blocked.test(el.formAction))) return;
            const label = (el.getAttribute('aria-label') || el.labels?.[0]?.innerText ||
                (input ? '' : el.innerText) || el.placeholder || el.title || '').trim().replace(/\s+/g,' ');
            if (!label || label.length > 100 || blocked.test(label)) return;
            let actions = input ? 'focus' : 'press';
            const keys = [];
            if (input) {
                if (!el.value || (document.activeElement === el && el.selectionStart === el.selectionEnd)) actions += ',type';
                if (el.selectionStart === el.selectionEnd) {
                    if (el.selectionStart > 0) keys.push('left','home');
                    if (el.selectionStart < el.value.length) keys.push('right','end');
                }
                if (searchAddress(el)) keys.push('enter');
                if (keys.length) actions += ',key';
            }
            const state = ['checkbox','radio'].includes(el.type) ? (el.checked ? ' (on)' : ' (off)') : '';
            const name = el.tagName.toLowerCase() + ' ' + label + state + (el.hostname ? ' → ' + el.hostname : '');
            const signature = [name, actions, el.type, el.id, el.name, el.href, el.form?.action, el.formAction, el.target,
                keys, el.selectionStart, el.selectionEnd, el.maxLength, el.form?.method,
                el.getAttribute('onclick'), el.getAttribute('oninput'), el.getAttribute('onfocus'), el.autocomplete,
                el.getAttribute('aria-pressed'), el.getAttribute('aria-expanded'), r.x, r.y, r.width, r.height];
            return {label:name, actions, keys:keys.join(','), signature:JSON.stringify(signature)};
        };
        const prefix = 'b' + revision.slice(0,8) + '-';
        const scrollInfo = el => {
            if (!active(el) || !['auto','scroll'].includes(getComputedStyle(el).overflowY)) return null;
            const r = el.getBoundingClientRect();
            if (!el.contains(document.elementFromPoint(r.left+r.width/2, r.top+r.height/2))) return null;
            const directions = [];
            if (el.scrollTop > 0) directions.push('scroll_up');
            if (el.scrollTop + el.clientHeight < el.scrollHeight - 1) directions.push('scroll_down');
            const label = el.getAttribute('aria-label') || el.tagName.toLowerCase();
            const signature = JSON.stringify([label, directions, r.x, r.y, r.width, r.height, el.scrollTop, el.scrollHeight]);
            return directions.length ? {directions, label, signature} : null;
        };
        if (action === 'observe') {
            const refs = new Map(), rows = [];
            for (const el of document.querySelectorAll('a[href],button,input,textarea,[role=button]')) {
                const state = describe(el);
                if (!state) continue;
                const id = prefix + (rows.length+1);
                refs.set(id, {el, signature:state.signature, value:el.value});
                rows.push({id, label:state.label, actions:state.actions, keys:state.keys});
                if (rows.length === 50) break;
            }
            for (const el of document.querySelectorAll('main,article,[role=region],section[aria-label],div[aria-label]')) {
                const info = scrollInfo(el);
                if (!info || blocked.test(info.label) || info.label.length > 100) continue;
                const id = prefix + (rows.length+1);
                refs.set(id,{el, scroll:info.signature});
                rows.push({id,label:'Scroll · '+info.label,actions:info.directions.join(',')});
                if (rows.length >= 56) break;
            }
            const directions = [];
            if (window.scrollY > 0) directions.push('scroll_up');
            if (window.scrollY + innerHeight < document.documentElement.scrollHeight) directions.push('scroll_down');
            if (directions.length) rows.push({id:prefix+'page',label:'Page',actions:directions.join(',')});
            globalThis.__amsiVoice = {revision, refs, href:location.href, y:scrollY, directions};
            return rows;
        }
        const snapshot = globalThis.__amsiVoice;
        if (!snapshot || snapshot.revision !== revision || location.href !== snapshot.href || scrollY !== snapshot.y) return false;
        globalThis.__amsiVoice = null;
        if (target === prefix+'page' && snapshot.directions.includes(action)) {
            window.scrollBy(0, innerHeight * (action === 'scroll_down' ? 0.8 : -0.8));
            return true;
        }
        const ref = snapshot.refs.get(target);
        if (!ref) return false;
        if (ref.scroll) {
            const info = scrollInfo(ref.el);
            if (!info || info.signature !== ref.scroll || !info.directions.includes(action)) return false;
            ref.el.scrollBy(0, ref.el.clientHeight * (action === 'scroll_down' ? 0.8 : -0.8));
            return true;
        }
        const el = ref.el, state = describe(el);
        if (!state || ref.signature !== state.signature || ref.value !== el.value || !state.actions.split(',').includes(action)) return false;
        if (action === 'press') {
            const destination = el.tagName === 'A' ? el.href : null;
            el.click();
            return destination || true;
        }
        else if (action === 'focus') el.focus({preventScroll:true});
        else if (action === 'type') {
            if (el.maxLength >= 0 && el.value.length + text.length > el.maxLength) return false;
            const proto = el.tagName === 'INPUT' ? HTMLInputElement.prototype : HTMLTextAreaElement.prototype;
            const at = el.selectionStart;
            const updated = el.value.slice(0, at) + text + el.value.slice(at);
            Object.getOwnPropertyDescriptor(proto,'value').set.call(el, updated);
            el.setSelectionRange(at + text.length, at + text.length);
            el.dispatchEvent(new Event('input',{bubbles:true}));
        } else if (action === 'key' && state.keys.split(',').includes(text)) {
            if (text === 'enter') {
                const destination = searchAddress(el);
                if (!destination) return false;
                el.form.requestSubmit();
                return destination;
            }
            const start = el.selectionStart;
            let next = text === 'home' ? 0 : el.value.length;
            if (text === 'left' || text === 'right') {
                // WebKit's containing() can include the preceding grapheme at a boundary.
                const graphemes = new Intl.Segmenter(undefined,{granularity:'grapheme'}).segment(el.value);
                for (const {index, segment} of graphemes) {
                    if (text === 'left' && index >= start) break;
                    next = text === 'left' ? index : index + segment.length;
                    if (text === 'right' && next > start) break;
                }
            }
            el.setSelectionRange(next, next);
        } else return false;
        return true;
        """#
}
