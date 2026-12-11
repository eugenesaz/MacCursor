import Darwin
import QuartzCore

/// The layers that make up the pointer: a fading leg reaching in from off-screen,
/// and the paw on top. Positioned at the hotspot, rotated so the leg points away.
public final class PointerRig {
    public let root = CALayer()

    // Draw order: leg edges → paw outline → leg fill → paw fill. This merges
    // leg and paw into one silhouette with a single continuous outline.
    private let legEdgeL = CAGradientLayer()
    private let legEdgeR = CAGradientLayer()
    private let back = CALayer()
    private let legFill = CAGradientLayer()
    private let front = CALayer()
    private let outline = CAShapeLayer()
    private let fur = CAShapeLayer()
    /// One layer per detail (pads, nails, ink…), in drawing order.
    private var details: [CAShapeLayer] = []
    private let contentsScale: CGFloat
    private var lastAngle: CGFloat = .nan
    private var lastScale: CGFloat = .nan
    private var lastSquash: CGFloat = 0
    private var lastLegEdgeColor: CGColor?
    private var lastLegFillColor: CGColor?
    // Internal, not private: tests check the jet follows the Tail slider.
    let jet = CALayer()
    let jetFlame = CAShapeLayer()
    private let jetCore = CAShapeLayer()

    static let outlineWidth: CGFloat = 2.5
    static let legLength: CGFloat = 560
    private static let fadeLocations: [NSNumber] = [0, 0.3, 1]

    public init(contentsScale: CGFloat) {
        self.contentsScale = contentsScale
        let all: [CALayer] = [
            root, legEdgeL, legEdgeR, back, legFill, front, outline, fur, jet, jetFlame, jetCore,
        ]
        for l in all {
            l.contentsScale = contentsScale
            l.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        }
        for l in [root, back, front, outline, fur, jet, jetFlame, jetCore] as [CALayer] {
            l.bounds = .zero
            l.position = .zero
        }
        for g in [legEdgeL, legEdgeR, legFill] {
            g.locations = Self.fadeLocations
            g.startPoint = CGPoint(x: 0.5, y: 1)  // top (layer coords are y-up on macOS)
            g.endPoint = CGPoint(x: 0.5, y: 0)
        }
        // The jet sits under the outline, so the art covers where the flame starts.
        jet.addSublayer(jetFlame)
        jet.addSublayer(jetCore)
        back.addSublayer(jet)
        back.addSublayer(outline)
        front.addSublayer(fur)
        root.addSublayer(legEdgeL)
        root.addSublayer(legEdgeR)
        root.addSublayer(back)
        root.addSublayer(legFill)
        root.addSublayer(front)
    }

    /// - tailLength: 0…1 share of the full leg; 0 = no leg.
    /// - animates: false holds an animated style still.
    public func apply(
        pack: StylePack, palette: Palette, tailLength: CGFloat = 1, animates: Bool = true
    ) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let ow = Self.outlineWidth
        let rule: CAShapeLayerFillRule = pack.body.evenOdd ? .evenOdd : .nonZero
        outline.path = pack.body.path
        outline.fillRule = rule
        fur.path = pack.body.path
        fur.fillRule = rule
        fur.fillColor = pack.body.color.resolved(palette)
        switch pack.outline {
        case .stroke(let color, let width):
            outline.fillColor = nil
            outline.strokeColor = color.resolved(palette)
            outline.lineWidth = width
        case .palette:
            outline.fillColor = palette.outline
            outline.strokeColor = palette.outline
            outline.lineWidth = ow * 2
            outline.lineJoin = .round
        }
        applyDetails(pack.details, palette: palette)
        applyJet(pack.jet, palette: palette, length: tailLength, animates: animates)

        let leg = tailLength > 0 ? pack.leg : nil
        let legHidden = leg == nil
        legEdgeL.isHidden = legHidden
        legEdgeR.isHidden = legHidden
        legFill.isHidden = legHidden
        guard let leg else { return }
        let w = leg.width
        let len = Self.legLength * min(tailLength, 1)
        let top = leg.join.y + 12
        let x = leg.join.x
        legEdgeL.frame = CGRect(x: x - w / 2 - ow, y: top - len, width: ow * 2, height: len)
        legEdgeR.frame = CGRect(x: x + w / 2 - ow, y: top - len, width: ow * 2, height: len)
        legFill.frame = CGRect(x: x - w / 2, y: top - len, width: w, height: len)
        if lastLegEdgeColor !== palette.outline {
            lastLegEdgeColor = palette.outline
            let colors: [Any] = [palette.outline, palette.outline, palette.outline.copy(alpha: 0)!]
            legEdgeL.colors = colors
            legEdgeR.colors = colors
        }
        let fillColor = leg.color.resolved(palette)
        if lastLegFillColor !== fillColor {
            lastLegFillColor = fillColor
            legFill.colors = [fillColor, fillColor, fillColor.copy(alpha: 0)!]
        }
    }

    /// - length: the Tail slider's 0…1 share of the full flame; 0 = no flame.
    private func applyJet(
        _ j: StylePack.Jet?, palette: Palette, length: CGFloat, animates: Bool
    ) {
        let shown = j != nil && length > 0
        jet.isHidden = !shown
        guard let j, shown else {
            jet.removeAllAnimations()
            jetCore.removeAllAnimations()
            return
        }
        jet.position = j.join
        // Shortened lengthwise about the join, keeping its width.
        let clamped = min(length, 1)
        if clamped == 1 {
            jetFlame.path = j.flame
            jetCore.path = j.core
        } else {
            var t = CGAffineTransform(scaleX: 1, y: clamped)
            jetFlame.path = j.flame.copy(using: &t)
            jetCore.path = j.core.copy(using: &t)
        }
        jetFlame.fillColor = j.color.resolved(palette)
        jetCore.fillColor = j.coreColor.resolved(palette)
        guard animates else {
            jet.removeAllAnimations()
            jetCore.removeAllAnimations()
            return
        }
        // Flicker lengthwise; runs in the render server, so it costs the app nothing.
        if jet.animation(forKey: "flicker") == nil {
            let a = CAKeyframeAnimation(keyPath: "transform.scale.y")
            a.values = [1, 0.8, 1.1, 0.88, 1.05, 0.92, 1]
            a.duration = 0.36
            a.repeatCount = .infinity
            jet.add(a, forKey: "flicker")
            let glow = CAKeyframeAnimation(keyPath: "opacity")
            glow.values = [1, 0.75, 1, 0.85, 1]
            glow.duration = 0.27
            glow.repeatCount = .infinity
            jetCore.add(glow, forKey: "flicker")
        }
    }

    private func applyDetails(_ list: [StylePack.Layer], palette: Palette) {
        while details.count < list.count {
            let l = CAShapeLayer()
            l.contentsScale = contentsScale
            l.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            l.bounds = .zero
            l.position = .zero
            front.addSublayer(l)
            details.append(l)
        }
        while details.count > list.count { details.removeLast().removeFromSuperlayer() }
        for (layer, d) in zip(details, list) {
            layer.path = d.path
            layer.fillColor = d.color.resolved(palette)
            layer.fillRule = d.evenOdd ? .evenOdd : .nonZero
        }
    }

    /// - angle: radians, CCW; 0 = leg straight down.
    /// - squash: 0…1 poke animation amount.
    public func setPose(position: CGPoint, angle: CGFloat, scale: CGFloat, squash: CGFloat) {
        root.position = position
        if angle != lastAngle || scale != lastScale {
            lastAngle = angle
            lastScale = scale
            var sinA = 0.0
            var cosA = 0.0
            __sincos(Double(angle), &sinA, &cosA)
            let c = CGFloat(cosA) * scale
            let s = CGFloat(sinA) * scale
            root.transform = CATransform3D(
                m11: c, m12: s, m13: 0, m14: 0,
                m21: -s, m22: c, m23: 0, m24: 0,
                m31: 0, m32: 0, m33: 1, m34: 0,
                m41: 0, m42: 0, m43: 0, m44: 1)
        }
        if squash != lastSquash {
            lastSquash = squash
            if squash == 0 {
                back.transform = CATransform3DIdentity
                front.transform = CATransform3DIdentity
            } else {
                let t = CATransform3D(
                    m11: 1 + 0.14 * squash, m12: 0, m13: 0, m14: 0,
                    m21: 0, m22: 1 - 0.16 * squash, m23: 0, m24: 0,
                    m31: 0, m32: 0, m33: 1, m34: 0,
                    m41: 0, m42: 5 * squash, m43: 0, m44: 1)
                back.transform = t
                front.transform = t
            }
        }
    }
}

/// One click's visual feedback: ripple, paw-print stamp and (when clicking fast) particles.
/// Driven by `render(t:)` so the same code serves live animation and static snapshots.
public final class ClickEffect {
    public let layer = CALayer()
    public let start: CFTimeInterval
    public static let duration: CFTimeInterval = 1.1

    private static let rippleDuration: CFTimeInterval = 0.45
    private static let particleDuration: CFTimeInterval = 0.7

    private struct Particle {
        let layer: CALayer
        let dirX: CGFloat
        let dirY: CGFloat
        let face: CGFloat
        let spin: CGFloat
        let dist: CGFloat
    }

    private let ripple = CALayer()
    private var stamp: CAShapeLayer?
    private var stampCos: CGFloat = 1
    private var stampSin: CGFloat = 0
    private var lastStampPop: CGFloat = -1
    private var particles: [Particle] = []
    private var particlesHidden = false
    /// How far out particles start: just outside the ripple, or at the click point.
    private var particleStart: CGFloat = 14
    private let intensity: CGFloat
    private let scale: CGFloat
    private let activeDuration: CFTimeInterval

    public init(
        tip: CGPoint, angle: CGFloat, pack: StylePack, palette: Palette,
        intensity: CGFloat, scale: CGFloat, contentsScale: CGFloat, start: CFTimeInterval,
        seed: UInt64? = nil
    ) {
        // A fixed seed makes the effect repeatable (snapshot tests); live clicks vary.
        var rng = SplitMix64(seed: seed ?? UInt64.random(in: 0...UInt64.max))
        self.start = start
        self.intensity = intensity
        self.scale = scale
        layer.bounds = .zero
        layer.position = tip
        layer.contentsScale = contentsScale

        if let print = pack.click.stamp {
            let s = CAShapeLayer()
            s.contentsScale = contentsScale
            s.path = print.path
            s.fillColor = palette.effect
            // Print lands where the pads are: below the tip, along the leg.
            let off = print.offset * scale
            s.position = CGPoint(x: -sin(angle) * off, y: cos(angle) * off)
            let rot = angle + .random(in: -0.25...0.25, using: &rng)
            stampCos = cos(rot)
            stampSin = sin(rot)
            layer.addSublayer(s)
            stamp = s
        }

        ripple.contentsScale = contentsScale
        ripple.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        ripple.position = .zero
        ripple.cornerCurve = .circular
        ripple.borderColor = pack.click.ripple?.resolved(palette) ?? palette.effect
        layer.addSublayer(ripple)

        let spec = pack.click.particles
        let count = spec.map { Self.particleCount(minimum: $0.minimum, intensity: intensity) } ?? 0
        if spec?.fromCenter == true { particleStart = 3 }
        let outward = spec?.facesOutward == true
        if let spec, count > 0 {
            particles.reserveCapacity(count)
            let fillColor = spec.color.resolved(palette)
            for i in 0..<count {
                let a = CGFloat(i) / CGFloat(count) * 2 * .pi + .random(in: -0.3...0.3, using: &rng)
                let p: CALayer
                if spec.outlined {
                    // Outline trick: a stroked copy behind the fill gives one clean outer edge.
                    let group = CALayer()
                    group.bounds = .zero
                    let back = CAShapeLayer()
                    back.contentsScale = contentsScale
                    back.path = spec.path
                    back.fillColor = palette.outline
                    back.strokeColor = palette.outline
                    back.lineWidth = 2.4
                    back.lineJoin = .round
                    group.addSublayer(back)
                    let front = CAShapeLayer()
                    front.contentsScale = contentsScale
                    front.path = spec.path
                    front.fillColor = fillColor
                    group.addSublayer(front)
                    p = group
                } else {
                    let front = CAShapeLayer()
                    front.contentsScale = contentsScale
                    front.bounds = .zero
                    front.path = spec.path
                    front.fillColor = fillColor
                    p = front
                }
                let face = outward ? a - .pi / 2 : 0
                let spin: CGFloat = outward ? 0 : .random(in: -4...4, using: &rng)
                if spin == 0 {
                    let c = cos(face) * scale
                    let s = sin(face) * scale
                    p.transform = CATransform3D(
                        m11: c, m12: s, m13: 0, m14: 0,
                        m21: -s, m22: c, m23: 0, m24: 0,
                        m31: 0, m32: 0, m33: 1, m34: 0,
                        m41: 0, m42: 0, m43: 0, m44: 1)
                }
                layer.addSublayer(p)
                particles.append(
                    Particle(
                        layer: p, dirX: cos(a), dirY: sin(a),
                        // Facing outward: the art's "up" points the way it flies, with no spin.
                        face: face, spin: spin,
                        dist: .random(in: 24...36, using: &rng) + 10 * intensity))
            }
        }
        activeDuration =
            stamp != nil
            ? Self.duration : (!particles.isEmpty ? Self.particleDuration : Self.rippleDuration)
        render(t: 0)
    }

    public func render(t: CFTimeInterval) {
        if t >= Self.rippleDuration {
            if !ripple.isHidden {
                ripple.opacity = 0
                ripple.isHidden = true
            }
        } else {
            if ripple.isHidden { ripple.isHidden = false }
            let rt = t * (1.0 / Self.rippleDuration)
            let r = (10 + 22 * intensity * easeOut(rt)) * scale
            let lw = (4 * (1 - rt) + 0.5) * scale
            let d = 2 * r + lw
            ripple.bounds = CGRect(x: 0, y: 0, width: d, height: d)
            ripple.cornerRadius = d * 0.5
            ripple.borderWidth = lw
            ripple.opacity = Float(1 - rt)
        }

        if let s = stamp {
            let st = min(t * (1.0 / Self.duration), 1)
            let pop = t < 0.15 ? 0.85 + 0.2 * easeOut(t * (1.0 / 0.15)) : 1.05
            if pop != lastStampPop {
                lastStampPop = pop
                let sc = pop * scale
                let c = stampCos * sc
                let sn = stampSin * sc
                s.transform = CATransform3D(
                    m11: c, m12: sn, m13: 0, m14: 0,
                    m21: -sn, m22: c, m23: 0, m24: 0,
                    m31: 0, m32: 0, m33: 1, m34: 0,
                    m41: 0, m42: 0, m43: 0, m44: 1)
            }
            let u = 1 - st
            s.opacity = Float(0.55 * u * u.squareRoot())
        }

        guard !particles.isEmpty else { return }
        if t >= Self.particleDuration {
            if !particlesHidden {
                particlesHidden = true
                for p in particles {
                    p.layer.opacity = 0
                    p.layer.isHidden = true
                }
            }
            return
        }
        if particlesHidden {
            particlesHidden = false
            for p in particles { p.layer.isHidden = false }
        }
        let k = t * (1.0 / Self.particleDuration)
        let easeK = easeOut(k)
        let opacity = Float(1 - k * k)
        for p in particles {
            let d = (particleStart + p.dist * easeK) * scale
            p.layer.position = CGPoint(x: p.dirX * d, y: p.dirY * d)
            if p.spin != 0 {
                var sinA = 0.0
                var cosA = 0.0
                __sincos(Double(p.face + p.spin * k), &sinA, &cosA)
                let c = CGFloat(cosA) * scale
                let s = CGFloat(sinA) * scale
                p.layer.transform = CATransform3D(
                    m11: c, m12: s, m13: 0, m14: 0,
                    m21: -s, m22: c, m23: 0, m24: 0,
                    m31: 0, m32: 0, m33: 1, m34: 0,
                    m41: 0, m42: 0, m43: 0, m44: 1)
            }
            p.layer.opacity = opacity
        }
    }

    /// Particles per click: the style's minimum, or more when clicking fast.
    static func particleCount(minimum: Int, intensity: CGFloat) -> Int {
        let fast = intensity >= 1.4 ? Int((intensity * 3).rounded()) : 0
        return max(minimum, fast)
    }

    /// Particle layers, for tests.
    var particleLayers: [CALayer] { particles.map(\.layer) }

    /// Returns false (and removes itself) once finished.
    public func update(now: CFTimeInterval) -> Bool {
        let t = now - start
        if t >= activeDuration {
            layer.removeFromSuperlayer()
            return false
        }
        render(t: t)
        return true
    }

    @inline(__always)
    private func easeOut(_ x: Double) -> Double {
        let u = 1 - x
        return 1 - u * u * u
    }
}

/// Small seedable generator (SplitMix64), so a seed always gives the same click effect.
struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
