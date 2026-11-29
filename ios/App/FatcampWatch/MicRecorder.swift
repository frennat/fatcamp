import Foundation
import AVFoundation
import WatchConnectivity

/// The wrist's mic for speak-to-forge. Records a short AAC clip (16 kHz mono,
/// 24 kbps, so 12 s stays well under WatchConnectivity's message size) and
/// reports a level for the rings around the logo. It stops itself: on 1.4 s
/// of quiet after you've spoken, or at 12 s.
///
/// watchOS has no speech recognizer of its own for apps, so the clip goes to
/// the phone (`PhoneEars`), which transcribes it on-device. With the phone away
/// the start screen falls back to system dictation.
@MainActor
final class MicRecorder: NSObject, ObservableObject {
    /// 0…1, smoothed, for the rings.
    @Published private(set) var level: Double = 0
    @Published private(set) var recording = false

    /// Called once when recording ends on its own or by `stop()`, with the clip
    /// (nil when nothing usable was recorded).
    var onFinish: ((Data?) -> Void)?

    private var recorder: AVAudioRecorder?
    private var meter: Timer?
    private var startedAt = Date()
    private var heardSpeech = false
    private var quietSince: Date?

    static let maxSeconds: TimeInterval = 12
    private let url = FileManager.default.temporaryDirectory.appendingPathComponent("speak.m4a")

    /// Asks for the mic the first time; false when denied.
    static func requestPermission() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: return true
        case .denied: return false
        default:
            return await withCheckedContinuation { k in
                AVAudioApplication.requestRecordPermission { k.resume(returning: $0) }
            }
        }
    }

    func start() -> Bool {
        stopMeter()
        try? FileManager.default.removeItem(at: url)
        do {
            let s = AVAudioSession.sharedInstance()
            try s.setCategory(.record, mode: .default)
            try s.setActive(true)
            let r = try AVAudioRecorder(url: url, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 16_000,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 24_000,
                AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue
            ])
            r.isMeteringEnabled = true
            guard r.record(forDuration: Self.maxSeconds) else { return false }
            recorder = r
        } catch {
            return false
        }
        recording = true
        startedAt = Date()
        heardSpeech = false
        quietSince = nil
        level = 0
        meter = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.sample() }
        }
        return true
    }

    /// Stop and hand over the clip.
    func stop() { finish(keep: true) }

    /// Stop and throw the clip away.
    func cancel() { finish(keep: false) }

    private func sample() {
        guard let r = recorder, recording else { return }
        r.updateMeters()
        let db = Double(r.averagePower(forChannel: 0))   // about -160 (silence) … 0
        let target = max(0, min(1, (db + 50) / 45))
        level += 0.35 * (target - level)
        let now = Date()
        if db > -35 { heardSpeech = true; quietSince = nil }
        else if db < -45, heardSpeech { quietSince = quietSince ?? now }
        if let q = quietSince, now.timeIntervalSince(q) >= 1.4 { stop(); return }
        if now.timeIntervalSince(startedAt) >= Self.maxSeconds { stop() }
    }

    private func finish(keep: Bool) {
        guard recording else { return }
        recording = false
        stopMeter()
        recorder?.stop()
        recorder = nil
        level = 0
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        let data = keep ? try? Data(contentsOf: url) : nil
        try? FileManager.default.removeItem(at: url)
        let done = onFinish
        onFinish = nil
        done?(data.flatMap { $0.count > 1_000 ? $0 : nil })
    }

    private func stopMeter() { meter?.invalidate(); meter = nil }
}

/// Sends a recorded clip to the phone and waits for the words back.
/// The phone side is `WatchLink` in WatchPlugin.swift: it writes the clip to a
/// file, runs on-device speech recognition and replies
/// `{"ok":true,"text":"…"}` or `{"ok":false,"error":"…"}`.
enum PhoneEars {
    static let maxBytes = 60_000

    /// nil means "use dictation instead": the phone is away, slow, or heard nothing.
    static func transcribe(_ audio: Data) async -> String? {
        let wc = WCSession.default
        guard WCSession.isSupported(), wc.activationState == .activated, wc.isReachable,
              audio.count <= maxBytes else { return nil }
        return await withCheckedContinuation { (k: CheckedContinuation<String?, Never>) in
            let once = ReplyOnce()
            DispatchQueue.main.asyncAfter(deadline: .now() + 15) { if once.take() { k.resume(returning: nil) } }
            wc.sendMessageData(audio, replyHandler: { reply in
                guard once.take() else { return }
                let o = (try? JSONSerialization.jsonObject(with: reply)) as? [String: Any]
                let text = (o?["ok"] as? Bool == true) ? (o?["text"] as? String ?? "") : ""
                let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
                k.resume(returning: t.count > 1 ? t : nil)
            }, errorHandler: { _ in
                if once.take() { k.resume(returning: nil) }
            })
        }
    }

}

/// A WatchConnectivity reply and a timeout race; whoever is first resumes the
/// continuation. Shared by PhoneEars and Coach's reset ack.
final class ReplyOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func take() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
}
