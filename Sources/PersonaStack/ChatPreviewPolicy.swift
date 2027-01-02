import Foundation
import PersonaStackCore
import WebKit

/// WKScriptMessageHandler registrations apply to every frame in their world.
/// Keep them out of the page world. Only the main document gets the two ends
/// of this string-only relay. No window.postMessage listener accepts frame input.
@MainActor
enum ChatWindowBridge {
    static let world = WKContentWorld.world(name: "PersonaStackChat")
    static let names = ["personastackChatWindow", DesktopMediaCapturePermission.bridgeName]

    static func install(in controller: WKUserContentController, handler: WKScriptMessageHandlerWithReply) {
        for name in names {
            controller.addScriptMessageHandler(handler, contentWorld: world, name: name)
        }
        controller.addUserScript(WKUserScript(source: """
            document.addEventListener('ps-chat-command', async event => {
                if (typeof event.detail !== 'string') return;
                const {id, name, body} = JSON.parse(event.detail);
                if (!Number.isSafeInteger(id) || !\(names).includes(name)) return;
                let reply;
                try {
                    reply = await window.webkit.messageHandlers[name].postMessage(body);
                } catch {}
                document.dispatchEvent(new CustomEvent('ps-chat-reply', {
                    detail: JSON.stringify({id, reply})
                }));
            });
            """, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: world))
        controller.addUserScript(WKUserScript(source: """
            (() => {
                let sequence = 0;
                const pending = new Map();
                const handlers = {};
                for (const name of \(names)) {
                    handlers[name] = {postMessage: body => new Promise((resolve, reject) => {
                        const id = ++sequence;
                        const detail = JSON.stringify({id, name, body});
                        pending.set(id, {resolve, reject});
                        document.dispatchEvent(new CustomEvent('ps-chat-command', {detail}));
                    })};
                }
                document.addEventListener('ps-chat-reply', event => {
                    const {id, reply} = JSON.parse(event.detail);
                    const call = pending.get(id);
                    if (!call) return;
                    pending.delete(id);
                    if (reply === undefined) call.reject(new Error('Desktop command failed'));
                    else call.resolve(reply);
                });
                Object.defineProperty(window, 'webkit', {value: {messageHandlers: handlers}});
                Object.defineProperty(window, 'personastackPreviewIsolation', {value: 1});
            })();
            """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    }
}

struct ChatPreviewPolicy {
    private var website: (wrapper: URL, origin: URL)?
    private static let prefix = "/user/personas/chat/preview/"

    static func selection(_ destination: URL, route: String, app: URL) -> Bool {
        guard NavigationPolicy.keepsInApp(destination, appURL: app),
              destination.path == prefix + route, destination.fragment == nil,
              let items = URLComponents(url: destination, resolvingAgainstBaseURL: false)?.queryItems,
              items.count == 4, Set(items.map(\.name)) == ["persona_id", "session_id", "preview_id", "revision"],
              let persona = URLComponents(url: app, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "persona_id" })?.value,
              items.first(where: { $0.name == "persona_id" })?.value == persona else { return false }
        return items.allSatisfy { item in
            guard let value = item.value, !value.isEmpty, value.utf8.count <= 256 else { return false }
            if item.name == "revision" {
                guard let revision = Int(value) else { return false }
                return revision > 0 && String(revision) == value
            }
            return value.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)
                .union(CharacterSet(charactersIn: "/\\?#%"))) == nil
        }
    }

    /// The authenticated wrapper confines its one nested site with a single
    /// frame-src. Never accept a destination from the renderer as a grant.
    mutating func observe(_ response: HTTPURLResponse, app: URL) -> Bool {
        guard let wrapper = response.url, Self.selection(wrapper, route: "website", app: app) else { return true }
        website = nil
        guard response.statusCode == 200,
              let policy = response.value(forHTTPHeaderField: "Content-Security-Policy") else { return false }
        let directives = policy.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
        let frames = directives.filter { $0.hasPrefix("frame-src ") }
        guard directives.contains("default-src 'none'"), directives.contains("frame-ancestors 'self'"),
              frames.count == 1, let frame = frames.first,
              let origin = URL(string: String(frame.dropFirst("frame-src ".count))),
              origin.scheme == "https", origin.host != app.host, origin.path.isEmpty,
              origin.query == nil, origin.fragment == nil, NavigationPolicy.canOpenExternally(origin) else { return false }
        website = (wrapper, origin)
        return true
    }

    func allowsFrame(_ destination: URL, source: URL?, fromMain: Bool, app: URL) -> Bool {
        if fromMain {
            return Self.selection(destination, route: "website", app: app) ||
                (NavigationPolicy.keepsInApp(destination, appURL: app) &&
                 destination.path == "/chat/preview/game" && destination.query == nil &&
                 destination.fragment?.isEmpty == false)
        }
        guard let source else { return false }
        if destination.absoluteString == "about:srcdoc" {
            return NavigationPolicy.keepsInApp(source, appURL: app) && source.path == "/chat/preview/game"
        }
        guard let website, source == website.wrapper else { return false }
        return NavigationPolicy.keepsInApp(destination, appURL: website.origin)
    }
}
