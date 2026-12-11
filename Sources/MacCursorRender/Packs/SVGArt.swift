import CoreGraphics
import Foundation

/// The art from a pack's SVG file: one path per element `id`, in SVG coordinates (y down).
/// Reads a strict subset (see `docs/style-packs.md`) so the art never silently looks different
/// from the editor, and refuses anything that could reference other files or run code.
struct SVGArt {
    /// Every element with an `id` that is a shape, or a group with shapes in it.
    var paths: [String: CGPath] = [:]
    /// Ids whose element asked for `fill-rule="evenodd"`.
    var evenOdd: Set<String> = []
    var problems: [PackProblem] = []
    var warnings: [PackProblem] = []

    static let file = "art.svg"

    /// Elements we draw or safely skip. Anything else (except other XML namespaces, such as
    /// an editor's own metadata) is an error.
    static let shapes: Set<String> = ["path", "rect", "circle", "ellipse", "polygon", "polyline"]
    static let containers: Set<String> = ["svg", "g"]
    static let skipped: Set<String> = ["title", "desc", "metadata", "defs"]
    /// Never allowed, anywhere, including inside `defs`.
    static let forbidden: Set<String> = [
        "image", "use", "text", "style", "script", "foreignObject", "iframe", "a", "feImage",
    ]

    private static let doctypeBytes = Data("<!DOCTYPE".utf8)
    private static let entityBytes = Data("<!ENTITY".utf8)
    private static let ignoredAttributes = ["clip-path", "mask", "filter"]

    static func read(_ data: Data, file: String = SVGArt.file) -> SVGArt {
        var art = SVGArt()
        // Entities can expand without bound and DTDs can point at other files: refuse both.
        if data.range(of: doctypeBytes) != nil || data.range(of: entityBytes) != nil {
            art.problems.append(
                PackProblem(file: file, "must not contain a DOCTYPE or ENTITY declaration"))
            return art
        }
        let reader = Reader(file: file)
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.shouldProcessNamespaces = false
        parser.delegate = reader
        if !parser.parse() && reader.problems.isEmpty {
            let line = parser.lineNumber
            let why = parser.parserError?.localizedDescription ?? "unknown error"
            reader.problems.append(
                PackProblem(file: file, "isn't well-formed XML (line \(line)): \(why)"))
        }
        if !reader.sawRoot && reader.problems.isEmpty {
            reader.problems.append(PackProblem(file: file, "has no <svg> root element"))
        }
        art.problems = reader.problems
        art.warnings = reader.warnings
        art.paths = reader.paths
        art.evenOdd = reader.evenOdd
        return art
    }

    /// Zero-allocation ASCII check for `href` or `*:href`.
    private static func isHrefAttribute(_ key: String) -> Bool {
        let utf8 = key.utf8
        let n = utf8.count
        guard n >= 4 else { return false }
        var idx = utf8.index(utf8.endIndex, offsetBy: -4)
        if n > 4 {
            let prev = utf8.index(before: idx)
            guard utf8[prev] == UInt8(ascii: ":") else { return false }
        }
        let h = utf8[idx] | 0x20
        idx = utf8.index(after: idx)
        let r = utf8[idx] | 0x20
        idx = utf8.index(after: idx)
        let e = utf8[idx] | 0x20
        idx = utf8.index(after: idx)
        let f = utf8[idx] | 0x20
        return h == UInt8(ascii: "h") && r == UInt8(ascii: "r") && e == UInt8(ascii: "e")
            && f == UInt8(ascii: "f")
    }

    /// Zero-allocation ASCII check for `on*` event handler attributes.
    private static func isEventHandlerAttribute(_ key: String) -> Bool {
        let utf8 = key.utf8
        guard utf8.count >= 2 else { return false }
        let i0 = utf8.startIndex
        let i1 = utf8.index(after: i0)
        return (utf8[i0] | 0x20) == UInt8(ascii: "o") && (utf8[i1] | 0x20) == UInt8(ascii: "n")
    }

    private final class Reader: NSObject, XMLParserDelegate {
        let file: String
        var problems: [PackProblem] = []
        var warnings: [PackProblem] = []
        var paths: [String: CGPath] = [:]
        var evenOdd: Set<String> = []
        var sawRoot = false

        private struct Frame {
            var transform: CGAffineTransform
            var path: CGMutablePath?
            /// Inside defs/title/desc/metadata or another namespace: not drawn.
            var hidden: Bool
        }
        private var stack: [Frame] = []
        private var warnedStroke = false

        init(file: String) { self.file = file }

        private func fail(_ name: String, _ message: String) {
            problems.append(PackProblem(file: file, location: "element <\(name)>", message))
        }

        func parser(
            _ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
            qualifiedName: String?, attributes: [String: String]
        ) {
            let parent = stack.last
            if stack.isEmpty {
                guard name == "svg" else {
                    fail(name, "must be inside an <svg> root element")
                    parser.abortParsing()
                    return
                }
                sawRoot = true
            }
            let isForbidden = SVGArt.forbidden.contains(name)
            if isForbidden {
                fail(name, "isn't allowed in a style pack (no images, text, styles or links)")
            }
            for key in attributes.keys {
                if SVGArt.isHrefAttribute(key) {
                    fail(name, "must not link to anything (\(key))")
                } else if SVGArt.isEventHandlerAttribute(key) {
                    fail(name, "must not have event handlers (\(key))")
                }
            }

            let isShape = SVGArt.shapes.contains(name)
            let isContainer = !isShape && SVGArt.containers.contains(name)
            let namespaced = name.contains(":")
            var hidden =
                (parent?.hidden ?? false) || SVGArt.skipped.contains(name) || namespaced
                || isForbidden
            if !hidden && !isShape && !isContainer {
                // Clip paths, gradients and the like only make sense inside defs.
                fail(name, "isn't supported; use only paths and basic shapes")
                hidden = true
            }

            var transform = parent?.transform ?? .identity
            if !hidden, let t = attributes["transform"] {
                switch SVGTransform.parse(t) {
                case .success(let local): transform = local.concatenating(transform)
                case .failure(let f): fail(name, "has a bad transform: \(f.message)")
                }
            }
            let id = hidden ? nil : attributes["id"].flatMap { $0.isEmpty ? nil : $0 }
            var framePath: CGMutablePath?
            if let id, isShape || isContainer {
                if let existing = paths[id] {
                    framePath = unsafeDowncast(existing, to: CGMutablePath.self)
                } else {
                    let created = CGMutablePath()
                    paths[id] = created
                    framePath = created
                }
            }
            stack.append(Frame(transform: transform, path: framePath, hidden: hidden))
            guard !hidden else { return }

            if let id, fillRule(attributes) == "evenodd" { evenOdd.insert(id) }
            for k in SVGArt.ignoredAttributes where attributes[k] != nil {
                warnings.append(
                    PackProblem(
                        file: file, location: "element <\(name)>", "\(k) is ignored"))
            }
            if !warnedStroke, isShape, let s = attributes["stroke"], s != "none" {
                warnedStroke = true
                warnings.append(
                    PackProblem(
                        file: file, location: "element <\(name)>",
                        "has a stroke, which is ignored: convert strokes to outlines"))
            }
            guard isShape else { return }
            switch SVGShape.path(name, attributes) {
            case .failure(let f):
                fail(name, f.message)
            case .success(let shape):
                // The shape goes into its own id and every enclosing group's id.
                for frame in stack {
                    frame.path?.addPath(shape, transform: transform)
                }
            }
        }

        func parser(
            _ parser: XMLParser, didEndElement name: String, namespaceURI: String?,
            qualifiedName: String?
        ) {
            stack.removeLast()
        }

        func parser(_ parser: XMLParser, foundCDATA block: Data) {
            if !(stack.last?.hidden ?? true) {
                problems.append(PackProblem(file: file, "must not contain CDATA sections"))
            }
        }

        /// `fill-rule` from the attribute or a `style="fill-rule: …"` declaration.
        private func fillRule(_ a: [String: String]) -> String? {
            if let r = a["fill-rule"] { return r.trimmingCharacters(in: .whitespaces) }
            guard let style = a["style"] else { return nil }
            for decl in style.split(separator: ";") {
                let kv = decl.split(separator: ":", maxSplits: 1).map {
                    $0.trimmingCharacters(in: .whitespaces)
                }
                if kv.count == 2, kv[0] == "fill-rule" { return kv[1] }
            }
            return nil
        }
    }
}

/// Basic shapes as paths.
enum SVGShape {
    static func path(_ name: String, _ a: [String: String]) -> Result<CGPath, SVGPathData.Failure> {
        do {
            return .success(try make(name, a))
        } catch let f as SVGPathData.Failure {
            return .failure(f)
        } catch {
            return .failure(SVGPathData.Failure(message: "\(error)"))
        }
    }

    private static func make(_ name: String, _ a: [String: String]) throws -> CGPath {
        func len(_ key: String, _ fallback: CGFloat? = nil) throws -> CGFloat {
            guard let raw = a[key] else {
                if let fallback { return fallback }
                throw SVGPathData.Failure(message: "needs a \(key) attribute")
            }
            var text = raw.trimmingCharacters(in: .whitespaces)
            if text.hasSuffix("px") { text.removeLast(2) }
            guard let v = Double(text), v.isFinite else {
                throw SVGPathData.Failure(message: "\(key) must be a plain number (got \"\(raw)\")")
            }
            return CGFloat(v)
        }
        switch name {
        case "path":
            guard let d = a["d"] else { throw SVGPathData.Failure(message: "needs a d attribute") }
            return try SVGPathData.parse(d)
        case "rect":
            let x = try len("x", 0)
            let y = try len("y", 0)
            let w = try len("width")
            let h = try len("height")
            guard w >= 0, h >= 0 else {
                throw SVGPathData.Failure(message: "width and height must not be negative")
            }
            var rx = a["rx"] != nil ? try len("rx") : nil
            var ry = a["ry"] != nil ? try len("ry") : nil
            rx = rx ?? ry
            ry = ry ?? rx
            let cw = min(max(rx ?? 0, 0), w / 2)
            let ch = min(max(ry ?? 0, 0), h / 2)
            let rect = CGRect(x: x, y: y, width: w, height: h)
            return cw > 0 && ch > 0
                ? CGPath(roundedRect: rect, cornerWidth: cw, cornerHeight: ch, transform: nil)
                : CGPath(rect: rect, transform: nil)
        case "circle":
            let r = try len("r")
            return CGPath(
                ellipseIn: CGRect(
                    x: try len("cx", 0) - r, y: try len("cy", 0) - r, width: 2 * r, height: 2 * r),
                transform: nil)
        case "ellipse":
            let rx = try len("rx")
            let ry = try len("ry")
            return CGPath(
                ellipseIn: CGRect(
                    x: try len("cx", 0) - rx, y: try len("cy", 0) - ry, width: 2 * rx,
                    height: 2 * ry), transform: nil)
        default:  // polygon, polyline
            let pts = try Scanner.withUTF8(of: a["points"] ?? "") {
                (s) throws(SVGPathData.Failure) -> [CGPoint] in
                var pts: [CGPoint] = []
                while true {
                    s.skipSeparators()
                    if s.atEnd { break }
                    pts.append(CGPoint(x: try s.number(), y: try s.number()))
                }
                return pts
            }
            guard pts.count >= 2 else {
                throw SVGPathData.Failure(message: "needs at least two points")
            }
            let p = CGMutablePath()
            p.addLines(between: pts)
            if name == "polygon" { p.closeSubpath() }
            return p
        }
    }
}

/// The `transform` attribute: a list of matrix, translate, scale, rotate, skewX, skewY.
enum SVGTransform {
    static func parse(_ text: String) -> Result<CGAffineTransform, SVGPathData.Failure> {
        var result = CGAffineTransform.identity
        var rest = Substring(text)
        while true {
            rest = rest.drop { $0.isWhitespace || $0 == "," }
            if rest.isEmpty { break }
            guard let open = rest.firstIndex(of: "("), let close = rest.firstIndex(of: ")"),
                open < close
            else {
                return .failure(SVGPathData.Failure(message: "can't read \"\(rest)\""))
            }
            let name = rest[..<open].trimmingCharacters(in: .whitespaces)
            let argSlice = rest[rest.index(after: open)..<close]
            let args: [CGFloat]
            do {
                args = try Scanner.withUTF8(of: argSlice) {
                    (s) throws(SVGPathData.Failure) -> [CGFloat] in
                    var args: [CGFloat] = []
                    args.reserveCapacity(6)
                    while true {
                        s.skipSeparators()
                        if s.atEnd { break }
                        args.append(try s.number())
                    }
                    return args
                }
            } catch {
                return .failure(error)
            }
            let t: CGAffineTransform
            switch (name, args.count) {
            case ("matrix", 6):
                t = CGAffineTransform(
                    a: args[0], b: args[1], c: args[2], d: args[3], tx: args[4], ty: args[5])
            case ("translate", 1): t = CGAffineTransform(translationX: args[0], y: 0)
            case ("translate", 2): t = CGAffineTransform(translationX: args[0], y: args[1])
            case ("scale", 1): t = CGAffineTransform(scaleX: args[0], y: args[0])
            case ("scale", 2): t = CGAffineTransform(scaleX: args[0], y: args[1])
            case ("rotate", 1): t = CGAffineTransform(rotationAngle: args[0] * .pi / 180)
            case ("rotate", 3):
                t = CGAffineTransform(translationX: args[1], y: args[2])
                    .rotated(by: args[0] * .pi / 180)
                    .translatedBy(x: -args[1], y: -args[2])
            case ("skewX", 1):
                t = CGAffineTransform(a: 1, b: 0, c: tan(args[0] * .pi / 180), d: 1, tx: 0, ty: 0)
            case ("skewY", 1):
                t = CGAffineTransform(a: 1, b: tan(args[0] * .pi / 180), c: 0, d: 1, tx: 0, ty: 0)
            default:
                return .failure(
                    SVGPathData.Failure(
                        message: "\(name)() with \(args.count) numbers isn't supported"))
            }
            // "A B" applies B first, then A.
            result = t.concatenating(result)
            rest = rest[rest.index(after: close)...]
        }
        return .success(result)
    }
}
