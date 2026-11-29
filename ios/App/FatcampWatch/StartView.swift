import SwiftUI
import WatchConnectivity

/// No session yet: the start screen. Top to bottom, on one screen:
///   * the Fatcamp mark, the only button for speaking;
///   * where you are: 🔒 Private / 🌎 Public (Public every time the app opens);
///   * BODYWEIGHT at the bottom: green = include bodyweight moves, red = leave them out.
///
/// Tap the mark and the mic opens right here: the mark stays put, rings breathe
/// with your voice, and it stops on its own when you stop talking (or tap the
/// mark again). The phone turns the clip into words, the forge turns the words
/// into a session, and the session screen takes over. With the phone away the
/// mic hands off to system dictation instead.
struct StartView: View {
    @EnvironmentObject var store: SessionStore
    @EnvironmentObject var coach: Coach
    /// Opened from the widget: go straight to listening.
    var autoListen = false
    /// Presented over a session (widget tap): called when it's done or cancelled.
    var onFinish: (() -> Void)? = nil

    enum Stage: Equatable { case idle, listening, hearing, dictate, forging, failed(String) }
    @State private var stage: Stage = .idle
    @StateObject private var mic = MicRecorder()
    @State private var pulse = false
    @State private var spin = false

    private let blue = Color(red: 0.31, green: 0.85, blue: 1.0)    // #4FD9FF, the mark's bolt
    private let green = Color(red: 0x34 / 255, green: 0xC7 / 255, blue: 0x59 / 255)   // #34C759
    private let red = Color(red: 0xFF / 255, green: 0x45 / 255, blue: 0x3A / 255)     // #FF453A

    private var busy: Bool { stage != .idle && !isFailed || store.reforging }
    private var isFailed: Bool { if case .failed = stage { return true }; return false }
    private var spinning: Bool { stage == .forging || store.reforging }

    var body: some View {
        /* sized to the screen: 92 pt on a 45/46 mm, smaller on a 40/41/42 mm so
           Bodyweight still sits on the bottom with no scrolling */
        GeometryReader { geo in
            let tight = geo.size.height < 190
            screen(mark: min(92, geo.size.height * 0.42), captionH: tight ? 26 : 34, gap: tight ? 3 : 6)
        }
        .ignoresSafeArea(edges: .bottom)
        .animation(.easeInOut(duration: 0.25), value: stage)
        .animation(.easeInOut(duration: 0.25), value: store.reforging)
        .onAppear {
            pulse = true
            /* a Reset → Re-forge lands here already spinning; onChange won't see that */
            spin = spinning
            /* over a session (the cover) speakNow keeps the cover up, so leave it set */
            if autoListen { openMic() }
            else if coach.speakNow { coach.speakNow = false; openMic() }
            #if DEBUG
            debugHooks()
            #endif
        }
        .onChange(of: coach.speakNow) { _, now in
            if now && onFinish == nil { coach.speakNow = false; openMic() }
        }
        .onChange(of: spinning, initial: true) { _, s in spin = s }
        .onDisappear { mic.cancel() }
    }

    private func screen(mark d: CGFloat, captionH: CGFloat, gap: CGFloat) -> some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            mark(d)
            caption
                .frame(height: captionH, alignment: .top)
                .padding(.top, gap)
            Spacer(minLength: gap - 2)
            LocSlider(sel: $store.selLoc)
                .opacity(busy ? 0.3 : 1)
                .disabled(busy)
            Spacer(minLength: gap)
            Button {
                store.selBW.toggle()
                Buzz.set()
            } label: {
                Text("Bodyweight").fcEyebrow(12, color: store.selBW ? green : red)
                    .frame(maxWidth: .infinity, minHeight: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(busy ? 0.3 : 1)
            .disabled(busy)
            .accessibilityLabel("Bodyweight movements")
            .accessibilityValue(store.selBW ? "Included" : "Excluded")
        }
        .padding(.horizontal, 2)
    }

    // MARK: the mark

    private func mark(_ d: CGFloat) -> some View {
        ZStack {
            /* the mic level: three rings that swell with your voice */
            ForEach(0..<3) { i in
                Circle()
                    .stroke(Color.fcAccent.opacity(0.75 - Double(i) * 0.2), lineWidth: 2)
                    .frame(width: d, height: d)
                    .scaleEffect(1.04 + mic.level * (0.16 + Double(i) * 0.14) + (stage == .hearing ? 0.06 : 0))
                    .opacity(stage == .listening || stage == .hearing ? 1 : 0)
                    .animation(.linear(duration: 0.08), value: mic.level)
            }
            Button { tapMark() } label: {
                Image("BankMark").resizable().frame(width: d, height: d).clipShape(Circle())
                    .shadow(color: blue.opacity(pulse ? 0.55 : 0.25), radius: pulse ? 12 : 5)
                    .scaleEffect(stage == .idle && !store.reforging ? (pulse ? 1.03 : 0.97) : 1)
                    .animation(.easeInOut(duration: 1.6).repeatForever(autoreverses: true), value: pulse)
                    .rotationEffect(.degrees(spin ? 360 : 0))
                    .animation(spin ? .linear(duration: 1.1).repeatForever(autoreverses: false) : .default, value: spin)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(stage == .listening ? "Stop listening" : "Speak a workout")
        }
        .frame(width: d + 28, height: d + 8)
    }

    // MARK: the line under the mark

    @ViewBuilder private var caption: some View {
        VStack(spacing: 3) {
            if store.reforging {
                Text("Re-forging").fcEyebrow(10, color: .white)
            } else {
                switch stage {
                case .idle:
                    Text(store.startNote ?? "Tap · say the lift").fcEyebrow(9, color: store.startNote == nil ? .fcDim : .fcPaper)
                        .multilineTextAlignment(.center).lineLimit(2)
                case .listening:
                    Text("Listening").fcEyebrow(10, color: .fcAccent)
                    cancel
                case .hearing:
                    Text("Hearing you").fcEyebrow(10, color: .white)
                    cancel
                case .dictate:
                    TextFieldLink(prompt: Text("Push day, go hard")) {
                        HStack(spacing: 5) {
                            Image(systemName: "mic.fill").font(.system(size: 12, weight: .bold)).foregroundStyle(Color.fcAccent)
                            Text("Phone's away — tap to dictate").fcEyebrow(8, color: .white)
                                .multilineTextAlignment(.leading).lineLimit(2)
                        }
                    } onSubmit: { text in
                        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard t.count > 1 else { return }
                        go(t)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dictate your workout")
                    cancel
                case .forging:
                    Text("Forging").fcEyebrow(10, color: .white)
                case .failed(let msg):
                    Text(msg).font(.system(size: 11)).foregroundStyle(Color.fcPaper)
                        .multilineTextAlignment(.center).lineLimit(2).minimumScaleFactor(0.8)
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var cancel: some View {
        Button("Cancel") { reset() }
            .font(.system(size: 10)).foregroundStyle(Color.fcDim).buttonStyle(.plain)
    }

    // MARK: the flow

    private func tapMark() {
        switch stage {
        case .listening: mic.stop()            // done talking: send what we have
        case .hearing, .forging: break
        default: if !store.reforging { openMic() }
        }
    }

    private func openMic() {
        guard stage != .forging, stage != .listening, stage != .hearing else { return }
        store.startNote = nil
        Buzz.set()
        /* no phone in reach, no one to turn audio into words: dictation it is.
           Asked live: the cached flag is false until activation lands, which a
           widget cold launch beats. Still activating counts as reachable;
           PhoneEars falls back to dictation if the phone never answers. */
        let wc = WCSession.default
        guard wc.activationState != .activated || wc.isReachable else { stage = .dictate; return }
        stage = .listening
        Task {
            guard await MicRecorder.requestPermission(), stage == .listening else {
                if stage == .listening { stage = .dictate }
                return
            }
            mic.onFinish = { data in heard(data) }
            if !mic.start() { stage = .dictate }
        }
    }

    private func heard(_ clip: Data?) {
        guard stage == .listening else { return }
        guard let clip else { stage = .dictate; return }
        stage = .hearing
        Task {
            let text = await PhoneEars.transcribe(clip)
            guard stage == .hearing else { return }          // cancelled while the phone was listening
            if let text { go(text) } else { stage = .dictate }
        }
    }

    private func go(_ text: String) {
        stage = .forging
        Task {
            do {
                try await store.forge(text, loc: store.selLoc, bw: store.selBW)
                // store.session is now set; the session screen takes over
                stage = .idle
                onFinish?()
            } catch {
                Buzz.stop()
                stage = .failed(error.localizedDescription)
            }
        }
    }

    private func reset() {
        mic.cancel()
        stage = .idle
        onFinish?()
    }

    #if DEBUG
    /// Simulator hooks: `-fcSpeak "push day, go hard"` stands in for the mic;
    /// `-fcStage listening|hearing|dictate|forging` freezes a stage for screenshots.
    private func debugHooks() {
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "-fcSpeak"), i + 1 < args.count, !store.forgeTried {
            store.forgeTried = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { go(args[i + 1]) }
        }
        if let i = args.firstIndex(of: "-fcStage"), i + 1 < args.count {
            switch args[i + 1] {
            case "listening": stage = .listening
            case "hearing":   stage = .hearing
            case "dictate":   stage = .dictate
            case "forging":   stage = .forging; spin = true
            default: break
            }
        }
    }
    #endif
}

/// Where you'll train, as a two-way slider: a red pill slides between the halves.
struct LocSlider: View {
    @Binding var sel: String
    @Namespace private var ns

    var body: some View {
        HStack(spacing: 0) {
            seg("private", "🔒 Private")
            seg("public", "🌎 Public")
        }
        .padding(2)
        .frame(height: 30)
        .background(Capsule().fill(Color.white.opacity(0.12)))
    }

    private func seg(_ value: String, _ label: String) -> some View {
        Button {
            guard sel != value else { return }
            withAnimation(.spring(response: 0.35, dampingFraction: 0.78)) { sel = value }
            Buzz.set()
        } label: {
            Text(label)
                .font(FC.mono(11, .semibold)).textCase(.uppercase).tracking(0.6)
                .lineLimit(1).minimumScaleFactor(0.7)
                .foregroundStyle(sel == value ? Color.white : Color.fcDim)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background {
                    if sel == value {
                        Capsule().fill(Color.fcAccent).matchedGeometryEffect(id: "pill", in: ns)
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(sel == value ? .isSelected : [])
    }
}
