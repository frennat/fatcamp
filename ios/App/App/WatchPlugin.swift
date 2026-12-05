import Foundation
import Capacitor
import WatchConnectivity

/// The phone's end of the WatchConnectivity link, owned by the app rather than
/// the web view.
///
/// A message from the watch can wake a phone app that was closed, before any
/// web view (and so before any Capacitor plugin) exists. If the WCSession
/// delegate lived in the plugin, that message would find nobody home. So the
/// session is activated from `AppDelegate` (`WatchLink.shared.activate()`) and
/// this object keeps the inbox; the plugin below is a thin bridge to the page.
///
/// It also turns the watch's speech into text: the watch records a short clip
/// and sends it as message data; this writes it to a file, runs on-device
/// speech recognition (the same recognizer Read Workout uses) and replies
/// with the words.
final class WatchLink: NSObject, WCSessionDelegate {
    static let shared = WatchLink()

    static let inboxKey = "fatcamp.watch.inbox"
    private let lock = NSLock()

    /// The plugin's nudge to the page that events are waiting.
    var onEvent: (() -> Void)?
    /// Activation and reachability changes, for the page's watch status.
    var onStatus: (([String: Any]) -> Void)?

    /// Idempotent: safe from both AppDelegate and the plugin's load.
    func activate() {
        guard WCSession.isSupported() else { return }
        let s = WCSession.default
        if s.delegate !== self { s.delegate = self }
        if s.activationState != .activated { s.activate() }
    }

    // MARK: inbox

    func drain() -> [Any] {
        lock.lock()
        let events = UserDefaults.standard.array(forKey: Self.inboxKey) ?? []
        UserDefaults.standard.removeObject(forKey: Self.inboxKey)
        lock.unlock()
        return events
    }

    private func enqueue(_ event: [String: Any]) {
        guard event["type"] is String else { return }
        lock.lock()
        var q = UserDefaults.standard.array(forKey: Self.inboxKey) ?? []
        q.append(event)
        if q.count > 500 { q.removeFirst(q.count - 500) }
        UserDefaults.standard.set(q, forKey: Self.inboxKey)
        lock.unlock()
        /* a nudge, not the payload: the page drains, so an event is applied
           once whether it hears this or only finds it on the next resume */
        DispatchQueue.main.async { self.onEvent?() }
    }

    // MARK: WCSessionDelegate

    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        enqueue(userInfo)
    }

    func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        enqueue(message)
    }

    /* "reset" (and anything else sent with a reply) is acknowledged as soon as it's
       in the inbox; the watch then waits for the new session to arrive */
    func session(_ session: WCSession, didReceiveMessage message: [String: Any],
                 replyHandler: @escaping ([String: Any]) -> Void) {
        enqueue(message)
        replyHandler(["ok": true])
    }

    /// Message data is only ever a speak-to-forge clip: AAC .m4a, mono, ≤ 12 s.
    func session(_ session: WCSession, didReceiveMessageData messageData: Data,
                 replyHandler: @escaping (Data) -> Void) {
        let once = Once()
        func reply(_ o: [String: Any]) {
            guard once.take() else { return }
            replyHandler((try? JSONSerialization.data(withJSONObject: o)) ?? Data("{\"ok\":false}".utf8))
        }
        /* the watch gives up at 15 s and falls back to dictation; answer before that */
        DispatchQueue.global().asyncAfter(deadline: .now() + 12) { reply(["ok": false, "error": "timeout"]) }

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("watch-\(UUID().uuidString).m4a")
        do { try messageData.write(to: url) } catch { reply(["ok": false, "error": "write"]); return }
        VideoAnalysis.authorize { ok in
            guard ok else {
                try? FileManager.default.removeItem(at: url)
                reply(["ok": false, "error": "speech not allowed"]); return
            }
            VideoAnalysis.recognize(url) { spans in
                try? FileManager.default.removeItem(at: url)
                let text = spans.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                reply(text.isEmpty ? ["ok": false, "error": "no speech"] : ["ok": true, "text": text])
            }
        }
    }

    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState,
                 error: Error?) {
        DispatchQueue.main.async { self.onStatus?(["active": activationState == .activated]) }
    }

    func sessionReachabilityDidChange(_ session: WCSession) {
        let r = session.isReachable
        DispatchQueue.main.async { self.onStatus?(["reachable": r]) }
    }

    func sessionDidBecomeInactive(_ session: WCSession) {}
    func sessionDidDeactivate(_ session: WCSession) { WCSession.default.activate() }

    /// The recognizer and the timeout race to reply; only the first may.
    private final class Once {
        private let lock = NSLock()
        private var done = false
        func take() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
    }
}

/// Bridges the web app to the Fatcamp Apple Watch app.
///
/// Phone → watch: the web app hands over today's session as a compact JSON
/// string (`push`). It goes out as the WCSession *application context*, which
/// always carries the latest state, survives the watch being out of range, and
/// replaces anything older. It is also sent as a live message when the watch is
/// reachable, so a tick on the phone shows up on the wrist within a second.
///
/// Watch → phone: set ticks, warm-up ticks, cardio logs, workout summaries,
/// resets and "bank it" requests arrive as user-info transfers (queued and
/// guaranteed by the OS) or live messages. `WatchLink` stores them in a small
/// persisted inbox before the web view hears about them. If the web view is
/// asleep when an event lands, nothing is lost: the page drains the inbox on
/// its next load or resume.
@objc(WatchPlugin)
public class WatchPlugin: CAPPlugin, CAPBridgedPlugin {
    public let identifier = "WatchPlugin"
    public let jsName = "Watch"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "status", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "push",   returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "drain",  returnType: CAPPluginReturnPromise)
    ]

    override public func load() {
        let link = WatchLink.shared
        link.onEvent = { [weak self] in self?.notifyListeners("watchEvents", data: ["pending": true]) }
        link.onStatus = { [weak self] d in self?.notifyListeners("watchStatus", data: d) }
        link.activate()
    }

    // MARK: JS API

    @objc func status(_ call: CAPPluginCall) {
        guard WCSession.isSupported() else {
            call.resolve(["supported": false, "paired": false, "installed": false, "reachable": false]); return
        }
        let s = WCSession.default
        call.resolve([
            "supported": true,
            "paired": s.activationState == .activated && s.isPaired,
            "installed": s.activationState == .activated && s.isWatchAppInstalled,
            "reachable": s.isReachable
        ])
    }

    /// `session` is a JSON string (or null to clear the wrist).
    @objc func push(_ call: CAPPluginCall) {
        guard WCSession.isSupported() else { call.resolve(["sent": false]); return }
        let s = WCSession.default
        guard s.activationState == .activated, s.isPaired, s.isWatchAppInstalled else {
            call.resolve(["sent": false]); return
        }
        let json = call.getString("session") ?? ""
        /* profile: kit, gym, limitations, unit and recent history, so the watch can
           forge a session over cellular with the phone out of range */
        let profile = call.getString("profile") ?? ""
        /* revive: the sid of a session Undo brought back after the watch reset it,
           so the watch lets it out of its buried list */
        let revive = call.getString("revive") ?? ""
        /* catalog: every movement the phone can prescribe ({id, n, c}), for search
           on the wrist. The page sends it only when it changed, but application
           context replaces the whole dictionary on every push, so the last one is
           kept (across launches too) and goes out with every context. */
        let catalog = call.getString("catalog") ?? ""
        let catalogChanged = !catalog.isEmpty && catalog != Self.lastCatalog
        if catalogChanged { Self.lastCatalog = catalog }
        let now = Date().timeIntervalSince1970
        var ctx: [String: Any] = ["session": json, "profile": profile, "at": now]
        if !revive.isEmpty { ctx["revive"] = revive }
        if !Self.lastCatalog.isEmpty { ctx["catalog"] = Self.lastCatalog }
        do { try s.updateApplicationContext(ctx) } catch {
            call.reject(error.localizedDescription); return
        }
        if s.isReachable {
            var msg = ctx
            msg["type"] = "session"
            /* the live message stays small; the catalogue rides along only when new */
            if !catalogChanged { msg.removeValue(forKey: "catalog") }
            s.sendMessage(msg, replyHandler: nil, errorHandler: nil)
        }
        call.resolve(["sent": true])
    }

    private static let catalogKey = "fatcamp.watch.catalog"
    private static var lastCatalog: String {
        get { UserDefaults.standard.string(forKey: catalogKey) ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: catalogKey) }
    }

    /// Hand every queued watch event to the page and forget them.
    @objc func drain(_ call: CAPPluginCall) {
        call.resolve(["events": WatchLink.shared.drain()])
    }
}
