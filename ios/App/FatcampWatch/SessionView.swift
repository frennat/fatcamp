import SwiftUI

/// Today's session at a glance, condensed: a header with the ring, one row of
/// three round buttons (Start/Continue/Resume, Reset, Bank), then every
/// movement one tap away. With no session the start screen shows instead.
struct SessionView: View {
    @EnvironmentObject var store: SessionStore
    @EnvironmentObject var coach: Coach
    @EnvironmentObject var workout: WorkoutManager
    @State private var askReset = false
    @State private var adding = false
    @State private var removing: WatchSession.Move?

    var body: some View {
        Group {
            if let s = store.session { session(s) } else { StartView() }
        }
        .toolbar {
            if store.session != nil {
                ToolbarItem(placement: .topBarLeading) {
                    Text("FATCAMP").font(FC.display(14)).tracking(-0.3).foregroundStyle(Color.fcAccent)
                }
            }
        }
    }

    private func session(_ s: WatchSession) -> some View {
        List {
            header(s)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 0, leading: 4, bottom: 2, trailing: 4))

            controls(s)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 2, leading: 0, bottom: 4, trailing: 0))

            if let a = coach.lastAuto, let m = s.move(a.move) {
                UndoBanner(text: "\(m.n): set \(a.set + 1) logged (\(a.reps) reps)") { coach.undoAuto() }
            }

            if let w = s.warmup, !w.moves.isEmpty {
                NavigationLink(value: Route.warmup) {
                    HStack(spacing: 8) {
                        Image(systemName: w.allDone ? "checkmark.circle.fill" : "flame")
                            .font(.system(size: 13)).foregroundStyle(Color.fcAccent).frame(width: 18)
                        Text("Warm-up · ~\(w.mins) min").fcHeading(13, lines: 1)
                        Spacer(minLength: 0)
                        Text("\(w.moves.filter(\.done).count)/\(w.moves.count)").font(FC.num(11)).foregroundStyle(Color.fcDim)
                    }
                    .opacity(w.allDone ? 0.6 : 1)
                }
            }

            Section {
                ForEach(s.moves) { m in
                    NavigationLink(value: Route.move(m.key)) { MoveRow(move: m) }
                        .swipeActions(edge: .trailing) {
                            if s.moves.count > 1 {
                                Button(role: .destructive) { removing = m } label: {
                                    Label("Remove", systemImage: "trash")
                                }
                            }
                        }
                }
                Button { adding = true } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "plus.magnifyingglass")
                            .font(.system(size: 13)).foregroundStyle(Color.fcAccent).frame(width: 18)
                        Text("Add movement").fcHeading(13, lines: 1)
                        Spacer(minLength: 0)
                    }
                }
                if let c = s.cardio {
                    NavigationLink(value: Route.cardio) {
                        HStack(spacing: 8) {
                            Image(systemName: c.done ? "checkmark.circle.fill" : "figure.run")
                                .font(.system(size: 13)).foregroundStyle(Color.fcAccent).frame(width: 18)
                            Text(c.n).fcHeading(13, lines: 1)
                            Spacer(minLength: 0)
                            Text("\(c.mins)m").font(FC.num(11)).foregroundStyle(Color.fcDim)
                        }
                        .opacity(c.done ? 0.6 : 1)
                    }
                }
            } header: { Text("Movements").fcEyebrow(8) }

            Section {
                Toggle(isOn: Binding(get: { store.autoDetect }, set: { coach.setAutoDetect($0) })) {
                    Text("Auto-detect sets · beta").fcEyebrow(8, color: .white)
                }
                .controlSize(.mini)
            } footer: {
                Text(store.phoneReachable ? "Phone connected" : "Phone away · syncs later").fcEyebrow(8)
            }
        }
        .confirmationDialog("Reset this session?", isPresented: $askReset, titleVisibility: .visible) {
            Button("Re-forge") { Task { await coach.reset(.reforge) } }
            Button("Discard", role: .destructive) { Task { await coach.reset(.discard) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(s.hasProgress ? "Logged sets on this one are thrown away." : "Same criteria, fresh movements — or none.")
        }
        .confirmationDialog("Remove \(removing?.n ?? "movement")?",
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible) {
            Button("Remove", role: .destructive) { if let m = removing { coach.remove(m) }; removing = nil }
            Button("Cancel", role: .cancel) { removing = nil }
        } message: {
            Text((removing?.doneCount ?? 0) > 0 ? "Its logged sets go with it." : "It comes out of today's session.")
        }
        .sheet(isPresented: $adding) { AddMoveView { adding = false } }
    }

    /// Ring, title and one eyebrow line. While the workout runs, heart rate and
    /// time replace the eyebrow.
    private func header(_ s: WatchSession) -> some View {
        HStack(spacing: 8) {
            ProgressRing(progress: s.progress, lineWidth: 4)
                .frame(width: 34, height: 34)
                .overlay(Text("\(s.doneSets)").font(FC.num(12)))
            VStack(alignment: .leading, spacing: 2) {
                Text(s.title).fcHeading(16, lines: 1)
                if coach.phase == .active, workout.running {
                    HStack(spacing: 4) {
                        Image(systemName: "heart.fill").font(.system(size: 9)).foregroundStyle(Color.fcAccent)
                        Text(workout.heartRate > 0 ? "\(Int(workout.heartRate))" : "--").font(FC.num(11))
                        Text("·").foregroundStyle(Color.fcDim)
                        Text(timeString(workout.elapsed)).font(FC.num(11))
                    }
                } else {
                    Text(eyebrow(s)).fcEyebrow(8).lineLimit(2).minimumScaleFactor(0.8)
                }
            }
            Spacer(minLength: 0)
        }
    }

    private func eyebrow(_ s: WatchSession) -> String {
        var bits: [String] = []
        /* "🌎 Snap Fitness — East Aurora" → "🌎 Snap Fitness": the wrist has room for the gym, not the branch */
        if let p = s.place?.components(separatedBy: " — ").first, !p.isEmpty { bits.append(p) }
        bits.append("\(s.doneSets)/\(s.totalSets) sets")
        bits.append("\(s.points) pts")
        return bits.joined(separator: " · ")
    }

    /// Start → goes to the first unfinished thing. While active → Continue.
    /// After a pause → Resume, which lands exactly where you paused.
    private func controls(_ s: WatchSession) -> some View {
        let primary: (String, String) = {
            switch coach.phase {
            case .idle:   return ("Start workout", "play.fill")
            case .active: return ("Continue", "arrow.right")
            case .paused: return ("Resume", "play.fill")
            }
        }()
        return HStack(spacing: 10) {
            RoundButton(icon: primary.1, label: primary.0, prominent: true) { coach.start() }
                .disabled(coach.nextRoute == nil && coach.phase != .paused)
            RoundButton(icon: "arrow.counterclockwise", label: "Reset") { askReset = true }
            RoundButton(icon: "checkmark.seal.fill", label: "Bank it") { Task { await coach.bank() } }
                .disabled(!s.hasProgress)
        }
        .frame(maxWidth: .infinity)
    }
}

/// A round icon button, about 40 pt, used three across under the header.
struct RoundButton: View {
    let icon: String
    let label: String
    var prominent = false
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(prominent ? Color.white : Color.fcPaper)
                .frame(width: 42, height: 42)
                .background(Circle().fill(prominent ? Color.fcAccent : Color.white.opacity(0.16)))
                .opacity(enabled ? 1 : 0.35)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

struct MoveRow: View {
    let move: WatchSession.Move
    var body: some View {
        HStack(spacing: 8) {
            ProgressRing(progress: Double(move.doneCount) / Double(max(1, move.sets)), lineWidth: 2.5)
                .frame(width: 16, height: 16)
                .overlay { if move.complete { Image(systemName: "checkmark").font(.system(size: 7, weight: .heavy)) } }
            Text(move.n).fcHeading(13, lines: 1)
            Spacer(minLength: 2)
            Text("\(move.sets)×\(move.reps)").font(FC.num(11)).foregroundStyle(Color.fcDim)
                .lineLimit(1).minimumScaleFactor(0.7)
        }
        .opacity(move.complete ? 0.6 : 1)
    }
}

struct ProgressRing: View {
    var progress: Double
    var lineWidth: CGFloat
    var body: some View {
        ZStack {
            Circle().stroke(Color.white.opacity(0.15), lineWidth: lineWidth)
            Circle().trim(from: 0, to: max(0.001, min(1, progress)))
                .stroke(Color.fcAccent, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.easeOut(duration: 0.3), value: progress)
        }
    }
}

struct UndoBanner: View {
    let text: String
    let undo: () -> Void
    var body: some View {
        HStack {
            Image(systemName: "waveform.path.ecg").foregroundStyle(Color.fcAccent)
            Text(text).font(.caption2).lineLimit(2)
            Spacer(minLength: 0)
            Button("Undo", action: undo).font(FC.mono(10, .semibold)).buttonStyle(.bordered)
        }
    }
}

/// The rest clock while it runs (with ±15 s, which also changes the
/// movement's rest), then "Rest's up" counting the overtime until the next set
/// is logged. Nothing moves on when it runs out.
struct RestPill: View {
    @EnvironmentObject var coach: Coach
    var body: some View {
        if let end = coach.restEndsAt {
            VStack(spacing: 4) {
                HStack {
                    Image(systemName: "timer").foregroundStyle(Color.fcAccent)
                    Text("Rest").fcEyebrow(9, color: .white)
                    Spacer()
                    Text(timerInterval: Date()...end, countsDown: true).font(FC.num(18))
                    Button { coach.stopRest() } label: { Image(systemName: "forward.fill") }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Skip rest")
                }
                HStack(spacing: 6) {
                    Button("−15s") { coach.adjustRest(by: -15) }
                    Button("+15s") { coach.adjustRest(by: 15) }
                }
                .font(FC.mono(10, .semibold))
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
        } else if let done = coach.restDoneAt {
            HStack {
                Image(systemName: "bell.fill").foregroundStyle(Color.fcAccent)
                Text("Rest's up").fcEyebrow(9, color: .fcAccent)
                Spacer()
                Text(timerInterval: done...Date.distantFuture, countsDown: false).font(FC.num(14))
                    .foregroundStyle(Color.fcDim)
                Button { coach.dismissRestDone() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss")
            }
        }
    }
}

/// Search the phone's movement catalogue and add one to today's session.
/// Type, scribble or dictate into the field; the list narrows as you go.
struct AddMoveView: View {
    @EnvironmentObject var store: SessionStore
    let done: () -> Void
    @State private var query = ""

    var body: some View {
        let hits = CatalogItem.search(query, in: store.catalog)
        List {
            TextField("Search movements", text: $query)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if store.catalog.isEmpty {
                Text("Open Fatcamp on your phone once to load the movement list.").font(.footnote)
                    .foregroundStyle(Color.fcDim)
            } else if hits.isEmpty {
                Text("Nothing matches \"\(query)\".").font(.footnote).foregroundStyle(Color.fcDim)
            }
            ForEach(hits.prefix(80)) { item in
                Button {
                    store.addMove(item)
                    Buzz.set()
                    done()
                } label: {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(item.n).fcHeading(13, lines: 2)
                        Text(Self.className(item.c)).fcEyebrow(7)
                    }
                }
            }
        }
        .navigationTitle("Add")
    }

    static func className(_ c: String) -> String {
        switch c {
        case "comp": return "Compound"
        case "acc":  return "Accessory"
        case "iso":  return "Isolation"
        case "core": return "Core"
        default:     return c
        }
    }
}

func timeString(_ t: TimeInterval) -> String {
    let s = Int(t)
    return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
                     : String(format: "%d:%02d", s / 60, s % 60)
}
