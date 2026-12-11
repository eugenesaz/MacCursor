import Foundation

/// Makes the click sounds as mono samples, so the repo ships no audio files.
/// Each one is a short tone and/or noise burst with a soft attack, a decay and a fade to
/// exactly zero, so it never starts or ends with a click of its own.
public enum ClickSynth {
    public static let sampleRate = 48_000.0
    /// Every sound, generated or loaded, is scaled to this loudness (`loudness(of:)`) so a
    /// volume means the same for each. At full volume that's about 3 dB above the old Pop at 0.4.
    public static let level: Float = 0.05
    /// Per-sound correction on top: the ear hears Tick's high pitch as louder.
    static func trim(_ kind: ClickSoundKind) -> Float { kind == .tick ? 0.6 : 1 }

    /// Samples for a generated kind, or nil for `.pop` (the app loads the system sound).
    public static func samples(for kind: ClickSoundKind) -> [Float]? {
        var raw: [Float]
        switch kind {
        case .tap: raw = tap()
        case .tick: raw = tick()
        case .knock: raw = knock()
        case .boop: raw = boop()
        case .pop: return nil
        }
        levelInPlace(&raw, to: level * trim(kind))
        return raw
    }

    // MARK: The sounds

    /// A soft, low thump with a touch of noise, like a fingertip on a desk.
    private static func tap() -> [Float] {
        var noise = Noise(seed: 1, smoothing: 0.25)
        let dt = 1.0 / sampleRate
        let w = 2.0 * .pi * 190.0 * dt
        let cosW = cos(w)
        let sinW = sin(w)
        var s = 0.0
        var c = 1.0
        let dTone = exp(-dt / 0.018)
        let dNoise = exp(-dt / 0.004)
        var eTone = 1.0
        var eNoise = 1.0
        return render(duration: 0.060, attack: 0.0015) {
            let out = 0.6 * s * eTone + 0.4 * noise.next() * eNoise
            let ns = s * cosW + c * sinW
            c = c * cosW - s * sinW
            s = ns
            eTone *= dTone
            eNoise *= dNoise
            return out
        }
    }

    /// A tiny, high tick, like a watch.
    private static func tick() -> [Float] {
        var noise = Noise(seed: 2, smoothing: 0.9)
        let dt = 1.0 / sampleRate
        let w = 2.0 * .pi * 2600.0 * dt
        let cosW = cos(w)
        let sinW = sin(w)
        var s = 0.0
        var c = 1.0
        let dTone = exp(-dt / 0.0035)
        let dNoise = exp(-dt / 0.002)
        var eTone = 1.0
        var eNoise = 1.0
        return render(duration: 0.030, attack: 0.0008) {
            let out = 0.7 * s * eTone + 0.3 * noise.next() * eNoise
            let ns = s * cosW + c * sinW
            c = c * cosW - s * sinW
            s = ns
            eTone *= dTone
            eNoise *= dNoise
            return out
        }
    }

    /// A short, woody knock: a falling low tone, an overtone and a noise strike.
    private static func knock() -> [Float] {
        var noise = Noise(seed: 3, smoothing: 0.4)
        let dt = 1.0 / sampleRate
        let twoPiOverRate = 2.0 * .pi * dt
        let wOver = 2.0 * .pi * 920.0 * dt
        let cosOver = cos(wOver)
        let sinOver = sin(wOver)
        var sOver = 0.0
        var cOver = 1.0
        let dPitch = exp(-dt / 0.01)
        let dMain = exp(-dt / 0.025)
        let dOver = exp(-dt / 0.012)
        let dNoise = exp(-dt / 0.003)
        var ePitch = 1.0
        var eMain = 1.0
        var eOver = 1.0
        var eNoise = 1.0
        var phase = 0.0
        return render(duration: 0.090, attack: 0.001) {
            let f = 300.0 + 60.0 * ePitch
            phase += twoPiOverRate * f
            let out =
                sin(phase) * eMain + 0.5 * sOver * eOver + 0.4 * noise.next() * eNoise
            let ns = sOver * cosOver + cOver * sinOver
            cOver = cOver * cosOver - sOver * sinOver
            sOver = ns
            ePitch *= dPitch
            eMain *= dMain
            eOver *= dOver
            eNoise *= dNoise
            return out
        }
    }

    /// A round, cartoon "boop" that slides down in pitch.
    private static func boop() -> [Float] {
        let dt = 1.0 / sampleRate
        let twoPiOverRate = 2.0 * .pi * dt
        let dPitch = exp(-dt / 0.02)
        let dAmp = exp(-dt / 0.03)
        var ePitch = 1.0
        var eAmp = 1.0
        var phase = 0.0
        return render(duration: 0.080, attack: 0.004) {
            let f = 380.0 + 300.0 * ePitch
            phase += twoPiOverRate * f
            let out = sin(phase) * eAmp
            ePitch *= dPitch
            eAmp *= dAmp
            return out
        }
    }

    // MARK: Helpers

    /// Runs `wave` for each sample and applies a linear attack and a 5 ms fade-out.
    private static func render(
        duration: Double, attack: Double, wave: () -> Double
    ) -> [Float] {
        let count = Int(duration * sampleRate)
        let attackCount = max(1, Int(attack * sampleRate))
        let invAttack = 1.0 / Double(attackCount)
        var out = [Float](repeating: 0, count: count)
        out.withUnsafeMutableBufferPointer { buf in
            for i in 0..<count {
                let a = i < attackCount ? Double(i) * invAttack : 1.0
                buf[i] = Float(wave() * a)
            }
            let fadeCount = min(Int(0.005 * sampleRate), count)
            if fadeCount > 0 {
                let start = count - fadeCount
                if fadeCount == 1 {
                    buf[start] = 0
                } else {
                    let invDen = 1.0 / Float(fadeCount - 1)
                    for i in 0..<fadeCount {
                        buf[start + i] *= Float(fadeCount - 1 - i) * invDen
                    }
                }
            }
        }
        return out
    }

    /// How loud a short sound is heard: the RMS of its loudest 20 ms (or of the whole sound,
    /// if shorter). Peaks say little about this; a sharp pop and a round boop with the same
    /// peak sound very different.
    public static func loudness(of samples: [Float]) -> Float {
        let window = min(samples.count, Int(0.020 * sampleRate))
        guard window > 0 else { return 0 }
        return samples.withUnsafeBufferPointer { buf in
            var sum = 0.0
            for i in 0..<window {
                let x = Double(buf[i])
                sum += x * x
            }
            var best = sum
            for i in window..<buf.count {
                let add = Double(buf[i])
                let sub = Double(buf[i - window])
                sum += add * add - sub * sub
                if sum > best { best = sum }
            }
            return Float(sqrt(max(best, 0) / Double(window)))
        }
    }

    /// `samples` scaled so `loudness(of:)` is `target`. Silence stays silent.
    public static func leveled(_ samples: [Float], to target: Float) -> [Float] {
        var out = samples
        levelInPlace(&out, to: target)
        return out
    }

    private static func levelInPlace(_ samples: inout [Float], to target: Float) {
        let now = loudness(of: samples)
        guard now > 0 else { return }
        let k = target / now
        samples.withUnsafeMutableBufferPointer { buf in
            for i in 0..<buf.count { buf[i] *= k }
        }
    }

    /// At most `maxCount` samples, with the last `fadeCount` (or fewer, for a shorter sound)
    /// faded linearly down to exactly zero.
    public static func trimmed(_ samples: [Float], maxCount: Int, fadeCount: Int) -> [Float] {
        let count = min(samples.count, maxCount)
        var out = Array(samples.prefix(count))
        let n = min(fadeCount, count)
        guard n > 0 else { return out }
        let start = count - n
        out.withUnsafeMutableBufferPointer { buf in
            if n == 1 {
                buf[start] = 0
            } else {
                let invDen = 1.0 / Float(n - 1)
                for i in 0..<n {
                    buf[start + i] *= Float(n - 1 - i) * invDen
                }
            }
        }
        return out
    }

    /// The average of the channels, sample by sample (all channels the same length).
    public static func mono(_ channels: [[Float]]) -> [Float] {
        guard let first = channels.first else { return [] }
        let n = first.count
        if channels.count == 1 { return first }
        if channels.count == 2 {
            let second = channels[1]
            return [Float](unsafeUninitializedCapacity: n) { out, initialized in
                first.withUnsafeBufferPointer { a in
                    second.withUnsafeBufferPointer { b in
                        for i in 0..<n { out[i] = (a[i] + b[i]) * 0.5 }
                    }
                }
                initialized = n
            }
        }
        let k = 1 / Float(channels.count)
        var out = [Float](repeating: 0, count: n)
        out.withUnsafeMutableBufferPointer { dst in
            for ch in channels {
                ch.withUnsafeBufferPointer { src in
                    for i in 0..<n { dst[i] += src[i] }
                }
            }
            for i in 0..<n { dst[i] *= k }
        }
        return out
    }
}

/// Seeded, smoothed white noise, so the sounds are the same on every run.
private struct Noise {
    private var state: UInt32
    private var last = 0.0
    private let smoothing: Double  // 0 = silent, 1 = raw white noise

    init(seed: UInt32, smoothing: Double) {
        state = seed
        self.smoothing = smoothing
    }

    mutating func next() -> Double {
        state = state &* 1_664_525 &+ 1_013_904_223
        let white = Double(state) / Double(UInt32.max) * 2 - 1
        last += smoothing * (white - last)
        return last
    }
}
