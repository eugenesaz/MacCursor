import AVFoundation
import MacCursorCore

/// Plays the click sound with low latency: the sounds are made once and played from memory
/// through a small pool of voices. The engine runs only around clicks, so an idle app uses no
/// audio CPU.
@MainActor
final class ClickSoundPlayer {
    private struct Voice {
        let player = AVAudioPlayerNode()
        let speed = AVAudioUnitVarispeed()
        var endsAt: CFTimeInterval = 0
    }

    private static let voiceCount = 3
    private static let idlePause: TimeInterval = 5
    private static let previewInterval: CFTimeInterval = 0.15
    private static let popURL = URL(fileURLWithPath: "/System/Library/Sounds/Pop.aiff")

    private let settings = Settings.shared
    private var engine: AVAudioEngine?
    private lazy var format = AVAudioFormat(
        standardFormatWithSampleRate: ClickSynth.sampleRate, channels: 1)!
    private var voices: [Voice] = []
    private var buffers: [ClickSoundKind: AVAudioPCMBuffer] = [:]
    private var idleTimer: Timer?
    private var lastPreview: CFTimeInterval = 0
    private var configObserver: NSObjectProtocol?

    init() {}

    /// Builds the CoreAudio graph lazily on the first sound played, so launch pays zero
    /// CoreAudio setup cost and an app with click sound disabled keeps no audio units alive.
    private func ensureEngine() -> AVAudioEngine {
        if let engine { return engine }
        let engine = AVAudioEngine()
        voices.reserveCapacity(Self.voiceCount)
        for _ in 0..<Self.voiceCount {
            let v = Voice()
            engine.attach(v.player)
            engine.attach(v.speed)
            voices.append(v)
        }
        self.engine = engine
        connect()
        // Output device changes (headphones, a new default output) stop the engine; the next
        // click reconnects and starts it again.
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.connect() }
        }
        return engine
    }

    /// A real click. `recentClicks` counts the clicks in the last 1.2 s, this one included.
    func click(recentClicks: Int) {
        let sound = settings.sound
        guard sound.isOn else { return }
        play(kind: sound.kind, mix: sound.mix, recentClicks: recentClicks)
    }

    /// A sample of the current settings for the menu, played even when the sound is off.
    /// `throttled` previews (from a dragged slider) play at most every 150 ms.
    func preview(throttled: Bool = false) {
        let now = CACurrentMediaTime()
        if throttled && now - lastPreview < Self.previewInterval { return }
        lastPreview = now
        let sound = settings.sound
        play(kind: sound.kind, mix: sound.mix, recentClicks: 1)
    }

    private func play(kind: ClickSoundKind, mix: ClickSoundMix, recentClicks: Int) {
        let mood = settings.mood
        let gain = mix.gain(recentClicks: recentClicks, mood: mood)
        guard gain > 0, let buffer = buffer(for: kind) else { return }
        let engine = ensureEngine()
        if !engine.isRunning {
            do { try engine.start() } catch { return }
        }
        let rate = mix.pitch(mood: mood, jitter: .random(in: -1...1))
        let now = CACurrentMediaTime()
        // An idle voice, or the one closest to finishing.
        var bestIndex = 0
        var earliest = voices[0].endsAt
        for idx in 1..<voices.count where voices[idx].endsAt < earliest {
            earliest = voices[idx].endsAt
            bestIndex = idx
        }
        let v = voices[bestIndex]
        v.player.stop()
        v.player.volume = Float(gain)
        v.speed.rate = Float(rate)
        v.player.scheduleBuffer(buffer)
        v.player.play()
        voices[bestIndex].endsAt = now + Double(buffer.frameLength) / ClickSynth.sampleRate / rate
        scheduleIdlePause()
    }

    private func scheduleIdlePause() {
        idleTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: Self.idlePause, repeats: false) {
            [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                for v in self.voices { v.player.stop() }
                self.engine?.pause()
            }
        }
        timer.tolerance = 0.5
        idleTimer = timer
    }

    private func connect() {
        guard let engine else { return }
        for v in voices {
            engine.connect(v.player, to: v.speed, format: format)
            engine.connect(v.speed, to: engine.mainMixerNode, format: format)
        }
    }

    // MARK: Buffers

    private func buffer(for kind: ClickSoundKind) -> AVAudioPCMBuffer? {
        if let b = buffers[kind] { return b }
        let b: AVAudioPCMBuffer?
        if let samples = ClickSynth.samples(for: kind) ?? Self.loadPop() {
            b = makeBuffer(samples)
        } else {
            b = buffer(for: .tap)  // Pop is missing from this macOS: use Tap, and remember that
        }
        buffers[kind] = b
        return b
    }

    private func makeBuffer(_ samples: [Float]) -> AVAudioPCMBuffer? {
        guard
            let b = AVAudioPCMBuffer(
                pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
            let data = b.floatChannelData
        else { return nil }
        b.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer {
            data[0].update(from: $0.baseAddress!, count: samples.count)
        }
        return b
    }

    /// The system Pop sound as mono, cut to 350 ms with a 40 ms fade and leveled like the
    /// generated sounds. Nil if it's missing or not at 48 kHz.
    private static func loadPop() -> [Float]? {
        guard
            let file = try? AVAudioFile(forReading: popURL),
            file.processingFormat.sampleRate == ClickSynth.sampleRate,
            let b = AVAudioPCMBuffer(
                pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
            (try? file.read(into: b)) != nil,
            let data = b.floatChannelData
        else { return nil }
        let rate = ClickSynth.sampleRate
        let maxCount = Int(0.35 * rate)
        let n = min(Int(b.frameLength), maxCount)
        let channelCount = Int(b.format.channelCount)
        guard n > 0, channelCount > 0 else { return nil }
        let mono = [Float](unsafeUninitializedCapacity: n) { dst, initialized in
            if channelCount == 1 {
                dst.baseAddress!.update(from: data[0], count: n)
            } else if channelCount == 2 {
                let c0 = data[0]
                let c1 = data[1]
                for i in 0..<n { dst[i] = (c0[i] + c1[i]) * 0.5 }
            } else {
                let k = 1 / Float(channelCount)
                for i in 0..<n {
                    var sum: Float = 0
                    for ch in 0..<channelCount { sum += data[ch][i] }
                    dst[i] = sum * k
                }
            }
            initialized = n
        }
        let cut = ClickSynth.trimmed(mono, maxCount: maxCount, fadeCount: Int(0.04 * rate))
        return ClickSynth.leveled(cut, to: ClickSynth.level)
    }
}
