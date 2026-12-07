import SwiftUI

/// One movement: the sets as dots, a big "set done" button beside the pause
/// button, the rest clock, and below them what was lifted, the movement's rest
/// and a way to take it out of the session.
struct MoveView: View {
    let moveKey: String
    @EnvironmentObject var store: SessionStore
    @EnvironmentObject var coach: Coach
    @EnvironmentObject var workout: WorkoutManager
    @State private var logging = false
    @State private var askRemove = false
    @State private var showReplay = false

    private var move: WatchSession.Move? { store.session?.move(moveKey) }
    private var unit: String { store.session?.unit ?? "lb" }

    var body: some View {
        ScrollView {
            if let m = move {
                VStack(alignment: .leading, spacing: 8) {
                    if let s = store.session {
                        /* the whole session, not this movement: climbs with every set logged */
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text("\(Int((s.progress * 100).rounded()))%")
                                .font(FC.display(22)).foregroundStyle(Color.fcAccent)
                                .contentTransition(.numericText())
                                .animation(.easeOut(duration: 0.3), value: s.doneSets)
                            Text("of session").fcEyebrow(9)
                            Spacer(minLength: 0)
                            /* the movement's replay: a small mark, nothing more */
                            if Replays.has(m.mid) {
                                Button { showReplay = true } label: {
                                    Image("BankMark").resizable().frame(width: 24, height: 24).clipShape(Circle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Show how to do \(m.n)")
                            }
                        }
                        ProgressView(value: s.progress).tint(.fcAccent)
                    }
                    Text(m.n).fcHeading(18)
                    Text("\(m.sets) × \(m.reps)\(m.failure ? " · to failure" : "") · \(m.rest)s rest").fcEyebrow(9)
                    if !m.weight.isEmpty {
                        Text("\(m.weight) \(unit)").font(FC.num(14)).foregroundStyle(Color.fcPaper)
                    }
                    if store.pendingKeys.contains(m.key) {
                        Text("Added here · syncs with the phone").fcEyebrow(8)
                    }

                    HStack(spacing: 6) {
                        ForEach(0..<m.sets, id: \.self) { i in
                            Button { coach.toggle(move: m, set: i) } label: {
                                Circle()
                                    .fill(m.isDone(i) ? Color.fcAccent : Color.white.opacity(0.15))
                                    .frame(width: 20, height: 20)
                                    .overlay(Text("\(i + 1)").font(FC.num(10, .bold)))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Set \(i + 1) \(m.isDone(i) ? "done" : "not done")")
                        }
                    }
                    .padding(.vertical, 2)

                    logged(m)

                    if coach.restEndsAt != nil || coach.restDoneAt != nil { RestPill() }

                    if let a = coach.lastAuto, a.move == m.key {
                        UndoBanner(text: "Set \(a.set + 1) logged from motion (\(a.reps) reps)") { coach.undoAuto() }
                    } else if workout.kind == .strength, store.autoDetect, coach.liveReps > 0,
                              store.currentMove?.key == m.key {
                        Text("Counting · \(coach.liveReps) reps").fcEyebrow(9, color: .fcAccent)
                    }

                    if m.complete {
                        Label {
                            Text(m.claimed ? "Done · points claimed" : "Done").fcEyebrow(10, color: .fcAccent)
                        } icon: {
                            Image(systemName: "checkmark.seal.fill").foregroundStyle(Color.fcAccent)
                        }
                        /* nothing moves on by itself any more: the next movement is one tap */
                        if let next = coach.nextRoute, next != .move(m.key) {
                            Button { coach.path = [next] } label: {
                                Label("Next", systemImage: "arrow.right").fcHeading(14, lines: 1)
                                    .frame(maxWidth: .infinity)
                            }
                            .tint(.fcAccent)
                            .buttonStyle(.borderedProminent)
                        }
                    } else {
                        HStack(spacing: 6) {
                            if coach.phase == .active {
                                Button { coach.pause(at: .move(m.key)) } label: {
                                    Image(systemName: "pause.fill").font(.system(size: 18, weight: .bold))
                                        .frame(width: 44, height: 44)
                                }
                                .buttonStyle(.bordered)
                                .clipShape(Circle())
                                .accessibilityLabel("Pause workout")
                            }
                            Button {
                                coach.completeNextSet(of: m)
                            } label: {
                                Text("Set \((store.nextSet(of: m.key) ?? 0) + 1) done")
                                    .fcHeading(16, lines: 1)
                                    .frame(maxWidth: .infinity)
                            }
                            .tint(.fcAccent)
                            .buttonStyle(.borderedProminent)
                        }
                        /* the one-tap button above stays the fast path; this one
                           records what was actually on the bar */
                        Button { logging = true } label: {
                            Label("Log load & reps", systemImage: "square.and.pencil")
                                .font(FC.mono(11, .semibold)).frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    }

                    RestStepper(seconds: m.rest) { store.setRest(move: m.key, $0) }
                        .padding(.top, 4)

                    if (store.session?.moves.count ?? 0) > 1 {
                        Button(role: .destructive) { askRemove = true } label: {
                            Label("Remove movement", systemImage: "trash").font(FC.mono(10, .semibold))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .padding(.top, 2)
                    }
                }
                .padding(.horizontal, 4)
                .sheet(isPresented: $logging) {
                    SetLogSheet(move: m, set: store.nextSet(of: m.key) ?? 0, unit: unit) { log in
                        logging = false
                        coach.completeNextSet(of: m, log: log)
                    }
                }
                .confirmationDialog("Remove \(m.n)?", isPresented: $askRemove, titleVisibility: .visible) {
                    Button("Remove", role: .destructive) { coach.remove(m) }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text(m.doneCount > 0 ? "Its logged sets go with it." : "It comes out of today's session.")
                }
            } else {
                Text("This movement was removed or swapped on the phone.").font(.footnote)
            }
        }
        .navigationTitle(move.map { "\($0.doneCount)/\($0.sets)" } ?? "")
        .sheet(isPresented: $showReplay) {
            if let m = move, let mid = m.mid { ReplaySheet(name: m.n, mid: mid) }
        }
    }

    /// One line per set that has a load or reps logged: "1 · 60 lb × 8".
    @ViewBuilder private func logged(_ m: WatchSession.Move) -> some View {
        let rows = (0..<m.sets).compactMap { i in m.log(i).map { (i, $0) } }
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: 1) {
                ForEach(rows, id: \.0) { i, l in
                    Text("\(i + 1) · \(l.w.isEmpty ? "BW" : "\(l.w) \(unit)") × \(l.r)")
                        .font(FC.num(11)).foregroundStyle(Color.fcPaper)
                }
            }
        }
    }
}

/// The movement's rest between sets, 15 s at a time (0–10 min).
struct RestStepper: View {
    let seconds: Int
    let change: (Int) -> Void

    var body: some View {
        HStack(spacing: 6) {
            Button { change(seconds - 15) } label: { Image(systemName: "minus") }
                .buttonStyle(.bordered).frame(width: 40)
                .disabled(seconds <= 0)
                .accessibilityLabel("Shorter rest")
            VStack(spacing: 0) {
                Text(seconds == 0 ? "None" : timeString(TimeInterval(seconds))).font(FC.num(15))
                Text("Rest").fcEyebrow(7)
            }
            .frame(maxWidth: .infinity)
            Button { change(seconds + 15) } label: { Image(systemName: "plus") }
                .buttonStyle(.bordered).frame(width: 40)
                .disabled(seconds >= 600)
                .accessibilityLabel("Longer rest")
        }
    }
}

/// Load and reps for the set being logged, picked with the Digital Crown.
/// Starts on the movement's prescribed load and the low end of its reps.
struct SetLogSheet: View {
    let move: WatchSession.Move
    let set: Int
    let unit: String
    let done: (WatchSession.SetLog) -> Void

    @State private var load: Double
    @State private var reps: Int

    /* lb in 2.5s, kg in 1.25s: the smallest plates either side of the bar */
    private var step: Double { unit == "kg" ? 1.25 : 2.5 }
    private var loads: [Double] { stride(from: 0, through: unit == "kg" ? 300 : 700, by: step).map { $0 } }

    init(move: WatchSession.Move, set: Int, unit: String, done: @escaping (WatchSession.SetLog) -> Void) {
        self.move = move; self.set = set; self.unit = unit; self.done = done
        let step = unit == "kg" ? 1.25 : 2.5
        /* the last logged set first (the bar is probably still loaded), then the prescription */
        let last = (0..<set).reversed().compactMap { move.log($0) }.first
        let w = Self.number(last?.w ?? move.weight) ?? 0
        _load = State(initialValue: (w / step).rounded() * step)
        _reps = State(initialValue: last?.r ?? Self.lowReps(move.reps))
    }

    /// "8–10" → 8, "12" → 12, "to failure" → 10.
    static func lowReps(_ s: String) -> Int {
        let digits = s.prefix { !$0.isNumber }.count
        let n = s.dropFirst(digits).prefix { $0.isNumber }
        return Int(n).map { min(100, max(1, $0)) } ?? 10
    }

    var body: some View {
        VStack(spacing: 6) {
            Text("Set \(set + 1)").fcEyebrow(9)
            HStack(spacing: 4) {
                Picker(selection: $load) {
                    ForEach(loads, id: \.self) { v in
                        Text(v == 0 ? "BW" : Self.fmt(v)).font(FC.num(16)).tag(v)
                    }
                } label: { Text(unit).fcEyebrow(8) }
                Picker(selection: $reps) {
                    ForEach(0...100, id: \.self) { r in Text("\(r)").font(FC.num(16)).tag(r) }
                } label: { Text("reps").fcEyebrow(8) }
            }
            .pickerStyle(.wheel)
            .frame(height: 72)
            Button {
                done(.init(w: load == 0 ? "" : Self.fmt(load), r: reps))
            } label: {
                Text("Log set \(set + 1)").fcHeading(14, lines: 1).frame(maxWidth: .infinity)
            }
            .tint(.fcAccent)
            .buttonStyle(.borderedProminent)
        }
    }

    /// The number a load starts with: "60" → 60, "62.5 lb" → 62.5, "" → nil.
    static func number(_ s: String) -> Double? {
        Double(s.trimmingCharacters(in: .whitespaces).prefix { $0.isNumber || $0 == "." })
    }

    /// 60 → "60", 62.5 → "62.5", 61.25 → "61.25".
    static func fmt(_ v: Double) -> String {
        v == v.rounded() ? String(Int(v)) : String(format: "%g", v)
    }
}
