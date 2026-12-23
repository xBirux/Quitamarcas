import Foundation

struct PDFStream {
    var dict: [String: PDFObj]
    var raw: [UInt8]
}

indirect enum PDFObj {
    case null
    case bool(Bool)
    case int(Int)
    case real(Double)
    case string([UInt8])
    case name(String)
    case array([PDFObj])
    case dict([String: PDFObj])
    case stream(PDFStream)
    case ref(Int)

    var number: Double? {
        switch self {
        case .int(let i): return Double(i)
        case .real(let d): return d
        default: return nil
        }
    }
    var intValue: Int? {
        switch self {
        case .int(let i): return i
        case .real(let d) where abs(d) < 1e15: return Int(d)
        default: return nil
        }
    }
    var nameValue: String? { if case .name(let n) = self { return n }; return nil }
    var stringValue: [UInt8]? { if case .string(let s) = self { return s }; return nil }
    var arrayValue: [PDFObj]? { if case .array(let a) = self { return a }; return nil }
    var streamValue: PDFStream? { if case .stream(let s) = self { return s }; return nil }
    var refNumber: Int? { if case .ref(let n) = self { return n }; return nil }
    /// Dictionary of a dict or of a stream.
    var dictValue: [String: PDFObj]? {
        switch self {
        case .dict(let d): return d
        case .stream(let s): return s.dict
        default: return nil
        }
    }

    func forEachRef(_ body: (Int) -> Void) {
        switch self {
        case .ref(let n): body(n)
        case .array(let a): a.forEach { $0.forEachRef(body) }
        case .dict(let d): d.values.forEach { $0.forEachRef(body) }
        case .stream(let s): s.dict.forEach { if $0.key != "Length" { $0.value.forEachRef(body) } }
        default: break
        }
    }

    func write(to out: inout [UInt8], renumber: (Int) -> Int?) {
        switch self {
        case .null: out += Array("null".utf8)
        case .bool(let b): out += Array((b ? "true" : "false").utf8)
        case .int(let i): out += Array(String(i).utf8)
        case .real(let d): out += Array(formatNumber(d).utf8)
        case .string(let s):
            let hex = Array("0123456789ABCDEF".utf8)
            if s.allSatisfy({ $0 >= 32 && $0 < 127 }) {
                out.append(40)
                for c in s {
                    if c == 40 || c == 41 || c == 92 { out.append(92) }
                    out.append(c)
                }
                out.append(41)
            } else {
                out.append(60)
                for c in s { out.append(hex[Int(c >> 4)]); out.append(hex[Int(c & 15)]) }
                out.append(62)
            }
        case .name(let n): writeName(n, to: &out)
        case .array(let a):
            out.append(91)
            for (i, v) in a.enumerated() {
                if i > 0 { out.append(32) }
                v.write(to: &out, renumber: renumber)
            }
            out.append(93)
        case .dict(let d): writeDict(d, to: &out, renumber: renumber)
        case .stream(let s):
            var d = s.dict
            d["Length"] = .int(s.raw.count)
            writeDict(d, to: &out, renumber: renumber)
            out += Array("\nstream\n".utf8)
            out += s.raw
            out += Array("\nendstream".utf8)
        case .ref(let n):
            if let m = renumber(n) { out += Array("\(m) 0 R".utf8) } else { out += Array("null".utf8) }
        }
    }
}

func formatNumber(_ d: Double) -> String {
    guard d.isFinite else { return "0" }
    if d == d.rounded(), abs(d) < 1e15 { return String(Int(d)) }
    var s = String(format: "%.8f", locale: Locale(identifier: "en_US_POSIX"), d)
    while s.hasSuffix("0") { s.removeLast() }
    if s.hasSuffix(".") { s.removeLast() }
    return s == "-0" ? "0" : s
}

private func writeDict(_ d: [String: PDFObj], to out: inout [UInt8], renumber: (Int) -> Int?) {
    out += [60, 60]
    for k in d.keys.sorted() {
        writeName(k, to: &out)
        out.append(32)
        d[k]!.write(to: &out, renumber: renumber)
    }
    out += [62, 62]
}

private func writeName(_ n: String, to out: inout [UInt8]) {
    out.append(47)
    for u in n.unicodeScalars {
        let c = UInt8(truncatingIfNeeded: u.value)
        if c > 32, c < 127, c != 35, !Lexer.isDelimiter(c) {
            out.append(c)
        } else {
            out += Array(String(format: "#%02X", Int(c)).utf8)
        }
    }
}
