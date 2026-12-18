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

        func matches(_ current: Self, navigation: URL?) -> Bool {
            guard window == current.window, foreground == current.foreground else { return false }
            if let navigation { return current.url.absoluteString == navigation.absoluteString }
            return self == current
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
        let link = try await Self.apply(command, view: browser.webView, revision: revision)
        if command.action == "navigate", let address = command.target {
            guard try await Self.identify(browser) == identity else { throw ComputerActionError.stale }
            let destination = try ComputerSafety.navigationURL(address)
            try browser.navigate(destination.absoluteString)
            return destination
        }
        return link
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
            scene.controls.append(ComputerControl(id: id, label: label, actions: actions.split(separator: ",").map(String.init)))
        }
        return scene
    }

    @discardableResult
    static func apply(_ command: ComputerCommand, view: WKWebView, revision: String) async throws -> URL? {
        try Task.checkCancellation()
        let result = try await view.callAsyncJavaScript(script, arguments: [
            "revision": revision, "action": command.action, "target": command.target ?? "", "text": command.text ?? "",
        ], in: nil, contentWorld: .defaultClient)
        if command.action == "press", let address = result as? String {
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
        const describe = el => {
            if (!active(el) || sensitive(el) || el.matches(':disabled,[aria-disabled=true]') ||
                el.closest('[contenteditable=true],[role=application],.xterm,.monaco-editor,.cm-editor')) return;
            const r = el.getBoundingClientRect();
            const top = document.elementFromPoint(r.left+r.width/2, r.top+r.height/2);
            if (!top || !el.contains(top)) return;
            const input = el.tagName === 'INPUT' || el.tagName === 'TEXTAREA';
            if (input && (el.readOnly || !['search','text','textarea'].includes(el.type))) return;
            if (el.tagName === 'A' && (!['https:', 'http:'].includes(el.protocol) || el.hasAttribute('download')
                    || el.username || el.password || blocked.test(el.pathname))) return;
            if (el.form && (el.form.querySelector('input[type=password],input[type=file]') ||
                el.formAction && blocked.test(el.formAction))) return;
            const label = (el.getAttribute('aria-label') || el.labels?.[0]?.innerText ||
                (input ? '' : el.innerText) || el.placeholder || el.title || '').trim().replace(/\s+/g,' ');
            if (!label || label.length > 100 || blocked.test(label)) return;
            const actions = input ? (el.value === '' ? 'focus,type' : 'focus') : 'press';
            const name = el.tagName.toLowerCase() + ' ' + label + (el.hostname ? ' → ' + el.hostname : '');
            const signature = [name, actions, el.type, el.id, el.name, el.href, el.form?.action, el.formAction, el.target,
                el.getAttribute('onclick'), el.getAttribute('oninput'), el.getAttribute('onfocus'), el.autocomplete,
                el.getAttribute('aria-pressed'), el.getAttribute('aria-expanded'), r.x, r.y, r.width, r.height];
            return {label:name, actions, signature:JSON.stringify(signature)};
        };
        if (action === 'observe') {
            const refs = new Map(), rows = [];
            for (const el of document.querySelectorAll('a[href],button,input,textarea,[role=button]')) {
                const state = describe(el);
                if (!state) continue;
                const id = 'b' + (rows.length+1);
                refs.set(id, {el, signature:state.signature});
                rows.push({id, label:state.label, actions:state.actions});
                if (rows.length === 50) break;
            }
            const directions = [];
            if (window.scrollY > 0) directions.push('scroll_up');
            if (window.scrollY + innerHeight < document.documentElement.scrollHeight) directions.push('scroll_down');
            if (directions.length) rows.push({id:'page',label:'Page',actions:directions.join(',')});
            globalThis.__amsiVoice = {revision, refs, href:location.href, y:scrollY, directions};
            return rows;
        }
        const snapshot = globalThis.__amsiVoice;
        if (!snapshot || snapshot.revision !== revision || location.href !== snapshot.href || scrollY !== snapshot.y) return false;
        globalThis.__amsiVoice = null;
        if (action === 'navigate') return true;
        if (target === 'page' && snapshot.directions.includes(action)) {
            window.scrollBy(0, innerHeight * (action === 'scroll_down' ? 0.8 : -0.8));
            return true;
        }
        const ref = snapshot.refs.get(target);
        if (!ref) return false;
        const el = ref.el, state = describe(el);
        if (!state || ref.signature !== state.signature || !state.actions.split(',').includes(action)) return false;
        if (action === 'press') {
            const destination = el.tagName === 'A' ? el.href : null;
            el.click();
            return destination || true;
        }
        else if (action === 'focus') el.focus({preventScroll:true});
        else if (action === 'type') {
            const proto = el.tagName === 'INPUT' ? HTMLInputElement.prototype : HTMLTextAreaElement.prototype;
            Object.getOwnPropertyDescriptor(proto,'value').set.call(el, text);
            el.dispatchEvent(new Event('input',{bubbles:true}));
        } else return false;
        return true;
        """#
}
