import SwiftUI

/// Today's session at a glance, condensed: a header with the ring, one row of
/// three round buttons (Start/Continue/Resume, Reset, Bank), then every
/// movement one tap away. With no session the start screen shows instead.
struct SessionView: View {
    @EnvironmentObject var store: SessionStore
    @EnvironmentObject var coach: Coach
    @EnvironmentObject var workout: WorkoutManager
    @State private var askReset = false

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

            if let a = coach.lastAuto, let m = s.moves.first(where: { $0.i == a.move }) {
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
                    NavigationLink(value: Route.move(m.i)) { MoveRow(move: m) }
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

struct RestPill: View {
    @EnvironmentObject var coach: Coach
    var body: some View {
        if let end = coach.restEndsAt {
            HStack {
                Image(systemName: "timer").foregroundStyle(Color.fcAccent)
                Text("Rest").fcEyebrow(9, color: .white)
                Spacer()
                Text(timerInterval: Date()...end, countsDown: true).font(FC.num(18))
                Button { coach.stopRest() } label: { Image(systemName: "forward.fill") }
                    .buttonStyle(.plain)
            }
        }
    }
}

func timeString(_ t: TimeInterval) -> String {
    let s = Int(t)
    return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
                     : String(format: "%d:%02d", s / 60, s % 60)
}
