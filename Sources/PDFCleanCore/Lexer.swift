import Foundation

enum LexItem {
    case obj(PDFObj)
    case op(String)
}

struct Lexer {
    let b: [UInt8]
    var p: Int
    /// `n g R` references exist in files but not in content streams.
    let allowRefs: Bool

    init(_ bytes: [UInt8], at pos: Int = 0, allowRefs: Bool = true) {
        b = bytes
        p = max(0, pos)
        self.allowRefs = allowRefs
    }

    static func isSpace(_ c: UInt8) -> Bool { c == 32 || c == 10 || c == 13 || c == 9 || c == 12 || c == 0 }
    static func isDelimiter(_ c: UInt8) -> Bool {
        switch c {
        case 40, 41, 60, 62, 91, 93, 123, 125, 47, 37: return true
        default: return false
        }
    }
    static func isRegular(_ c: UInt8) -> Bool { !isSpace(c) && !isDelimiter(c) }
    static func isDigit(_ c: UInt8) -> Bool { c >= 48 && c <= 57 }

    mutating func skipSpace() {
        while p < b.count {
            if Lexer.isSpace(b[p]) {
                p += 1
            } else if b[p] == 37 {
                while p < b.count, b[p] != 10, b[p] != 13 { p += 1 }
            } else {
                return
            }
        }
    }

    mutating func next(depth: Int = 0) -> LexItem? {
        skipSpace()
        guard p < b.count else { return nil }
        let c = b[p]
        switch c {
        case 47: return .obj(.name(readName()))
        case 40: return .obj(.string(readLiteral()))
        case 60:
            if p + 1 < b.count, b[p + 1] == 60 { p += 2; return .obj(readDict(depth: depth)) }
            return .obj(.string(readHex()))
        case 91:
            p += 1
            var items: [PDFObj] = []
            guard depth < 200 else { return .obj(.null) }
            while true {
                skipSpace()
                guard p < b.count else { break }
                if b[p] == 93 { p += 1; break }
                guard let it = next(depth: depth + 1) else { break }
                if case .obj(let o) = it { items.append(o) }
            }
            return .obj(.array(items))
        case 41, 62, 93, 123, 125:
            p += 1
            return .op(String(UnicodeScalar(c)))
        case 43, 45, 46, 48...57:
            return .obj(readNumber())
        default:
            let s = p
            while p < b.count, Lexer.isRegular(b[p]) { p += 1 }
            let w = String(decoding: b[s..<p], as: UTF8.self)
            switch w {
            case "true": return .obj(.bool(true))
            case "false": return .obj(.bool(false))
            case "null": return .obj(.null)
            default: return .op(w)
            }
        }
    }

    mutating func object() -> PDFObj? {
        if case .obj(let o)? = next() { return o }
        return nil
    }

    mutating func keyword(_ w: String) -> Bool {
        skipSpace()
        let u = Array(w.utf8)
        guard p + u.count <= b.count, b[p..<(p + u.count)].elementsEqual(u) else { return false }
        p += u.count
        return true
    }

    mutating func plainInt() -> Int? {
        skipSpace()
        let s = p
        var v = 0
        while p < b.count, Lexer.isDigit(b[p]), p - s < 18 { v = v * 10 + Int(b[p] - 48); p += 1 }
        return p > s ? v : nil
    }

    private mutating func readNumber() -> PDFObj {
        let s = p
        var isInt = true
        while p < b.count, Lexer.isDigit(b[p]) || b[p] == 46 || b[p] == 43 || b[p] == 45 {
            if p > s, b[p] == 45 || b[p] == 43 { if Lexer.isDigit(b[p - 1]) { break } }
            if !Lexer.isDigit(b[p]) && !(p == s && b[p] != 46) { isInt = false }
            p += 1
        }
        let text = String(decoding: b[s..<p], as: UTF8.self)
        if isInt, let v = Int(text) {
            if allowRefs, v >= 0, Lexer.isDigit(b[s]) {
                let save = p
                if p < b.count, Lexer.isSpace(b[p]), plainInt() != nil {
                    skipSpace()
                    if p < b.count, b[p] == 82, p + 1 >= b.count || !Lexer.isRegular(b[p + 1]) {
                        p += 1
                        return .ref(v)
                    }
                }
                p = save
            }
            return .int(v)
        }
        if let d = Double(text) { return .real(d) }
        // Tolerate malformed numbers such as "--5" or "1.2.3".
        var t = text
        while t.hasPrefix("--") { t.removeFirst() }
        return .real(Double(t) ?? Double(t.split(separator: ".").prefix(2).joined(separator: ".")) ?? 0)
    }

    private static func hexValue(_ c: UInt8) -> UInt8? {
        switch c {
        case 48...57: return c - 48
        case 65...70: return c - 55
        case 97...102: return c - 87
        default: return nil
        }
    }

    private mutating func readName() -> String {
        p += 1
        var s = String.UnicodeScalarView()
        while p < b.count, Lexer.isRegular(b[p]) {
            if b[p] == 35, p + 2 < b.count, let h = Lexer.hexValue(b[p + 1]), let l = Lexer.hexValue(b[p + 2]) {
                s.append(UnicodeScalar(h << 4 | l))
                p += 3
            } else {
                s.append(UnicodeScalar(b[p]))
                p += 1
            }
        }
        return String(s)
    }

    private mutating func readHex() -> [UInt8] {
        p += 1
        var out: [UInt8] = []
        var hi: UInt8?
        while p < b.count, b[p] != 62 {
            if let v = Lexer.hexValue(b[p]) {
                if let h = hi { out.append(h << 4 | v); hi = nil } else { hi = v }
            }
            p += 1
        }
        p += 1
        if let h = hi { out.append(h << 4) }
        return out
    }

    private mutating func readLiteral() -> [UInt8] {
        p += 1
        var out: [UInt8] = []
        var depth = 1
        while p < b.count {
            let c = b[p]
            p += 1
            switch c {
            case 40: depth += 1; out.append(c)
            case 41:
                depth -= 1
                if depth == 0 { return out }
                out.append(c)
            case 13:
                if p < b.count, b[p] == 10 { p += 1 }
                out.append(10)
            case 92:
                guard p < b.count else { return out }
                let e = b[p]
                p += 1
                switch e {
                case 110: out.append(10)
                case 114: out.append(13)
                case 116: out.append(9)
                case 98: out.append(8)
                case 102: out.append(12)
                case 13: if p < b.count, b[p] == 10 { p += 1 }
                case 10: break
                case 48...55:
                    var v = Int(e - 48)
                    var n = 1
                    while n < 3, p < b.count, b[p] >= 48, b[p] <= 55 { v = v * 8 + Int(b[p] - 48); p += 1; n += 1 }
                    out.append(UInt8(truncatingIfNeeded: v))
                default: out.append(e)
                }
            default: out.append(c)
            }
        }
        return out
    }

    private mutating func readDict(depth: Int) -> PDFObj {
        var d: [String: PDFObj] = [:]
        guard depth < 200 else { return .null }
        while true {
            skipSpace()
            guard p < b.count else { break }
            if b[p] == 62 { p += (p + 1 < b.count && b[p + 1] == 62) ? 2 : 1; break }
            let before = p
            guard case .obj(.name(let k))? = next(depth: depth + 1) else {
                // Do not swallow the rest of a damaged file.
                if before + 6 <= b.count, b[before..<(before + 6)].elementsEqual(Array("endobj".utf8)) { p = before; break }
                continue
            }
            skipSpace()
            if p < b.count, b[p] == 62 { continue }
            if case .obj(let v)? = next(depth: depth + 1) { d[k] = v }
        }
        return .dict(d)
    }
}
