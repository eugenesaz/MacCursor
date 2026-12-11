import CoreGraphics
import Foundation

/// Parses SVG path data (the `d` attribute): every command, absolute and relative,
/// with implicit repeats. Arcs become cubic Béziers. Coordinates stay in SVG space (y down).
enum SVGPathData {
    struct Failure: Error, Equatable {
        let message: String
    }

    static func parse(_ d: String) throws(Failure) -> CGPath {
        try Scanner.withUTF8(of: d) { (s) throws(Failure) -> CGPath in
            let path = CGMutablePath()
            var cur = CGPoint.zero
            var start = CGPoint.zero
            // The previous segment's second control point, for S and T reflection.
            var lastCubic: CGPoint?
            var lastQuad: CGPoint?
            var command: UInt8?
            var started = false

            while true {
                s.skipSeparators()
                guard let c = s.peek else { break }
                if Scanner.isCommand(c) {
                    command = c
                    s.advance()
                    if !started && c != UInt8(ascii: "M") && c != UInt8(ascii: "m") {
                        throw Failure(message: "path data must start with a move (M) command")
                    }
                    started = true
                    if c == UInt8(ascii: "Z") || c == UInt8(ascii: "z") {
                        path.closeSubpath()
                        cur = start
                        lastCubic = nil
                        lastQuad = nil
                        continue
                    }
                } else if command == nil {
                    throw Failure(message: "path data must start with a move (M) command")
                } else if command == UInt8(ascii: "Z") || command == UInt8(ascii: "z") {
                    throw Failure(message: "unexpected number after Z at position \(s.position)")
                }
                guard let cmd = command else { break }
                let rel = cmd >= UInt8(ascii: "a")
                @inline(__always)
                func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                    rel ? CGPoint(x: cur.x + x, y: cur.y + y) : CGPoint(x: x, y: y)
                }
                var nextCubic: CGPoint?
                var nextQuad: CGPoint?
                switch cmd | 0x20 {  // lowercase
                case UInt8(ascii: "m"):
                    let p = pt(try s.number(), try s.number())
                    path.move(to: p)
                    cur = p
                    start = p
                    // Further coordinate pairs after a move are lines.
                    command = rel ? UInt8(ascii: "l") : UInt8(ascii: "L")
                case UInt8(ascii: "l"):
                    let p = pt(try s.number(), try s.number())
                    path.addLine(to: p)
                    cur = p
                case UInt8(ascii: "h"):
                    let x = try s.number()
                    cur = CGPoint(x: rel ? cur.x + x : x, y: cur.y)
                    path.addLine(to: cur)
                case UInt8(ascii: "v"):
                    let y = try s.number()
                    cur = CGPoint(x: cur.x, y: rel ? cur.y + y : y)
                    path.addLine(to: cur)
                case UInt8(ascii: "c"):
                    let c1 = pt(try s.number(), try s.number())
                    let c2 = pt(try s.number(), try s.number())
                    let p = pt(try s.number(), try s.number())
                    path.addCurve(to: p, control1: c1, control2: c2)
                    cur = p
                    nextCubic = c2
                case UInt8(ascii: "s"):
                    let c1 = lastCubic.map { reflect($0, about: cur) } ?? cur
                    let c2 = pt(try s.number(), try s.number())
                    let p = pt(try s.number(), try s.number())
                    path.addCurve(to: p, control1: c1, control2: c2)
                    cur = p
                    nextCubic = c2
                case UInt8(ascii: "q"):
                    let c = pt(try s.number(), try s.number())
                    let p = pt(try s.number(), try s.number())
                    path.addQuadCurve(to: p, control: c)
                    cur = p
                    nextQuad = c
                case UInt8(ascii: "t"):
                    let c = lastQuad.map { reflect($0, about: cur) } ?? cur
                    let p = pt(try s.number(), try s.number())
                    path.addQuadCurve(to: p, control: c)
                    cur = p
                    nextQuad = c
                case UInt8(ascii: "a"):
                    let rx = try s.number()
                    let ry = try s.number()
                    let rotation = try s.number()
                    let large = try s.flag()
                    let sweep = try s.flag()
                    let p = pt(try s.number(), try s.number())
                    addArc(
                        to: path, from: cur, rx: rx, ry: ry, degrees: rotation, large: large,
                        sweep: sweep, end: p)
                    cur = p
                default:
                    throw Failure(message: "unknown path command at position \(s.position)")
                }
                lastCubic = nextCubic
                lastQuad = nextQuad
            }
            return path
        }
    }

    private static func reflect(_ p: CGPoint, about c: CGPoint) -> CGPoint {
        CGPoint(x: 2 * c.x - p.x, y: 2 * c.y - p.y)
    }

    /// Endpoint arc → cubics, per SVG 1.1 implementation notes F.6.5–F.6.6.
    static func addArc(
        to path: CGMutablePath, from p0: CGPoint, rx: CGFloat, ry: CGFloat, degrees: CGFloat,
        large: Bool, sweep: Bool, end p: CGPoint
    ) {
        if p0 == p { return }
        var rx = abs(rx)
        var ry = abs(ry)
        if rx == 0 || ry == 0 {
            path.addLine(to: p)
            return
        }
        let phi = degrees * .pi / 180
        let cosP = cos(phi)
        let sinP = sin(phi)
        let dx2 = (p0.x - p.x) * 0.5
        let dy2 = (p0.y - p.y) * 0.5
        let x1 = cosP * dx2 + sinP * dy2
        let y1 = -sinP * dx2 + cosP * dy2
        // Radii too small to reach the end point are scaled up just enough.
        let lambda = (x1 * x1) / (rx * rx) + (y1 * y1) / (ry * ry)
        if lambda > 1 {
            let rootLambda = lambda.squareRoot()
            rx *= rootLambda
            ry *= rootLambda
        }
        let rx2 = rx * rx
        let ry2 = ry * ry
        let x12 = x1 * x1
        let y12 = y1 * y1
        let num = rx2 * ry2 - rx2 * y12 - ry2 * x12
        let den = rx2 * y12 + ry2 * x12
        let coef = (large != sweep ? 1 : -1) * max(0, num / den).squareRoot()
        let cxp = coef * rx * y1 / ry
        let cyp = -coef * ry * x1 / rx
        let cx = cosP * cxp - sinP * cyp + (p0.x + p.x) * 0.5
        let cy = sinP * cxp + cosP * cyp + (p0.y + p.y) * 0.5

        func angle(_ ux: CGFloat, _ uy: CGFloat, _ vx: CGFloat, _ vy: CGFloat) -> CGFloat {
            atan2(ux * vy - uy * vx, ux * vx + uy * vy)
        }
        let ux = (x1 - cxp) / rx
        let uy = (y1 - cyp) / ry
        let theta = angle(1, 0, ux, uy)
        var delta = angle(ux, uy, (-x1 - cxp) / rx, (-y1 - cyp) / ry)
        if !sweep && delta > 0 { delta -= 2 * .pi }
        if sweep && delta < 0 { delta += 2 * .pi }

        let n = max(1, Int((abs(delta) / (.pi / 2)).rounded(.up)))
        let step = delta / CGFloat(n)
        let t = (4.0 / 3.0) * tan(step * 0.25)
        @inline(__always)
        func map(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(
                x: cx + rx * x * cosP - ry * y * sinP,
                y: cy + rx * x * sinP + ry * y * cosP)
        }
        var cosA1 = cos(theta)
        var sinA1 = sin(theta)
        for i in 0..<n {
            let a2 = theta + CGFloat(i + 1) * step
            let cosA2 = cos(a2)
            let sinA2 = sin(a2)
            let c1 = map(cosA1 - t * sinA1, sinA1 + t * cosA1)
            let c2 = map(cosA2 + t * sinA2, sinA2 - t * cosA2)
            // The last segment ends exactly on the requested point.
            let to = i == n - 1 ? p : map(cosA2, sinA2)
            path.addCurve(to: to, control1: c1, control2: c2)
            cosA1 = cosA2
            sinA1 = sinA2
        }
    }
}

/// A zero-copy byte scanner for SVG number lists: path data, `points`, `transform` arguments.
struct Scanner {
    private let base: UnsafePointer<UInt8>?
    private let count: Int
    private(set) var position = 0

    /// Exact IEEE 754 powers of 10 from 10^0 through 10^22.
    private static let pow10Table: [Double] = [
        1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11,
        1e12, 1e13, 1e14, 1e15, 1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22,
    ]

    init(_ buffer: UnsafeBufferPointer<UInt8>) {
        self.base = buffer.baseAddress
        self.count = buffer.count
    }

    static func withUTF8<R, E: Error>(
        of string: String, _ body: (inout Scanner) throws(E) -> R
    ) throws(E) -> R {
        var str = string
        let result: Result<R, E> = str.withUTF8 { buf in
            var s = Scanner(buf)
            do throws(E) {
                return .success(try body(&s))
            } catch {
                return .failure(error)
            }
        }
        return try result.get()
    }

    static func withUTF8<R, E: Error>(
        of substring: Substring, _ body: (inout Scanner) throws(E) -> R
    ) throws(E) -> R {
        if let result: Result<R, E> = substring.utf8.withContiguousStorageIfAvailable({ buf in
            var s = Scanner(buf)
            do throws(E) {
                return .success(try body(&s))
            } catch {
                return .failure(error)
            }
        }) {
            return try result.get()
        }
        return try withUTF8(of: String(substring), body)
    }

    @inline(__always)
    var peek: UInt8? {
        position < count ? base.unsafelyUnwrapped[position] : nil
    }

    @inline(__always)
    var atEnd: Bool { position >= count }

    @inline(__always)
    mutating func advance() { position += 1 }

    @inline(__always)
    static func isCommand(_ c: UInt8) -> Bool {
        switch c | 0x20 {
        case UInt8(ascii: "m"), UInt8(ascii: "l"), UInt8(ascii: "h"), UInt8(ascii: "v"),
            UInt8(ascii: "c"), UInt8(ascii: "s"), UInt8(ascii: "q"), UInt8(ascii: "t"),
            UInt8(ascii: "a"), UInt8(ascii: "z"):
            return true
        default:
            return false
        }
    }

    @inline(__always)
    static func isSpace(_ c: UInt8) -> Bool { c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D }

    @inline(__always)
    mutating func skipSeparators() {
        while position < count {
            let c = base.unsafelyUnwrapped[position]
            if Self.isSpace(c) || c == UInt8(ascii: ",") {
                position += 1
            } else {
                break
            }
        }
    }

    /// A number: sign, digits, a fraction and an exponent. "1.5.5" is 1.5 then .5; "1-2" is 1, -2.
    mutating func number() throws(SVGPathData.Failure) -> CGFloat {
        skipSeparators()
        let begin = position
        var negative = false
        if let c = peek {
            if c == UInt8(ascii: "-") {
                negative = true
                advance()
            } else if c == UInt8(ascii: "+") {
                advance()
            }
        }
        var sig: UInt64 = 0
        var sigDigits = 0
        var digits = 0
        var exp10 = 0
        var overflowed = false

        while position < count {
            let c = base.unsafelyUnwrapped[position]
            guard c >= 0x30 && c <= 0x39 else { break }
            position += 1
            digits += 1
            let d = UInt64(c - 0x30)
            if sig == 0 && d == 0 { continue }
            if sigDigits < 15 {
                sig = sig &* 10 &+ d
                sigDigits += 1
            } else {
                overflowed = true
                exp10 += 1
            }
        }
        if position < count && base.unsafelyUnwrapped[position] == UInt8(ascii: ".") {
            position += 1
            while position < count {
                let c = base.unsafelyUnwrapped[position]
                guard c >= 0x30 && c <= 0x39 else { break }
                position += 1
                digits += 1
                let d = UInt64(c - 0x30)
                if sig == 0 && d == 0 {
                    exp10 -= 1
                    continue
                }
                if sigDigits < 15 {
                    sig = sig &* 10 &+ d
                    sigDigits += 1
                    exp10 -= 1
                } else {
                    overflowed = true
                }
            }
        }
        if digits > 0 && position < count {
            let ec = base.unsafelyUnwrapped[position]
            if ec == UInt8(ascii: "e") || ec == UInt8(ascii: "E") {
                let mark = position
                position += 1
                var expNeg = false
                if position < count {
                    let sc = base.unsafelyUnwrapped[position]
                    if sc == UInt8(ascii: "-") {
                        expNeg = true
                        position += 1
                    } else if sc == UInt8(ascii: "+") {
                        position += 1
                    }
                }
                var expVal = 0
                var expDigits = 0
                while position < count {
                    let c = base.unsafelyUnwrapped[position]
                    guard c >= 0x30 && c <= 0x39 else { break }
                    position += 1
                    expDigits += 1
                    if expVal < 10_000 { expVal = expVal * 10 + Int(c - 0x30) }
                }
                if expDigits == 0 {
                    position = mark
                } else {
                    exp10 += expNeg ? -expVal : expVal
                }
            }
        }
        guard digits > 0 else {
            position = begin
            throw SVGPathData.Failure(message: "expected a number at position \(begin)")
        }
        // Fast exact IEEE-754 path: up to 15 significant digits fits losslessly in Double (53 bits)
        // and powers of 10 up to 10^22 are exact in Double, giving a single correctly-rounded op.
        if !overflowed {
            if sig == 0 { return negative ? -0.0 : 0.0 }
            if exp10 >= 0 && exp10 <= 22 {
                let v = Double(sig) * Self.pow10Table[exp10]
                return CGFloat(negative ? -v : v)
            }
            if exp10 < 0 && exp10 >= -22 {
                let v = Double(sig) / Self.pow10Table[-exp10]
                return CGFloat(negative ? -v : v)
            }
        }
        // Rare fallback for >15 significant digits or extreme exponents.
        let slice = UnsafeBufferPointer(
            start: base.unsafelyUnwrapped + begin, count: position - begin)
        guard let text = String(bytes: slice, encoding: .ascii),
            let value = Double(text), value.isFinite
        else {
            position = begin
            throw SVGPathData.Failure(message: "expected a number at position \(begin)")
        }
        return CGFloat(value)
    }

    /// An arc flag: a single 0 or 1, which may be run together with what follows ("110").
    mutating func flag() throws(SVGPathData.Failure) -> Bool {
        skipSeparators()
        switch peek {
        case UInt8(ascii: "0"):
            advance()
            return false
        case UInt8(ascii: "1"):
            advance()
            return true
        default:
            throw SVGPathData.Failure(
                message: "expected an arc flag (0 or 1) at position \(position)")
        }
    }
}
