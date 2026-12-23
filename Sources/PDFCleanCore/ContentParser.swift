import CoreGraphics
import Foundation

enum Container: Hashable {
    case page(Int)
    case form(Int)
    case annotation(page: Int)
}

public enum ElementKind: String { case text, image, form, path, annotation }

/// One removable thing drawn on a page.
final class Element {
    let kind: ElementKind
    let container: Container
    /// Bytes of the container's content to replace. For annotations, the index in /Annots.
    let range: Range<Int>
    let replacement: String
    var signature: String
    var quad: [CGPoint]
    /// Degrees, 0..<180.
    var angle: Double
    var alpha: Double
    var luminance: Double?
    var softMask = false
    var text = ""
    /// Identifies the marked region that declares itself a watermark.
    var tag: String?
    var resourceName: String?
    var formNumber: Int?
    var children: [Element] = []

    init(kind: ElementKind, container: Container, range: Range<Int>, replacement: String = "", signature: String,
         quad: [CGPoint], angle: Double, alpha: Double, luminance: Double?) {
        self.kind = kind
        self.container = container
        self.range = range
        self.replacement = replacement
        self.signature = signature
        self.quad = quad
        self.angle = angle
        self.alpha = alpha
        self.luminance = luminance
    }

    var bounds: CGRect { quadBounds(quad) }
    var isTilted: Bool {
        let a = angle.truncatingRemainder(dividingBy: 90)
        return a > 8 && a < 82
    }
    var styleKey: String {
        "\(kind.rawValue)|\(Int(angle.rounded()))|\(Int(alpha * 100))|\(luminance.map { Int($0 * 50) } ?? -1)"
    }
}

func quadBounds(_ q: [CGPoint]) -> CGRect {
    guard let f = q.first else { return .null }
    return q.dropFirst().reduce(CGRect(origin: f, size: .zero)) { $0.union(CGRect(origin: $1, size: .zero)) }
}

func rectQuad(_ r: CGRect, _ m: CGAffineTransform) -> [CGPoint] {
    [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY), CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY)]
        .map { $0.applying(m) }
}

func hashBytes<S: Sequence>(_ s: S) -> String where S.Element == UInt8 {
    var h: UInt64 = 0xcbf29ce484222325
    for c in s { h = (h ^ UInt64(c)) &* 0x100000001b3 }
    return String(h, radix: 36)
}

let watermarkWords = ["watermark", "marca de agua", "confidencial", "confidential", "borrador", "draft", "muestra", "sample",
                      "copia", "copy", "preview", "evaluation", "evaluación", "trial", "demo", "do not", "no válido", "not for", "prohibid"]

func soundsLikeWatermark(_ s: String) -> Bool {
    let l = s.lowercased()
    let squeezed = l.filter { !$0.isWhitespace }
    return watermarkWords.contains { l.contains($0) || squeezed == $0.filter { !$0.isWhitespace } }
}

final class ContentParser {
    private struct State {
        var ctm: CGAffineTransform
        var fill: Double? = 0
        var stroke: Double? = 0
        var fillAlpha = 1.0
        var strokeAlpha = 1.0
        var softMask = false
        var font: PDFFont?
        var size = 0.0
        var charSpace = 0.0
        var wordSpace = 0.0
        var hscale = 1.0
        var leading = 0.0
        var rise = 0.0
        var mode = 0
    }

    private let file: PDFFile
    private var fonts: [Int: PDFFont] = [:]
    private var imageHashes: [Int: String] = [:]
    private var formData: [Int: [UInt8]] = [:]
    private var active: Set<Int> = []
    private var tagCounter = 0

    init(file: PDFFile) { self.file = file }

    func parse(_ data: [UInt8], container: Container, resources: [String: PDFObj], base: CGAffineTransform = .identity) -> [Element] {
        run(data, container: container, resources: resources, state: State(ctm: base), tag: nil, depth: 0)
    }

    private func isWatermarkProperties(_ d: [String: PDFObj]) -> Bool {
        if file.resolve(d["Subtype"]).nameValue == "Watermark" { return true }
        func title(_ o: PDFObj?) -> String {
            guard let s = file.resolve(o).stringValue else { return "" }
            if s.starts(with: [0xFE, 0xFF]) { return String(bytes: s.dropFirst(2), encoding: .utf16BigEndian) ?? "" }
            return String(decoding: s, as: UTF8.self)
        }
        var names = [title(d["Name"])]
        if let g = file.resolve(d["OCGs"]).dictValue { names.append(title(g["Name"])) }
        for g in file.resolve(d["OCGs"]).arrayValue ?? [] { names.append(title(file.resolve(g).dictValue?["Name"])) }
        return names.contains { let l = $0.lowercased(); return l.contains("watermark") || l.contains("marca de agua") }
    }

    private func isWatermarkObject(_ d: [String: PDFObj]) -> Bool {
        if let oc = file.resolve(d["OC"]).dictValue, isWatermarkProperties(oc) { return true }
        let info = file.resolve(d["PieceInfo"]).dictValue
        let compound = file.resolve(info?["ADBE_CompoundType"]).dictValue
        return file.resolve(compound?["Private"]).nameValue == "Watermark"
    }

    private func font(_ o: PDFObj?) -> PDFFont? {
        if let n = o?.refNumber {
            if let f = fonts[n] { return f }
            guard let d = file.resolve(o).dictValue else { return nil }
            let f = PDFFont(d, file: file)
            fonts[n] = f
            return f
        }
        return file.resolve(o).dictValue.map { PDFFont($0, file: file) }
    }

    private static func luminance(_ v: [Double]) -> Double? {
        switch v.count {
        case 1: return v[0]
        case 3: return 0.3 * v[0] + 0.59 * v[1] + 0.11 * v[2]
        case 4: return max(0, 1 - (0.3 * v[0] + 0.59 * v[1] + 0.11 * v[2]) - v[3])
        default: return nil
        }
    }

    private static func angle(_ m: CGAffineTransform) -> Double {
        var a = atan2(Double(m.b), Double(m.a)) * 180 / .pi
        while a < 0 { a += 180 }
        while a >= 179.95 { a -= 180 }
        return abs(a)
    }

    private static func linear(_ m: CGAffineTransform, _ k: CGFloat = 1) -> String {
        [m.a, m.b, m.c, m.d].map { String(Int(max(-1e9, min(1e9, Double($0 * k) * 20)).rounded())) }.joined(separator: ",")
    }

    private func run(_ data: [UInt8], container: Container, resources: [String: PDFObj], state: State, tag inherited: String?, depth: Int) -> [Element] {
        var out: [Element] = []
        var gs = state
        var stack: [State] = []
        var tm = CGAffineTransform.identity, tlm = CGAffineTransform.identity
        var marks: [String?] = []
        var args: [PDFObj] = []
        var lx = Lexer(data, allowRefs: false)
        var argStart = 0

        // Current path.
        var pathStart: Int?
        var pathOps = "", points: [CGPoint] = [], origin = CGPoint.zero, clip: String?

        func category(_ c: String) -> [String: PDFObj] { file.resolve(resources[c]).dictValue ?? [:] }
        func nums() -> [Double] { args.compactMap { $0.number } }
        func currentTag() -> String? { marks.last(where: { $0 != nil }) ?? inherited }
        func matrix(_ v: [Double]) -> CGAffineTransform? {
            v.count >= 6 ? CGAffineTransform(a: v[0], b: v[1], c: v[2], d: v[3], tx: v[4], ty: v[5]) : nil
        }
        func newLine(_ x: Double, _ y: Double) {
            tlm = CGAffineTransform(translationX: x, y: y).concatenating(tlm)
            tm = tlm
        }
        func add(_ e: Element) {
            e.tag = e.tag ?? currentTag()
            out.append(e)
        }

        func show(_ items: [PDFObj], prefix: String) {
            guard let f = gs.font else { return }
            var x = 0.0
            var string = "", raw: [UInt8] = []
            for it in items {
                if let n = it.number {
                    x -= n / 1000 * gs.size * gs.hscale
                    if n < -200 { string += " " }
                } else if let s = it.stringValue {
                    raw += s
                    for g in f.glyphs(s) {
                        x += (g.width * gs.size + gs.charSpace + (g.length == 1 && g.code == 32 ? gs.wordSpace : 0)) * gs.hscale
                        string += g.text
                    }
                }
            }
            let place = tm.concatenating(gs.ctm)
            tm = CGAffineTransform(translationX: x, y: 0).concatenating(tm)
            // Invisible text (OCR layers) and vertical writing are left alone.
            guard gs.mode != 3, gs.mode != 7, !f.vertical, !raw.isEmpty else { return }
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            let box = CGRect(x: min(0, x), y: gs.rise - 0.22 * gs.size, width: abs(x), height: abs(gs.size))
            let strokeOnly = gs.mode == 1 || gs.mode == 5
            let denominator = gs.size * gs.hscale
            let shift = denominator == 0 ? 0 : -x / denominator * 1000
            let id = trimmed.isEmpty ? hashBytes(raw) : trimmed
            let e = Element(kind: .text, container: container, range: argStart..<lx.p,
                            replacement: " \(prefix) [\(formatNumber(shift))] TJ ",
                            signature: "T|\(id)|\(ContentParser.linear(place, abs(gs.size)))",
                            quad: rectQuad(box, place), angle: ContentParser.angle(place),
                            alpha: strokeOnly ? gs.strokeAlpha : gs.fillAlpha, luminance: strokeOnly ? gs.stroke : gs.fill)
            e.signature += "|" + e.styleKey
            e.text = string
            e.softMask = gs.softMask
            add(e)
        }

        func point(_ x: Double, _ y: Double) {
            let p = CGPoint(x: x, y: y)
            if points.isEmpty { origin = p }
            points.append(p.applying(gs.ctm))
            pathOps += "\(Int(max(-1e9, min(1e9, (x - Double(origin.x)) * 10)).rounded())),\(Int(max(-1e9, min(1e9, (y - Double(origin.y)) * 10)).rounded())) "
        }
        func paint(fill: Bool) {
            if let s = pathStart, !points.isEmpty {
                let e = Element(kind: .path, container: container, range: s..<lx.p, replacement: " n ",
                                signature: "P|\(hashBytes(pathOps.utf8))|\(ContentParser.linear(gs.ctm))",
                                quad: rectQuad(quadBounds(points), .identity), angle: ContentParser.angle(gs.ctm),
                                alpha: fill ? gs.fillAlpha : gs.strokeAlpha, luminance: fill ? gs.fill : gs.stroke)
                e.signature += "|" + e.styleKey
                e.softMask = gs.softMask
                // A path that also sets the clip must stay, so it cannot be removed safely.
                if clip == nil { add(e) }
            }
            pathStart = nil; pathOps = ""; points = []; clip = nil
        }
        func drawImage(_ d: [String: PDFObj], hash: String, name: String?) {
            let e = Element(kind: .image, container: container, range: argStart..<lx.p, replacement: " ",
                            signature: "I|\(hash)|\(ContentParser.linear(gs.ctm))",
                            quad: rectQuad(CGRect(x: 0, y: 0, width: 1, height: 1), gs.ctm),
                            angle: ContentParser.angle(gs.ctm), alpha: gs.fillAlpha, luminance: nil)
            e.softMask = gs.softMask || d["SMask"] != nil || d["Mask"] != nil
            e.resourceName = name
            if isWatermarkObject(d) { tagCounter += 1; e.tag = "obj\(tagCounter)" }
            add(e)
        }

        func drawObject(_ name: String) {
            guard let ref = category("XObject")[name], case .stream(let s) = file.resolve(ref) else { return }
            let number = ref.refNumber ?? -1
            if file.resolve(s.dict["Subtype"]).nameValue == "Image" {
                let h = imageHashes[number] ?? {
                    // A sample is enough to tell images apart and keeps large scans fast.
                    let step = max(1, s.raw.count / 65536)
                    let sample = stride(from: 0, to: s.raw.count, by: step).lazy.map { s.raw[$0] }
                    return "\(s.raw.count)-\(hashBytes(sample))"
                }()
                if number >= 0 { imageHashes[number] = h }
                drawImage(s.dict, hash: h, name: name)
                return
            }
            guard number >= 0, depth < 12, active.insert(number).inserted else { return }
            defer { active.remove(number) }
            let content = formData[number] ?? file.decode(s) ?? []
            formData[number] = content
            var inner = gs
            let m = matrix((file.resolve(s.dict["Matrix"]).arrayValue ?? []).compactMap { file.resolve($0).number }) ?? .identity
            inner.ctm = m.concatenating(gs.ctm)
            let b = (file.resolve(s.dict["BBox"]).arrayValue ?? []).compactMap { file.resolve($0).number }
            let box = b.count >= 4 ? CGRect(x: min(b[0], b[2]), y: min(b[1], b[3]), width: abs(b[2] - b[0]), height: abs(b[3] - b[1])) : .zero
            var tag = currentTag()
            if tag == nil, isWatermarkObject(s.dict) { tagCounter += 1; tag = "obj\(tagCounter)" }
            let e = Element(kind: .form, container: container, range: argStart..<lx.p, replacement: " ",
                            signature: "F|\(content.count)-\(hashBytes(content))|\(ContentParser.linear(inner.ctm))",
                            quad: rectQuad(box, inner.ctm), angle: ContentParser.angle(inner.ctm), alpha: gs.fillAlpha, luminance: nil)
            e.tag = tag
            e.resourceName = name
            e.formNumber = number
            e.softMask = gs.softMask
            let res = file.resolve(s.dict["Resources"]).dictValue ?? resources
            e.children = run(content, container: .form(number), resources: res, state: inner, tag: tag, depth: depth + 1)
            summarize(e)
            add(e)
        }

        while true {
            lx.skipSpace()
            if args.isEmpty { argStart = lx.p }
            guard let item = lx.next() else { break }
            guard case .op(let op) = item else {
                if case .obj(let o) = item { args.append(o) }
                if args.count > 256 { args.removeFirst(128) }
                continue
            }
            let v = nums()
            switch op {
            case "q": if stack.count < 512 { stack.append(gs) }
            case "Q": if let s = stack.popLast() { gs = s }
            case "cm": if let m = matrix(v) { gs.ctm = m.concatenating(gs.ctm) }
            case "gs":
                if let n = args.last?.nameValue, let d = file.resolve(category("ExtGState")[n]).dictValue {
                    if let a = file.resolve(d["ca"]).number { gs.fillAlpha = a }
                    if let a = file.resolve(d["CA"]).number { gs.strokeAlpha = a }
                    if let m = d["SMask"] { gs.softMask = file.resolve(m).dictValue != nil }
                    if let f = file.resolve(d["Font"]).arrayValue, f.count == 2 { gs.font = font(f[0]); gs.size = file.resolve(f[1]).number ?? 0 }
                }
            case "g", "rg", "k", "sc", "scn": gs.fill = args.last?.nameValue == nil ? ContentParser.luminance(v) : nil
            case "G", "RG", "K", "SC", "SCN": gs.stroke = args.last?.nameValue == nil ? ContentParser.luminance(v) : nil
            case "cs": gs.fill = 0
            case "CS": gs.stroke = 0

            case "BT": tm = .identity; tlm = .identity
            case "Tf": if args.count >= 2, let n = args[args.count - 2].nameValue { gs.font = font(category("Font")[n]); gs.size = v.last ?? 0 }
            case "Tc": gs.charSpace = v.last ?? 0
            case "Tw": gs.wordSpace = v.last ?? 0
            case "Tz": gs.hscale = (v.last ?? 100) / 100
            case "TL": gs.leading = v.last ?? 0
            case "Ts": gs.rise = v.last ?? 0
            case "Tr": gs.mode = Int(v.last ?? 0)
            case "Td": if v.count >= 2 { newLine(v[0], v[1]) }
            case "TD": if v.count >= 2 { gs.leading = -v[1]; newLine(v[0], v[1]) }
            case "Tm": if let m = matrix(v) { tm = m; tlm = m }
            case "T*": newLine(0, -gs.leading)
            case "Tj": show(args, prefix: "")
            case "TJ": show(args.last?.arrayValue ?? [], prefix: "")
            case "'": newLine(0, -gs.leading); show(args, prefix: "T*")
            case "\"":
                if v.count >= 2 {
                    gs.wordSpace = v[0]; gs.charSpace = v[1]
                    newLine(0, -gs.leading)
                    show(args.last.map { [$0] } ?? [], prefix: "\(formatNumber(v[0])) Tw \(formatNumber(v[1])) Tc T*")
                }

            case "m", "l", "c", "v", "y", "h", "re":
                if pathStart == nil { pathStart = argStart }
                if op == "re", v.count >= 4 {
                    point(v[0], v[1]); point(v[0] + v[2], v[1]); point(v[0] + v[2], v[1] + v[3]); point(v[0], v[1] + v[3])
                } else {
                    for i in stride(from: 0, to: v.count - 1, by: 2) { point(v[i], v[i + 1]) }
                }
                pathOps += op
            case "W", "W*": clip = op
            case "n": pathStart = nil; pathOps = ""; points = []; clip = nil
            case "f", "F", "f*", "B", "B*", "b", "b*": paint(fill: true)
            case "S", "s": paint(fill: false)

            case "Do": if let n = args.last?.nameValue { drawObject(n) }
            case "BI":
                var d: [String: PDFObj] = [:]
                while let k = lx.next() {
                    if case .op(let o) = k { if o == "ID" { break }; continue }
                    guard case .obj(.name(let key)) = k, case .obj(let val)? = lx.next() else { continue }
                    d[key] = val
                }
                let s = min(lx.p + 1, data.count)
                var e = s
                // The data ends at an EI surrounded by spaces and followed by readable content.
                while e + 1 < data.count {
                    if data[e] == 69, data[e + 1] == 73, e == s || Lexer.isSpace(data[e - 1]),
                       e + 2 >= data.count || Lexer.isSpace(data[e + 2]),
                       data[min(e + 2, data.count)..<min(e + 12, data.count)].allSatisfy({ $0 < 127 && ($0 >= 32 || Lexer.isSpace($0)) }) { break }
                    e += 1
                }
                lx.p = min(e + 2, data.count)
                drawImage(["Mask": d["IM"]].compactMapValues { $0 }, hash: hashBytes(data[s..<max(s, min(e, data.count))]), name: nil)

            case "BMC": marks.append(nil)
            case "BDC":
                var props = args.last?.dictValue
                if let n = args.last?.nameValue { props = file.resolve(category("Properties")[n]).dictValue }
                if args.first?.nameValue == "Watermark" || props.map(isWatermarkProperties) == true {
                    tagCounter += 1
                    marks.append("mark\(tagCounter)")
                } else {
                    marks.append(nil)
                }
            case "EMC": _ = marks.popLast()
            default: break
            }
            args.removeAll(keepingCapacity: true)
        }
        return out
    }

    /// A form drawn as a unit takes the look of what it contains.
    private func summarize(_ e: Element) {
        guard !e.children.isEmpty else { return }
        if let t = e.children.first(where: { $0.isTilted }) { e.angle = t.angle }
        e.alpha = min(e.alpha, e.children.map(\.alpha).max() ?? 1)
        let lums = e.children.compactMap(\.luminance)
        if lums.count == e.children.count { e.luminance = lums.min() }
        e.softMask = e.softMask || e.children.allSatisfy(\.softMask)
        e.text = e.children.map(\.text).filter { !$0.isEmpty }.joined(separator: " ")
        if e.tag == nil, e.children.allSatisfy({ $0.tag != nil }) { e.tag = e.children[0].tag }
        let inner = e.children.map(\.bounds).reduce(CGRect.null) { $0.union($1) }
        if !inner.isNull {
            if e.children.count == 1 { e.quad = e.children[0].quad } else {
                let clipped = inner.intersection(e.bounds)
                e.quad = rectQuad(clipped.isNull ? inner : clipped, .identity)
            }
        }
    }
}
