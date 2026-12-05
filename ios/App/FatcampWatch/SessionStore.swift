import Foundation
import WatchConnectivity
import WatchKit

/// Holds today's session on the wrist and keeps the phone told.
///
/// The session arrives from the phone as application context (the latest
/// copy always wins). It's cached on the watch, so it still opens with the
/// phone left in a locker, and so closing the app mid-workout loses nothing.
/// Every tick made here is applied locally right away and sent to the phone as
/// an event. A live message goes when the phone is reachable; otherwise a
/// queued transfer goes, which the OS delivers later. Each event carries an id
/// so the phone applies it exactly once.
@MainActor
final class SessionStore: NSObject, ObservableObject {
    static let shared = SessionStore()

    @Published private(set) var session: WatchSession?
    @Published private(set) var phoneReachable = false
    /// Movements added on the wrist that the phone hasn't pushed back yet. The
    /// phone keeps the wrist's "w:" key as the slot's key, so the prefix alone
    /// can't say whether it has been synced.
    @Published private(set) var pendingKeys: Set<String> = []
    @Published var autoDetect: Bool {
        didSet { UserDefaults.standard.set(autoDetect, forKey: "fc.autoDetect") }
    }

    /* Start-screen picks. Where you are resets to Public every launch (the
       owner trains at a public gym most days); bodyweight sticks. */
    @Published var selLoc: String = "public"
    @Published var selBW: Bool {
        didSet { UserDefaults.standard.set(selBW, forKey: "fc.sel.bw") }
    }

    /// The start screen spins the logo while this is true: a reset asked the
    /// phone (or the server) for a fresh session with the same criteria.
    @Published var reforging = false
    /// A one-line note for the start screen ("Couldn't re-forge — speak a new one").
    @Published var startNote: String?

    private let cacheKey = "fc.session"
    private let deadKey = "fc.bankedSids"
    private let deadAtKey = "fc.bankedAt"

    override init() {
        autoDetect = UserDefaults.standard.object(forKey: "fc.autoDetect") as? Bool ?? true
        selBW = UserDefaults.standard.object(forKey: "fc.sel.bw") as? Bool ?? true
        super.init()
        if let data = UserDefaults.standard.data(forKey: cacheKey),
           let s = try? JSONDecoder().decode(WatchSession.self, from: data) {
            session = s
        }
        #if DEBUG
        /* Design preview (debug builds only): `-fcDemo` loads a sample session and
           stays off WatchConnectivity, so every screen can be looked at without a phone. */
        if ProcessInfo.processInfo.arguments.contains("-fcDemo") {
            session = Self.demo
            catalog = Self.demoCatalog
            return
        }
        /* simulator: start with no session, ignoring the phone's earlier ones */
        if ProcessInfo.processInfo.arguments.contains("-fcEmpty") {
            session = nil
            forgedAt = Date().timeIntervalSince1970
            return
        }
        #endif
        if WCSession.isSupported() {
            WCSession.default.delegate = self
            WCSession.default.activate()
        }
    }

    #if DEBUG
    static let demo = WatchSession(
        sid: "demo", title: "Push", effort: 3, unit: "lb", streak: 6, points: 286,
        moves: [
            .init(i: 0, n: "Dumbbell Bench Press", sets: 4, reps: "6–8", rest: 120,
                  done: [true, true, false, false], claimed: false, failure: false, weight: "60", cls: "comp"),
            .init(i: 1, n: "Seated Dumbbell Press", sets: 3, reps: "8–10", rest: 90,
                  done: [true, true, true], claimed: true, failure: false, weight: "40", cls: "comp"),
            .init(i: 2, n: "Push-Up", sets: 3, reps: "to failure", rest: 60,
                  done: [], claimed: false, failure: true, weight: "", cls: "acc"),
            .init(i: 3, n: "Cable Triceps Pushdown", sets: 3, reps: "12–15", rest: 60,
                  done: [], claimed: false, failure: false, weight: "", cls: "iso")
        ],
        cardio: .init(n: "Treadmill Run", style: "treadmill", styleName: "Treadmill", mins: 25, target: 20,
                      segs: [.init(k: "Warm-up", v: "3 min walk, building to an easy jog"),
                             .init(k: "Main", v: "20 min at the pace you came for"),
                             .init(k: "Cool-down", v: "2 min walk before you step off")],
                      done: false, doneMins: nil),
        loc: "public", bw: true, place: "🌎 Snap Fitness — East Aurora",
        cfg: #"{"loc":"public","gym":"g_snap_ea","bw":true,"focus":["push"],"effort":3,"count":4}"#,
        warmup: .init(mins: 10, moves: [
            .init(i: 0, n: "Treadmill Walk", dose: "4 min easy walk, building to brisk", done: true),
            .init(i: 1, n: "Band Pull-Apart", dose: "2 × 15", done: false),
            .init(i: 2, n: "Ab Wheel Rollout", dose: "2 × 8, slow, from the knees", done: false)
        ]))

    static let demoCatalog: [CatalogItem] = [
        .init(id: "dbbench", n: "Dumbbell Bench Press", c: "comp"), .init(id: "pullup", n: "Pull-Up", c: "comp"),
        .init(id: "latraise", n: "Lateral Raise", c: "iso"), .init(id: "rdl", n: "Romanian Deadlift", c: "comp"),
        .init(id: "facepull", n: "Cable Face Pull", c: "acc"), .init(id: "plank", n: "Plank", c: "core")
    ]
    #endif

    // MARK: actions from the wrist

    /// Tick (or untick) one set. Returns true when that finished the movement.
    /// `log` is the load and reps entered by hand for it, if any.
    @discardableResult
    func setDone(move key: String, set: Int, _ done: Bool, auto: Bool = false, log: WatchSession.SetLog? = nil) -> Bool {
        guard var s = session, let mi = s.moves.firstIndex(where: { $0.key == key }) else { return false }
        var m = s.moves[mi]
        while m.done.count < m.sets { m.done.append(false) }
        guard set < m.done.count, m.done[set] != done || log != nil else { return false }
        let wasComplete = m.complete
        m.done[set] = done
        /* an unticked set forgets what was logged for it, as the phone does */
        if log != nil || !done {
            var sl = m.sl ?? []
            while sl.count < m.sets { sl.append(nil) }
            sl[set] = done ? log : nil
            m.sl = sl
        }
        let finished = done && m.complete && !wasComplete
        if finished { m.claimed = true }      // the phone auto-claims on the last set; mirror it
        s.moves[mi] = m
        commit(s)
        var e: [String: Any] = ["type": "set", "move": m.i, "set": set, "done": done, "src": auto ? "auto" : "tap"]
        if let k = m.k { e["k"] = k }
        if done, let log { e["w"] = log.w; e["r"] = log.r }
        send(e)
        return finished
    }

    /// Change a movement's rest between sets (0–10 min).
    func setRest(move key: String, _ secs: Int) {
        let secs = min(600, max(0, secs))
        guard var s = session, let mi = s.moves.firstIndex(where: { $0.key == key }),
              s.moves[mi].rest != secs else { return }
        s.moves[mi].rest = secs
        commit(s)
        var e: [String: Any] = ["type": "rest", "move": s.moves[mi].i, "secs": secs]
        if let k = s.moves[mi].k { e["k"] = k }
        send(e)
    }

    /// Add a catalogue movement to the end of the session. It shows straight
    /// away with a stand-in prescription; the phone builds the real one (from
    /// the session's effort) and pushes the session back, which replaces it.
    func addMove(_ item: CatalogItem) {
        guard var s = session else { return }
        let k = "w:" + UUID().uuidString
        let i = (s.moves.map(\.i).max() ?? -1) + 1
        s.moves.append(.init(i: i, n: item.n, sets: 3, reps: "8–12", rest: 90, done: [false, false, false],
                             claimed: false, failure: false, weight: "", cls: item.c, k: k, mid: item.id))
        commit(s)
        pendingKeys.insert(k)
        /* `k` is extra to the contract: a phone that adopts it as the slot's key can
           resolve sets ticked on this movement before its push comes back */
        send(["type": "add", "mid": item.id, "n": item.n, "k": k])
    }

    /// Take a movement out of the session.
    func removeMove(_ key: String) {
        /* the phone refuses to remove the last movement; mirror it so the two agree */
        guard var s = session, s.moves.count > 1,
              let mi = s.moves.firstIndex(where: { $0.key == key }) else { return }
        let m = s.moves.remove(at: mi)
        pendingKeys.remove(m.key)
        commit(s)
        var e: [String: Any] = ["type": "remove", "move": m.i]
        if let k = m.k { e["k"] = k }
        send(e)
    }

    /// Tick (or untick) one warm-up item. It never counts toward sets or points.
    func setWarmup(_ i: Int, _ done: Bool) {
        guard var s = session, var w = s.warmup, let k = w.moves.firstIndex(where: { $0.i == i }),
              w.moves[k].done != done else { return }
        w.moves[k].done = done
        s.warmup = w
        commit(s)
        send(["type": "warmup", "i": i, "done": done])
    }

    /// The next unticked set of a movement, if any.
    func nextSet(of key: String) -> Int? {
        guard let m = session?.move(key) else { return nil }
        return (0..<m.sets).first { !m.isDone($0) }
    }

    /// The first movement with work left — where "auto-detect" credits a set.
    var currentMove: WatchSession.Move? {
        session?.moves.first { !$0.complete }
    }

    func logCardio(minutes: Int, kcal: Int, km: Double, avgHR: Int, auto: Bool) {
        guard var s = session, var c = s.cardio, !c.done else { return }
        c.done = true
        c.doneMins = minutes
        s.cardio = c
        commit(s)
        send(["type": "cardio", "mins": minutes, "kcal": kcal, "km": km, "hr": avgHR, "auto": auto])
    }

    /// A workout was saved to Health from the watch, so the phone must not
    /// save a second copy when the session is banked.
    func reportWorkout(kind: String, minutes: Int, kcal: Int, avgHR: Int) {
        send(["type": "workout", "kind": kind, "mins": minutes, "kcal": kcal, "hr": avgHR])
    }

    /// Health is recording a workout for this session on the wrist. The phone
    /// then skips writing its own copy when the session is banked there.
    func reportWorkoutStarted() {
        send(["type": "workoutStart"])
    }

    /// Every movement the phone can put in a session (name and class), for
    /// search on the wrist. The phone sends it with the session and it's kept
    /// here, so search works with the phone left in a locker.
    @Published private(set) var catalog: [CatalogItem] = {
        guard let d = UserDefaults.standard.data(forKey: "fc.catalog") else { return [] }
        return (try? JSONDecoder().decode([CatalogItem].self, from: d)) ?? []
    }()

    fileprivate func receive(catalog json: String) {
        guard !json.isEmpty, let d = json.data(using: .utf8),
              let c = try? JSONDecoder().decode([CatalogItem].self, from: d), !c.isEmpty, c != catalog else { return }
        catalog = c
        UserDefaults.standard.set(d, forKey: "fc.catalog")
    }

    /// The person's kit, limitations, unit and recent history, kept fresh by the
    /// phone. It's what lets the watch forge a session on its own.
    var forgeTried = false   // debug hook guard (see StartView)
    private var forgedAt: Double = UserDefaults.standard.double(forKey: "fc.forgedAt")
    private(set) var profileJSON: String = UserDefaults.standard.string(forKey: "fc.profile") ?? ""

    fileprivate func receive(profile json: String) {
        guard !json.isEmpty, json != profileJSON else { return }
        profileJSON = json
        UserDefaults.standard.set(json, forKey: "fc.profile")
    }

    /// The saved profile with the start screen's picks laid over it, so the
    /// forge builds for where you are right now, not where the phone last was.
    private func profile(loc: String, bw: Bool) -> String {
        var p: [String: Any] = [:]
        if let d = profileJSON.data(using: .utf8),
           let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] { p = o }
        p["loc"] = loc
        p["bw"] = bw
        guard let d = try? JSONSerialization.data(withJSONObject: p), let s = String(data: d, encoding: .utf8)
        else { return profileJSON }
        return s
    }

    /// Speak a session into existence: forge it on the server, start it here,
    /// and queue it for the phone (it arrives whenever the two reconnect).
    @discardableResult
    func forge(_ text: String, loc: String, bw: Bool) async throws -> String {
        let r = try await Forge.run(text: text, profile: profile(loc: loc, bw: bw))
        if let d = try? JSONSerialization.data(withJSONObject: ["text": text, "at": Date().timeIntervalSince1970]) {
            UserDefaults.standard.set(d, forKey: "fc.lastAsk")
        }
        try adopt(r)
        return r.summary
    }

    /// Same criteria, new seed: the reset fallback when the phone can't do it.
    func reforgeOnServer(cfg: String) async throws {
        let r = try await Forge.run(cfg: cfg, profile: profileJSON)
        try adopt(r)
    }

    private func adopt(_ r: (watch: String, packed: String, summary: String)) throws {
        guard let data = r.watch.data(using: .utf8),
              let s = try? JSONDecoder().decode(WatchSession.self, from: data) else {
            throw ForgeError("The session came back unreadable. Try again.")
        }
        startNote = nil
        commit(s)
        /* anything the phone sent before this moment is older than this session */
        forgedAt = Date().timeIntervalSince1970
        UserDefaults.standard.set(forgedAt, forKey: "fc.forgedAt")
        send(["type": "forged", "packed": r.packed])
        Buzz.forge()
    }

    /// Called when the phone clears the session (it was banked or discarded there).
    var onCleared: (() -> Void)?
    /// Called when a session with a new sid lands from the phone.
    var onNewSession: ((WatchSession) -> Void)?

    func bank() {
        send(["type": "bank"])   // the haptic plays with the celebration (BankFX)
    }

    /// Ask the phone to reset this session. `reply` is called with true once the
    /// phone has it in its inbox (live), or false when it had to be queued or
    /// the live send failed.
    /// `sid` names a session that has already left the wrist.
    func sendReset(_ mode: String, sid: String? = nil, reply: ((Bool) -> Void)? = nil) {
        guard let sid = sid ?? session?.sid else { reply?(false); return }
        let e = event(["type": "reset", "mode": mode], sid: sid)
        let wc = WCSession.default
        guard WCSession.isSupported(), wc.activationState == .activated else { reply?(false); return }
        if wc.isReachable, let reply {
            wc.sendMessage(e, replyHandler: { _ in Task { @MainActor in reply(true) } },
                           errorHandler: { _ in Task { @MainActor in reply(false) } })
        } else if wc.isReachable {
            wc.sendMessage(e, replyHandler: nil) { _ in wc.transferUserInfo(e) }
        } else {
            wc.transferUserInfo(e)
            reply?(false)
        }
    }

    /// After banking on the wrist: back to the start screen. The sid is
    /// remembered so a late phone push of the same session doesn't bring it back.
    func clearAfterBank() { clearLocal() }

    /// Drop the session from the wrist only (the phone is told separately).
    func clearLocal() {
        if let sid = session?.sid { bury(sid) }
        session = nil
        UserDefaults.standard.removeObject(forKey: cacheKey)
        UserDefaults.standard.removeObject(forKey: "fc.coach")
    }

    private func bury(_ sid: String) {
        var dead = UserDefaults.standard.stringArray(forKey: deadKey) ?? []
        guard !dead.contains(sid) else { return }
        dead.append(sid)
        if dead.count > 20 { dead.removeFirst(dead.count - 20) }
        UserDefaults.standard.set(dead, forKey: deadKey)
        var when = UserDefaults.standard.dictionary(forKey: deadAtKey) as? [String: Double] ?? [:]
        when[sid] = Date().timeIntervalSince1970
        when = when.filter { dead.contains($0.key) }
        UserDefaults.standard.set(when, forKey: deadAtKey)
    }

    /// Undo on the phone brings a buried session back. Only a push sent after
    /// the burial counts, so a replayed older context can't resurrect it.
    private func unbury(_ sid: String, at: Double?) -> Bool {
        let when = UserDefaults.standard.dictionary(forKey: deadAtKey) as? [String: Double] ?? [:]
        guard let at, at > (when[sid] ?? 0) else { return false }
        var dead = UserDefaults.standard.stringArray(forKey: deadKey) ?? []
        dead.removeAll { $0 == sid }
        UserDefaults.standard.set(dead, forKey: deadKey)
        return true
    }

    private func isDead(_ sid: String) -> Bool {
        (UserDefaults.standard.stringArray(forKey: deadKey) ?? []).contains(sid)
    }

    // MARK: plumbing

    private func commit(_ s: WatchSession) {
        session = s
        if let data = try? JSONEncoder().encode(s) { UserDefaults.standard.set(data, forKey: cacheKey) }
    }

    private func event(_ body: [String: Any], sid: String) -> [String: Any] {
        var e = body
        e["sid"] = sid
        e["eid"] = UUID().uuidString
        e["at"] = Date().timeIntervalSince1970
        return e
    }

    private func send(_ body: [String: Any]) {
        guard let sid = session?.sid, WCSession.isSupported() else { return }
        let e = event(body, sid: sid)
        let wc = WCSession.default
        guard wc.activationState == .activated else { return }
        if wc.isReachable {
            wc.sendMessage(e, replyHandler: nil) { _ in wc.transferUserInfo(e) }
        } else {
            wc.transferUserInfo(e)
        }
    }

    fileprivate func receive(json: String, at: Double? = nil, revive: String? = nil) {
        /* a phone update older than a session forged on the wrist (e.g. replayed when
           the watch app relaunches out of range) must not overwrite it */
        if let at, forgedAt > 0, at < forgedAt { return }
        guard !json.isEmpty, let data = json.data(using: .utf8) else {
            let had = session != nil
            session = nil
            UserDefaults.standard.removeObject(forKey: cacheKey)
            if had { onCleared?() }
            return
        }
        guard let s = try? JSONDecoder().decode(WatchSession.self, from: data) else { return }
        /* banked, discarded or reset here: the phone just hasn't caught up yet */
        if isDead(s.sid), !(revive == s.sid && unbury(s.sid, at: at)) { return }
        let isNew = s.sid != session?.sid
        if isNew { pendingKeys = [] } else { pendingKeys.subtract(s.moves.map(\.key)) }
        if isNew { Buzz.forge() }   // a new session landed: the phone's forge thud
        if s != session { commit(s) }
        if isNew { startNote = nil; onNewSession?(s) }
    }
}

extension SessionStore: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState,
                             error: Error?) {
        let ctx = session.receivedApplicationContext
        let reach = session.isReachable
        Task { @MainActor in
            self.phoneReachable = reach
            if let c = ctx["catalog"] as? String { self.receive(catalog: c) }
            if let p = ctx["profile"] as? String { self.receive(profile: p) }
            if let json = ctx["session"] as? String {
                self.receive(json: json, at: ctx["at"] as? Double, revive: ctx["revive"] as? String)
            }
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        let profile = applicationContext["profile"] as? String
        let at = applicationContext["at"] as? Double
        let revive = applicationContext["revive"] as? String
        let catalog = applicationContext["catalog"] as? String
        if let catalog { Task { @MainActor in self.receive(catalog: catalog) } }
        guard let json = applicationContext["session"] as? String else { return }
        Task { @MainActor in
            if let p = profile { self.receive(profile: p) }
            self.receive(json: json, at: at, revive: revive)
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        guard message["type"] as? String == "session", let json = message["session"] as? String else { return }
        let profile = message["profile"] as? String
        let at = message["at"] as? Double
        let revive = message["revive"] as? String
        let catalog = message["catalog"] as? String
        Task { @MainActor in
            if let c = catalog { self.receive(catalog: c) }
            if let p = profile { self.receive(profile: p) }
            self.receive(json: json, at: at, revive: revive)
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let reach = session.isReachable
        Task { @MainActor in self.phoneReachable = reach }
    }
}

/// One searchable movement from the phone's catalogue.
struct CatalogItem: Codable, Equatable, Identifiable {
    var id: String   // catalogue id
    var n: String    // name
    var c: String    // class: comp | acc | iso | core

    /// Word-prefix search, blind to case and accents: every typed word must start
    /// a word of the name, so "dumb ben" finds "Dumbbell Bench Press". A typed
    /// word of 4+ letters may also sit anywhere in the name with the spaces and
    /// hyphens taken out, so dictating "pullup" still finds "Pull-Up".
    static func search(_ query: String, in items: [CatalogItem]) -> [CatalogItem] {
        let q = words(query)
        guard !q.isEmpty else { return items.sorted { $0.n < $1.n } }
        return items.filter { item in
            let w = words(item.n)
            let squashed = w.joined()
            return q.allSatisfy { t in w.contains { $0.hasPrefix(t) } || (t.count >= 4 && squashed.contains(t)) }
        }
        .sorted { a, b in
            /* names that start with what was typed come first */
            let qa = words(a.n).first?.hasPrefix(q[0]) ?? false, qb = words(b.n).first?.hasPrefix(q[0]) ?? false
            return qa != qb ? qa : a.n < b.n
        }
    }

    private static func words(_ s: String) -> [String] {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }
}
