import AVFoundation
import Foundation

/// Monitors microphone RMS energy during voice capture so TinyDive can stop TinyDictate
/// automatically after the user finishes speaking (hands-free, no typing or clicks needed).
/// Stops the audio engine immediately on stop() so idle mic/CPU usage is strictly 0.
final class SilenceDetector {
    var onLevel: ((Float) -> Void)?
    var onSpeechFinished: (() -> Void)?
    var onNoSpeechTimeout: (() -> Void)?

    private var engine: AVAudioEngine?
    private let lock = NSLock()
    private var active = false
    private var startedAt: TimeInterval = 0
    private var heardSpeech = false
    private var speechFrames = 0
    private var lastSpeechAt: TimeInterval = 0
    private var noiseFloor: Float = 0.008
    private var maxDurationTimer: Timer?

    // Tuned for M1 MacBook Air built-in mic: generous pause so thinking mid-sentence never cuts off early.
    private let minSpeechSeconds: TimeInterval = 0.8
    private let silenceAfterSpeechSeconds: TimeInterval = 2.15
    private let noSpeechTimeoutSeconds: TimeInterval = 10.0
    private let maxUtteranceSeconds: TimeInterval = 60.0

    static var isAuthorized: Bool {
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    static var authStatus: AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .audio)
    }

    static func requestPermission(completion: @escaping (Bool) -> Void) {
        switch authStatus {
        case .authorized:
            completion(true)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                DispatchQueue.main.async { completion(granted) }
            }
        default:
            completion(false)
        }
    }

    func start() -> Bool {
        stop()
        guard Self.isAuthorized else { return false }

        let eng = AVAudioEngine()
        let input = eng.inputNode
        let fmt = input.outputFormat(forBus: 0)
        guard fmt.sampleRate > 0, fmt.channelCount > 0 else { return false }

        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        active = true
        startedAt = now
        heardSpeech = false
        speechFrames = 0
        lastSpeechAt = now
        noiseFloor = 0.008
        engine = eng
        lock.unlock()

        input.installTap(onBus: 0, bufferSize: 1024, format: fmt) { [weak self] buffer, _ in
            self?.processBuffer(buffer)
        }

        do {
            eng.prepare()
            try eng.start()
        } catch {
            Log.error("SilenceDetector audio engine failed: \(error.localizedDescription)")
            stop()
            return false
        }

        DispatchQueue.main.async { [weak self] in
            self?.maxDurationTimer = Timer.scheduledTimer(withTimeInterval: self?.maxUtteranceSeconds ?? 45.0, repeats: false) { [weak self] _ in
                guard let self else { return }
                self.lock.lock()
                let stillActive = self.active
                let hadSpeech = self.heardSpeech
                self.lock.unlock()
                if stillActive {
                    self.stop()
                    if hadSpeech {
                        self.onSpeechFinished?()
                    } else {
                        self.onNoSpeechTimeout?()
                    }
                }
            }
        }
        Log.info("SilenceDetector started (sr=\(Int(fmt.sampleRate)))")
        return true
    }

    func stop() {
        DispatchQueue.main.async { [weak self] in
            self?.maxDurationTimer?.invalidate()
            self?.maxDurationTimer = nil
        }
        lock.lock()
        let eng = engine
        engine = nil
        active = false
        lock.unlock()
        if let eng {
            eng.inputNode.removeTap(onBus: 0)
            eng.stop()
        }
    }

    private func processBuffer(_ buffer: AVAudioPCMBuffer) {
        guard let ch = buffer.floatChannelData?[0] else { return }
        let n = Int(buffer.frameLength)
        guard n > 0 else { return }

        var sumSq: Float = 0
        for i in 0..<n {
            let s = ch[i]
            sumSq += s * s
        }
        let rms = sqrt(sumSq / Float(n))
        let now = ProcessInfo.processInfo.systemUptime

        lock.lock()
        guard active else {
            lock.unlock()
            return
        }

        // Adapt noise floor slowly while not speaking.
        if !heardSpeech && rms < 0.025 {
            noiseFloor = noiseFloor * 0.92 + rms * 0.08
        }
        let threshold = max(0.012, min(0.045, noiseFloor * 2.2))
        let isVoice = rms >= threshold

        if isVoice {
            speechFrames += 1
            if speechFrames >= 2 {
                heardSpeech = true
            }
            lastSpeechAt = now
        } else if !heardSpeech {
            speechFrames = 0
        }

        let elapsed = now - startedAt
        let silenceDur = now - lastSpeechAt
        let finished = heardSpeech && elapsed >= minSpeechSeconds && silenceDur >= silenceAfterSpeechSeconds
        let timedOut = !heardSpeech && elapsed >= noSpeechTimeoutSeconds
        if finished || timedOut {
            active = false
        }
        lock.unlock()

        // Normalize visual level to 0..1 smoothly for the floating orb wave bars.
        let level = min(1.0, max(0.0, (rms - noiseFloor * 0.8) / 0.12))
        DispatchQueue.main.async { [weak self] in
            self?.onLevel?(level)
        }

        if finished {
            stop()
            Log.info(String(format: "SilenceDetector speech finished (elapsed=%.2fs silence=%.2fs)", elapsed, silenceDur))
            DispatchQueue.main.async { [weak self] in
                self?.onSpeechFinished?()
            }
        } else if timedOut {
            stop()
            Log.info("SilenceDetector no speech timeout")
            DispatchQueue.main.async { [weak self] in
                self?.onNoSpeechTimeout?()
            }
        }
    }
}
