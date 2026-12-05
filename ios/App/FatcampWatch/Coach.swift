import Foundation
import WatchKit
import UserNotifications

/// Where the wrist can be: the warm-up, a movement (by its key, which outlives
/// movements being added or removed around it) or the cardio block.
enum Route: Hashable {
    case warmup, move(String), cardio

    /* stored as text in "fc.coach" so a relaunch lands on the same screen */
    var key: String {
        switch self {
        case .warmup: return "warmup"
        case .cardio: return "cardio"
        case .move(let i): return "move:\(i)"
        }
    }
    init?(key: String?) {
        guard let k = key else { return nil }
        if k == "warmup" { self = .warmup }
        else if k == "cardio" { self = .cardio }
        else if k.hasPrefix("move:"), k.count > 5 { self = .move(String(k.dropFirst(5))) }
        else { return nil }
    }
}

/// Glue between the session, the workout and the motion detector. It runs the
/// workout's start / pause / resume, ticks sets, keeps the rest clock and
/// offers an undo when the wrist guessed. It also owns navigation, so
/// "Start workout" and "Resume" can put you on the right screen.
///
/// Its state is written to "fc.coach" on every change, so closing the app
/// mid-set and opening it again puts you back on the same screen with the
/// same rest time left.
@MainActor
final class Coach: ObservableObject {
    static let shared = Coach()

    enum Phase: String { case idle, active, paused }
    enum ResetMode: String { case reforge, discard }

    @Published var path: [Route] = [] { didSet { persist() } }
    /// The widget asked for the mic ("fatcamp://speak").
    @Published var speakNow = false
    @Published private(set) var phase: Phase = .idle { didSet { persist() } }
    @Published private(set) var pausedAt: Route? { didSet { persist() } }
    @Published private(set) var restEndsAt: Date? { didSet { persist() } }
    @Published private(set) var restTotal: Int = 0
    /// When the last rest ran out. The wrist stays put and says so until the
    /// next set is logged: nothing moves on by itself.
    @Published private(set) var restDoneAt: Date?
    /// The movement the running rest belongs to, so ± on the clock also changes its rest.
    @Published private(set) var restMove: String?
    @Published private(set) var liveReps: Int = 0
    @Published private(set) var lastAuto: (move: String, set: Int, reps: Int)?

    let store = SessionStore.shared
    let workout = WorkoutManager.shared
    private let detector = RepDetector()
    private var restTimer: Timer?
    private var restLeftWhenPaused: TimeInterval?
    private var undoTimer: Timer?
    private var restoring = false
    /// "Start lifting" from the warm-up: skip it even if not every item is ticked.
    private var warmupSkipped: String? = UserDefaults.standard.string(forKey: "fc.warmupSkipped")

    init() {
        detector.onRep = { [weak self] n in self?.liveReps = n }
        detector.onSet = { [weak self] n in self?.autoSet(reps: n) }
        workout.onTargetHit = { [weak self] mins, kcal, km, hr in
            self?.store.logCardio(minutes: mins, kcal: kcal, km: km, avgHR: hr, auto: true)
        }
        /* Banked (or discarded) on the phone: stop the Apple workout that started
           with the session, save it to Health, and go back to the start screen. */
        store.onCleared = { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                self.path = []
                if self.workout.running { await self.endWorkout() }
                self.phase = .idle
            }
        }
        restore()
    }

    /// Start the Apple workout, then tell the phone if Health is recording it.
    private func beginWorkout() async {
        await workout.start(.strength)
        /* running now keeps the app awake with the wrist down, so restRanOut's buzz
           lands; a notice queued before that would double it */
        if workout.running { cancelRestNotice() }
        if workout.healthRecording { store.reportWorkoutStarted() }
    }

    /// The first thing left to do: the warm-up (until a set is ticked), then an
    /// unfinished movement, else unlogged cardio.
    var nextRoute: Route? {
        guard let s = store.session else { return nil }
        if let w = s.warmup, !w.moves.isEmpty, !w.allDone, s.doneSets == 0, warmupSkipped != s.sid { return .warmup }
        if let m = s.moves.first(where: { !$0.complete }) { return .move(m.key) }
        if let c = s.cardio, !c.done { return .cardio }
        return nil
    }

    // MARK: start / pause / resume

    /// Start (or carry on with) the workout and land on the first thing to do.
    func start() {
        if phase == .paused { resume(); return }
        if phase == .idle {
            phase = .active
            /* the Health workout starts in the background; the wrist doesn't wait
               for it, so the movement opens instantly even before Health answers */
            if !workout.running { Task { await beginWorkout() } }
            if store.autoDetect { detector.start() }
            Buzz.start()
        }
        if let r = nextRoute { path = [r] }
    }

    /// From the warm-up: on to the first movement, ticked or not.
    func startLifting() {
        if let sid = store.session?.sid {
            warmupSkipped = sid
            UserDefaults.standard.set(sid, forKey: "fc.warmupSkipped")
        }
        start()
    }

    /// Pause from a movement (or cardio): freeze the workout and the rest clock,
    /// remember where you were, and go back to the home screen.
    func pause(at route: Route) {
        guard phase == .active else { return }
        pausedAt = route
        phase = .paused
        if workout.running && !workout.paused { workout.togglePause() }
        detector.stop()
        if let end = restEndsAt {
            restLeftWhenPaused = max(0, end.timeIntervalSinceNow)
            restTimer?.invalidate(); restTimer = nil
            restEndsAt = nil
            cancelRestNotice()
        }
        Buzz.stop()
        path = []
    }

    /// Pick up exactly where the pause left off: same screen, same rest time left.
    func resume() {
        guard phase == .paused else { return }
        phase = .active
        if workout.running && workout.paused { workout.togglePause() }
        if store.autoDetect && workout.kind != .cardio { detector.start() }
        if let left = restLeftWhenPaused, left > 0.5 { runRest(seconds: left, total: restTotal, move: restMove) }
        restLeftWhenPaused = nil
        Buzz.start()
        path = [pausedAt ?? nextRoute].compactMap { $0 }
        pausedAt = nil
    }

    func setAutoDetect(_ on: Bool) {
        store.autoDetect = on
        if on && phase == .active && workout.kind != .cardio { detector.start() } else { detector.stop() }
    }

    // MARK: sets

    /// Tick the next set of a movement (with the load and reps entered by hand,
    /// if any) and start its rest clock. A finished movement stays on screen with
    /// its checkmark; the wrist never moves on by itself, "Next" does.
    func completeNextSet(of move: WatchSession.Move, log: WatchSession.SetLog? = nil) {
        if phase == .idle { phase = .active; Task { await beginWorkout() } }
        guard let set = store.nextSet(of: move.key) else { return }
        let finished = store.setDone(move: move.key, set: set, true, log: log)
        Buzz.set()   // the phone buzzes the same light tap for every set, last one included
        restAfter(move, finished: finished)
    }

    func toggle(move: WatchSession.Move, set: Int) {
        store.setDone(move: move.key, set: set, !move.isDone(set))
        Buzz.set()
    }

    /// Rest after a set. After the last set of a movement it's the rest before
    /// the next one, unless nothing is left to do.
    private func restAfter(_ move: WatchSession.Move, finished: Bool) {
        if finished && nextRoute == nil { stopRest() } else { startRest(move.rest, move: move.key) }
    }

    /// Take a movement out of the session, and off the screen if it's showing.
    func remove(_ move: WatchSession.Move) {
        if restMove == move.key { stopRest() }
        if lastAuto?.move == move.key { lastAuto = nil }
        store.removeMove(move.key)
        path.removeAll { $0 == .move(move.key) }
        if pausedAt == .move(move.key) { pausedAt = nil }
    }

    private func autoSet(reps: Int) {
        liveReps = 0
        guard let m = store.currentMove, let set = store.nextSet(of: m.key) else { return }
        let finished = store.setDone(move: m.key, set: set, true, auto: true)
        Buzz.detectedSet()
        lastAuto = (m.key, set, reps)
        undoTimer?.invalidate()
        undoTimer = Timer.scheduledTimer(withTimeInterval: 8, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.lastAuto = nil }
        }
        restAfter(m, finished: finished)
    }

    func undoAuto() {
        guard let a = lastAuto else { return }
        store.setDone(move: a.move, set: a.set, false)
        lastAuto = nil
        stopRest()
    }

    // MARK: rest clock

    func startRest(_ seconds: Int, move: String? = nil) {
        guard seconds > 0 else { stopRest(); return }
        runRest(seconds: TimeInterval(seconds), total: seconds, move: move)
    }

    private func runRest(seconds: TimeInterval, total: Int, move: String?) {
        restTotal = total
        restMove = move
        restDoneAt = nil
        let end = Date().addingTimeInterval(seconds)
        restEndsAt = end
        restTimer?.invalidate()
        restTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.restRanOut(end) }
        }
        scheduleRestNotice(at: end)
    }

    /// The rest is up: buzz hard and say so, but stay on the same screen and the
    /// same set. During the workout the app keeps running with the wrist down,
    /// so this buzz lands even then. A timer that only fires once the app wakes
    /// again (no workout running) stays quiet: the notification already buzzed.
    private func restRanOut(_ end: Date) {
        guard restEndsAt == end else { return }
        restEndsAt = nil
        restTimer = nil
        if Date().timeIntervalSince(end) < 5 { Buzz.restDone() }
        restDoneAt = end
        cancelRestNotice()
    }

    /// ± on the running clock: moves its end, and the movement's rest with it,
    /// so the next set rests the same.
    func adjustRest(by delta: Int) {
        guard let end = restEndsAt else { return }
        let left = end.timeIntervalSinceNow + TimeInterval(delta)
        if let k = restMove, let m = store.session?.move(k) { store.setRest(move: k, m.rest + delta) }
        if left <= 0.5 { stopRest(); return }
        runRest(seconds: left, total: max(1, restTotal + delta), move: restMove)
    }

    func stopRest() {
        restTimer?.invalidate(); restTimer = nil
        restEndsAt = nil
        restLeftWhenPaused = nil
        restDoneAt = nil
        cancelRestNotice()
    }

    /// The "rest's up" banner, put away by hand.
    func dismissRestDone() { restDoneAt = nil }

    /* Without a workout running (Health declined, or it failed to start) watchOS
       suspends the app when the wrist drops and the timer above never fires, so
       a local notification carries the buzz instead. With a workout running the
       app stays awake and the timer is enough. */
    private static let restNoticeId = "fc.rest"

    private func scheduleRestNotice(at end: Date) {
        cancelRestNotice()
        guard !workout.running else { return }
        let center = UNUserNotificationCenter.current()
        let secs = end.timeIntervalSinceNow
        guard secs > 1 else { return }
        Task {
            guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
            /* the rest may have been skipped, or a workout started, during the await */
            guard self.restEndsAt == end, !self.workout.running else { return }
            let c = UNMutableNotificationContent()
            c.title = "Rest's up"
            c.body = "Back under the bar."
            c.sound = .default   // what makes the wrist tap
            let left = end.timeIntervalSinceNow
            guard left > 0.5 else { return }
            let req = UNNotificationRequest(identifier: Self.restNoticeId, content: c,
                                            trigger: UNTimeIntervalNotificationTrigger(timeInterval: left, repeats: false))
            try? await center.add(req)
        }
    }

    private func cancelRestNotice() {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [Self.restNoticeId])
        center.removeDeliveredNotifications(withIdentifiers: [Self.restNoticeId])
    }

    // MARK: cardio

    /// Start the conditioning block as its own Apple Watch workout. `pace` is
    /// "walk" or "run" for a treadmill, nil for a machine named by the block.
    func startCardio(_ c: WatchSession.Cardio, pace: String? = nil) async {
        detector.stop()
        phase = .active
        if workout.kind == .strength {
            let s = await workout.end(save: true)
            if s.saved { store.reportWorkout(kind: "strength", minutes: s.minutes, kcal: s.kcal, avgHR: s.avgHR) }
        }
        Buzz.start()
        await workout.start(.cardio, cardioStyle: c.style, cardioName: c.n, pace: pace, targetMinutes: c.target)
    }

    func logCardioByHand() {
        /* by hand: the longer of time moving and time elapsed, never shown as 0 */
        let secs = max(workout.movingSeconds, workout.elapsed)
        store.logCardio(minutes: max(1, Int((secs / 60).rounded(.up))), kcal: Int(workout.kcal.rounded()),
                        km: workout.km, avgHR: Int(workout.avgHeartRate.rounded()), auto: false)
        Buzz.set()
    }

    // MARK: finish

    func endWorkout(save: Bool = true) async {
        detector.stop(); stopRest()
        phase = .idle; pausedAt = nil
        guard let kind = workout.kind else { return }
        let s = await workout.end(save: save)
        /* only when Health really recorded it; otherwise the phone saves the session itself */
        if s.saved { store.reportWorkout(kind: kind.rawValue, minutes: s.minutes, kcal: s.kcal, avgHR: s.avgHR) }
    }

    /// The bank celebration on the wrist (nil when not showing).
    @Published private(set) var bankFx: (top: String, bottom: String)?

    /// Bank straight away (no confirmation), then go back to the start screen,
    /// ready to speak the next one, with the celebration playing over it.
    func bank() async {
        await endWorkout()
        store.bank()
        store.clearAfterBank()
        path = []
        clearSaved()
        bankFx = (BankFX.tops.randomElement() ?? "Banked.", BankFX.bottoms.randomElement() ?? "")
        try? await Task.sleep(nanoseconds: 3_200_000_000)
        bankFx = nil
    }

    // MARK: reset

    /// Throw this session away (discard) or swap it for a fresh one forged from
    /// the same criteria (reforge). The phone does the re-forge when it's in
    /// reach, so it stays the source of truth; otherwise the server does it.
    func reset(_ mode: ResetMode) async {
        guard let s = store.session else { return }
        /* a workout with nothing logged isn't worth a Health entry */
        await endWorkout(save: s.hasProgress)
        path = []
        clearSaved()
        Buzz.stop()

        if mode == .discard {
            store.sendReset("discard")
            store.clearLocal()
            return
        }

        let cfg = s.cfg
        store.reforging = true
        defer { store.reforging = false }

        var accepted = false
        if store.phoneReachable {
            /* WatchConnectivity can sit on an ack for a long time (a cold-launching
               phone, a stalled link); give it 4 s so the whole reset stays near 8 s */
            accepted = await withCheckedContinuation { (k: CheckedContinuation<Bool, Never>) in
                let once = ReplyOnce()
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) { if once.take() { k.resume(returning: false) } }
                store.sendReset("reforge") { ok in if once.take() { k.resume(returning: ok) } }
            }
            if accepted {
                /* the new session can beat this line; only drop the old one */
                if store.session?.sid == s.sid { store.clearLocal() }
                if await waitForNewSession(after: s.sid, seconds: 8) { return }
            }
        }

        /* phone away (or it didn't answer in time): forge it on the server. If the
           phone never took the reset, queue a discard for the old sid so it drops
           that session and adopts the forged one when the two reconnect. */
        if store.session?.sid == s.sid { store.clearLocal() }
        if !accepted { store.sendReset("discard", sid: s.sid) }
        if let cfg {
            do { try await store.reforgeOnServer(cfg: cfg); return } catch {}
        }
        /* Nothing worked: the old session is already off the wrist; make sure the phone drops it too. */
        if store.session == nil {
            store.startNote = "Couldn't re-forge — speak a new one"
            if accepted { store.sendReset("discard", sid: s.sid) }
        }
    }

    /// The phone answers a reforge by pushing a session with a new sid.
    private func waitForNewSession(after old: String, seconds: Double) async -> Bool {
        let until = Date().addingTimeInterval(seconds)
        while Date() < until {
            if let s = store.session, s.sid != old { return true }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        return store.session.map { $0.sid != old } ?? false
    }

    // MARK: persistence

    private struct Saved: Codable {
        var phase: String
        var route: String?
        var pausedAt: String?
        var restEndsAt: Double?
        var restTotal: Int
        var sid: String?
        var restMove: String? = nil
    }

    private func persist() {
        guard !restoring else { return }
        /* active: when the rest ends (epoch s); paused: the seconds that were left */
        let s = Saved(phase: phase.rawValue, route: path.last?.key, pausedAt: pausedAt?.key,
                      restEndsAt: phase == .paused ? restLeftWhenPaused : restEndsAt?.timeIntervalSince1970,
                      restTotal: restTotal, sid: store.session?.sid, restMove: restMove)
        if let d = try? JSONEncoder().encode(s) { UserDefaults.standard.set(d, forKey: "fc.coach") }
    }

    private func clearSaved() {
        UserDefaults.standard.removeObject(forKey: "fc.coach")
    }

    /// Back where you were after the app was closed: same screen, same phase,
    /// same rest time left. A saved state for some other session is ignored.
    private func restore() {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-fcDemo") { return }
        #endif
        guard let d = UserDefaults.standard.data(forKey: "fc.coach"),
              let saved = try? JSONDecoder().decode(Saved.self, from: d),
              let sid = store.session?.sid, saved.sid == sid,
              let p = Phase(rawValue: saved.phase), p != .idle else { clearSaved(); return }
        restoring = true
        defer { restoring = false; persist() }
        phase = p
        restTotal = saved.restTotal
        restMove = saved.restMove
        if p == .paused {
            pausedAt = Route(key: saved.pausedAt)
            /* while paused the saved value is the seconds left, not a time of day */
            if let left = saved.restEndsAt, left > 0.5 { restLeftWhenPaused = left }
        } else {
            if let r = Route(key: saved.route) { path = [r] }
            if let end = saved.restEndsAt.map(Date.init(timeIntervalSince1970:)), end.timeIntervalSinceNow > 0.5 {
                runRest(seconds: end.timeIntervalSinceNow, total: saved.restTotal, move: saved.restMove)
            }
            if store.autoDetect && workout.kind != .cardio && Route(key: saved.route) != .cardio { detector.start() }
        }
    }
}
