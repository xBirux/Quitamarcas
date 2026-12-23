import CoreGraphics
import CoreText
import Foundation

struct Glyph {
    let code: Int
    let length: Int
    /// Advance in text space units for size 1.
    let width: Double
    let text: String
}

final class PDFFont {
    let name: String
    let vertical: Bool
    private let composite: Bool
    private var widths: [Int: Double] = [:]
    private var defaultWidth = 0.5
    private var unicode: [Int: String] = [:]

    init(_ dict: [String: PDFObj], file: PDFFile) {
        var base = file.resolve(dict["BaseFont"]).nameValue ?? ""
        if let plus = base.firstIndex(of: "+"), base.distance(from: base.startIndex, to: plus) == 6 {
            base = String(base[base.index(after: plus)...])
        }
        name = base
        let subtype = file.resolve(dict["Subtype"]).nameValue
        composite = subtype == "Type0"
        vertical = composite && (file.resolve(dict["Encoding"]).nameValue?.hasSuffix("V") ?? false)
        if let s = file.resolve(dict["ToUnicode"]).streamValue, let d = file.decode(s) { parseCMap(d) }

        if composite {
            let desc = file.resolve(file.resolve(dict["DescendantFonts"]).arrayValue?.first).dictValue ?? [:]
            defaultWidth = (file.resolve(desc["DW"]).number ?? 1000) / 1000
            let w = (file.resolve(desc["W"]).arrayValue ?? []).map { file.resolve($0) }
            var i = 0
            while i + 1 < w.count {
                guard let first = w[i].intValue else { break }
                if let list = w[i + 1].arrayValue {
                    for (k, v) in list.enumerated() { widths[first + k] = (file.resolve(v).number ?? 0) / 1000 }
                    i += 2
                } else if i + 2 < w.count, let last = w[i + 1].intValue, let v = w[i + 2].number {
                    if last >= first, last - first < 65536 { for k in first...last { widths[k] = v / 1000 } }
                    i += 3
                } else {
                    break
                }
            }
            return
        }

        if let enc = file.resolve(dict["Encoding"]).dictValue, let diffs = file.resolve(enc["Differences"]).arrayValue {
            var code = 0
            for item in diffs {
                if let n = item.intValue { code = n } else if let g = item.nameValue {
                    if unicode[code] == nil {
                        if g.count == 1 { unicode[code] = g } else if g == "space" { unicode[code] = " " }
                        else if g.hasPrefix("uni"), g.count == 7, let v = UInt32(g.dropFirst(3), radix: 16), let u = UnicodeScalar(v) {
                            unicode[code] = String(u)
                        }
                    }
                    code += 1
                }
            }
        }
        var scale = 0.001
        if subtype == "Type3", let m = file.resolve(dict["FontMatrix"]).arrayValue, let a = m.first?.number { scale = abs(a) }
        if let w = file.resolve(dict["Widths"]).arrayValue {
            let first = file.resolve(dict["FirstChar"]).intValue ?? 0
            for (k, v) in w.enumerated() { widths[first + k] = (file.resolve(v).number ?? 0) * scale }
            let fd = file.resolve(dict["FontDescriptor"]).dictValue
            defaultWidth = (file.resolve(fd?["MissingWidth"]).number ?? 0) * scale
        } else {
            // Standard 14 fonts may omit their widths.
            let font = CTFontCreateWithName(base as CFString, 1000, nil)
            for c in 32..<256 {
                let units = Array(text(for: c).utf16)
                guard units.count == 1 else { continue }
                var glyph = CGGlyph()
                guard CTFontGetGlyphsForCharacters(font, units, &glyph, 1) else { continue }
                var adv = CGSize.zero
                CTFontGetAdvancesForGlyphs(font, .horizontal, &glyph, &adv, 1)
                widths[c] = Double(adv.width) / 1000
            }
        }
    }

    private func text(for code: Int) -> String {
        if let u = unicode[code] { return u }
        guard !composite, code >= 32, code < 256 else { return "" }
        return String(bytes: [UInt8(code)], encoding: .windowsCP1252) ?? ""
    }

    func glyphs(_ s: [UInt8]) -> [Glyph] {
        var out: [Glyph] = []
        let step = composite ? 2 : 1
        var i = 0
        while i + step <= s.count {
            let code = composite ? Int(s[i]) << 8 | Int(s[i + 1]) : Int(s[i])
            out.append(Glyph(code: code, length: step, width: widths[code] ?? defaultWidth, text: text(for: code)))
            i += step
        }
        return out
    }

    private func parseCMap(_ data: [UInt8]) {
        func num(_ b: [UInt8]) -> Int { b.suffix(4).reduce(0) { $0 << 8 | Int($1) } }
        func str(_ b: [UInt8]) -> String { String(bytes: b, encoding: .utf16BigEndian) ?? "" }
        var lx = Lexer(data, allowRefs: false)
        var stack: [PDFObj] = []
        while let it = lx.next() {
            switch it {
            case .obj(let o): stack.append(o)
            case .op(let op):
                if op == "endbfchar" {
                    for i in stride(from: 0, to: stack.count - 1, by: 2) {
                        if let a = stack[i].stringValue, let b = stack[i + 1].stringValue { unicode[num(a)] = str(b) }
                    }
                } else if op == "endbfrange" {
                    for i in stride(from: 0, to: stack.count - 2, by: 3) {
                        guard let a = stack[i].stringValue, let b = stack[i + 1].stringValue else { continue }
                        let lo = num(a), hi = num(b)
                        guard hi >= lo, hi - lo < 65536 else { continue }
                        if let list = stack[i + 2].arrayValue {
                            for (k, v) in list.enumerated() { unicode[lo + k] = str(v.stringValue ?? []) }
                        } else if var d = stack[i + 2].stringValue, d.count >= 2 {
                            for c in lo...hi {
                                unicode[c] = str(d)
                                let v = (Int(d[d.count - 2]) << 8 | Int(d[d.count - 1])) + 1
                                d[d.count - 2] = UInt8(truncatingIfNeeded: v >> 8)
                                d[d.count - 1] = UInt8(truncatingIfNeeded: v)
                            }
                        }
                    }
                }
                stack = []
            }
        }
    }
}
