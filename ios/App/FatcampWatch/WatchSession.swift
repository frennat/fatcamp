import Foundation

/// The session as the phone hands it over: deliberately small, display-ready,
/// and free of anything the wrist doesn't need (no 3D, no muscle maps).
/// The phone stays the source of truth; the watch only reports what you did.
struct WatchSession: Codable, Equatable {
    var sid: String            // the session's creation time on the phone; ties every event to one session
    var title: String
    var effort: Int            // 1–4
    var unit: String           // "lb" | "kg"
    var streak: Int
    var points: Int            // points on offer
    var moves: [Move]
    var cardio: Cardio?
    /* newer phones also send these; an older payload simply leaves them nil */
    var loc: String? = nil     // "private" | "public"
    var bw: Bool? = nil        // bodyweight movements included
    var place: String? = nil   // display label: "🔒 Private", "🌎 Snap Fitness — East Aurora"
    var cfg: String? = nil     // the criteria it was forged from, as a JSON string; carried opaquely for a re-forge
    var warmup: Warmup? = nil

    struct Move: Codable, Equatable, Identifiable {
        var i: Int             // index in the phone's move list
        var n: String          // name
        var sets: Int
        var reps: String       // already formatted: "8–10", "45 s", "8 each"
        var rest: Int          // seconds
        var done: [Bool]
        var claimed: Bool
        var failure: Bool
        var weight: String
        var a: String? = nil   // the phone's 3D motion key; the watch no longer draws it, kept so old payloads decode
        var cls: String        // comp | acc | iso | core
        /* newer phones also send these (older payloads leave them nil) */
        var k: String? = nil   // stable per-slot key; survives adds and removes, unlike `i`
        var mid: String? = nil // catalogue id
        var sl: [SetLog?]? = nil   // what was actually lifted, per set (nil = not entered)
        var id: String { key }

        /// What the wrist addresses a movement by. The phone's key when it sent
        /// one; otherwise the index, which is all an older phone knows.
        var key: String { k ?? "#\(i)" }

        func log(_ set: Int) -> SetLog? {
            guard let sl, set < sl.count else { return nil }
            return sl[set]
        }

        var doneCount: Int { done.prefix(sets).filter { $0 }.count }
        var complete: Bool { doneCount >= sets }
        func isDone(_ set: Int) -> Bool { set < done.count && done[set] }
    }

    /// Load and reps entered by hand for one set. `w` is text, as the phone keeps
    /// it ("60", "62.5", "" for bodyweight).
    struct SetLog: Codable, Equatable {
        var w: String
        var r: Int
    }

    /// The movement a key names. A bare number (a route saved by an older build)
    /// still finds the movement at that index. No key from this build is a bare
    /// number ("#n", a phone uid, "i:n:id", "w:uuid"), so it can't hit the wrong one.
    func move(_ key: String) -> Move? {
        if let m = moves.first(where: { $0.key == key }) { return m }
        if let i = Int(key) { return moves.first { $0.i == i } }
        return nil
    }

    struct Cardio: Codable, Equatable {
        var n: String          // movement name, e.g. "Treadmill Run"
        var style: String      // treadmill | steady | intervals | finisher
        var styleName: String
        var mins: Int          // planned total minutes
        var target: Int        // minutes that count as "done" — the main block
        var segs: [Seg]
        var done: Bool
        var doneMins: Int?

        struct Seg: Codable, Equatable { var k: String; var v: String }

        /// The workout type Health should file it under.
        var isWalkOrRun: Bool {
            let l = n.lowercased()
            return style == "treadmill" || l.contains("run") || l.contains("treadmill") || l.contains("walk")
        }
    }

    /// 2–3 easy movements for the area being trained. It never counts toward
    /// sets, points or progress; it's there so the first working set isn't cold.
    struct Warmup: Codable, Equatable {
        var mins: Int
        var moves: [Item]

        struct Item: Codable, Equatable, Identifiable {
            var i: Int
            var n: String
            var dose: String
            var done: Bool
            var id: Int { i }
        }

        var allDone: Bool { !moves.isEmpty && moves.allSatisfy(\.done) }
    }

    var totalSets: Int { moves.reduce(0) { $0 + $1.sets } }
    var doneSets: Int { moves.reduce(0) { $0 + $1.doneCount } }
    var progress: Double { totalSets == 0 ? 0 : Double(doneSets) / Double(totalSets) }
    /// Anything logged at all: what decides whether a reset asks first and
    /// whether the Health workout is worth keeping.
    var hasProgress: Bool { doneSets > 0 || (cardio?.done ?? false) }
}
