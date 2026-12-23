import Foundation

public enum PDFCleanError: LocalizedError {
    case notPDF, encrypted, damaged, unsupportedContent

    public var errorDescription: String? {
        switch self {
        case .notPDF: return "Este archivo no es un PDF."
        case .encrypted: return "Este PDF está protegido. Quitamarcas no quita contraseñas ni restricciones."
        case .damaged: return "Este PDF está dañado y no se puede leer."
        case .unsupportedContent: return "No se ha podido crear una copia válida de este PDF."
        }
    }
}

/// Minimal PDF reader/writer: loads objects on demand and rewrites the whole file.
final class PDFFile {
    private enum Entry { case offset(Int), packed(stream: Int, index: Int), free }

    private let bytes: [UInt8]
    private var entries: [Int: Entry] = [:]
    private var cache: [Int: PDFObj] = [:]
    private var packs: [Int: [Int: PDFObj]] = [:]
    private var loading: Set<Int> = []
    private var rebuilt = false
    var usesXRefStreams = false
    private(set) var trailer: [String: PDFObj] = [:]

    init(data: Data) throws {
        var all = [UInt8](data)
        guard let head = PDFFile.find("%PDF-", in: all, from: 0, to: min(all.count, 2048)) else { throw PDFCleanError.notPDF }
        if head > 0 { all.removeFirst(head) }
        bytes = all
        if !loadXRefs() || catalogPages == nil { rebuild() }
        if trailer["Encrypt"] != nil { throw PDFCleanError.encrypted }
        guard catalogPages != nil else { throw PDFCleanError.damaged }
    }

    private var catalogPages: [String: PDFObj]? {
        if trailer["Encrypt"] != nil { return [:] }
        return resolve(resolve(trailer["Root"]).dictValue?["Pages"]).dictValue
    }

    // MARK: Object access

    func resolve(_ o: PDFObj?) -> PDFObj {
        var cur = o ?? .null
        var hops = 0
        while case .ref(let n) = cur, hops < 32 { cur = object(n); hops += 1 }
        if case .ref = cur { return .null }
        return cur
    }

    func object(_ n: Int) -> PDFObj {
        if let o = cache[n] { return o }
        guard loading.insert(n).inserted else { return .null }
        defer { loading.remove(n) }
        var result: PDFObj = .null
        switch entries[n] {
        case .offset(let off)?:
            if let (num, o) = parseIndirect(at: off), num == n {
                result = o
            } else if !rebuilt {
                rebuild()
                if case .offset(let o2)? = entries[n], let (num, o) = parseIndirect(at: o2), num == n { result = o }
            }
        case .packed(let s, _)?:
            result = unpack(s)[n] ?? .null
        default: break
        }
        cache[n] = result
        return result
    }

    private func unpack(_ n: Int) -> [Int: PDFObj] {
        if let p = packs[n] { return p }
        packs[n] = [:]
        guard case .stream(let s) = object(n), let data = decode(s),
              let count = resolve(s.dict["N"]).intValue, let first = resolve(s.dict["First"]).intValue,
              count > 0, count < 1_000_000 else { return [:] }
        var head = Lexer(data)
        var out: [Int: PDFObj] = [:]
        var body = Lexer(data)
        for _ in 0..<count {
            guard let num = head.plainInt(), let off = head.plainInt() else { break }
            body.p = first + off
            if let o = body.object() { out[num] = o }
        }
        packs[n] = out
        return out
    }

    private func parseIndirect(at off: Int) -> (Int, PDFObj)? {
        guard off >= 0, off < bytes.count else { return nil }
        var lx = Lexer(bytes, at: off)
        guard let n = lx.plainInt(), lx.plainInt() != nil, lx.keyword("obj"), let o = lx.object() else { return nil }
        guard case .dict(let d) = o, lx.keyword("stream") else { return (n, o) }
        var s = lx.p
        if s < bytes.count, bytes[s] == 13 { s += 1 }
        if s < bytes.count, bytes[s] == 10 { s += 1 }
        if let len = resolve(d["Length"]).intValue, len >= 0, s + len <= bytes.count {
            var after = Lexer(bytes, at: s + len)
            if after.keyword("endstream") { return (n, .stream(PDFStream(dict: d, raw: Array(bytes[s..<(s + len)])))) }
        }
        guard var e = PDFFile.find("endstream", in: bytes, from: s, to: bytes.count) else { return (n, o) }
        if e > s, bytes[e - 1] == 10 { e -= 1 }
        if e > s, bytes[e - 1] == 13 { e -= 1 }
        return (n, .stream(PDFStream(dict: d, raw: Array(bytes[s..<e]))))
    }

    /// Decoded bytes, or nil when the data uses an image codec.
    func decode(_ s: PDFStream) -> [UInt8]? {
        func list(_ o: PDFObj?) -> [PDFObj] {
            switch resolve(o) {
            case .null: return []
            case .array(let a): return a.map { resolve($0) }
            case let x: return [x]
            }
        }
        let filters = list(s.dict["Filter"] ?? s.dict["F"])
        let parms = list(s.dict["DecodeParms"] ?? s.dict["DP"])
        var data = s.raw
        for (i, f) in filters.enumerated() {
            let p = (i < parms.count ? parms[i].dictValue : nil)?.mapValues { resolve($0) } ?? [:]
            switch f.nameValue ?? "" {
            case "FlateDecode", "Fl":
                guard let d = Filters.inflate(data), let q = Filters.predictor(d, p) else { return nil }
                data = q
            case "LZWDecode", "LZW":
                guard let q = Filters.predictor(Filters.lzw(data, early: p["EarlyChange"]?.intValue ?? 1), p) else { return nil }
                data = q
            case "ASCII85Decode", "A85": data = Filters.ascii85(data)
            case "ASCIIHexDecode", "AHx":
                var lx = Lexer([60] + data + [62])
                data = lx.object()?.stringValue ?? []
            case "RunLengthDecode", "RL": data = Filters.runLength(data)
            default: return nil
            }
        }
        return data
    }

    // MARK: Cross-reference

    private static func find(_ w: String, in b: [UInt8], from: Int, to: Int) -> Int? {
        let u = Array(w.utf8)
        var i = from
        while i + u.count <= to {
            if b[i] == u[0], b[i..<(i + u.count)].elementsEqual(u) { return i }
            i += 1
        }
        return nil
    }

    private func loadXRefs() -> Bool {
        let u = Array("startxref".utf8)
        var i = bytes.count - u.count
        while i >= 0, !(bytes[i] == u[0] && bytes[i..<(i + u.count)].elementsEqual(u)) { i -= 1 }
        guard i >= 0 else { return false }
        var lx = Lexer(bytes, at: i + u.count)
        guard var pos = lx.plainInt() else { return false }
        var seen: Set<Int> = []
        while seen.insert(pos).inserted {
            guard pos < bytes.count, let t = loadXRef(at: pos) else { return false }
            for (k, v) in t where trailer[k] == nil { trailer[k] = v }
            if let x = t["XRefStm"]?.intValue, seen.insert(x).inserted { _ = loadXRef(at: x) }
            guard let prev = t["Prev"]?.intValue else { break }
            pos = prev
        }
        return trailer["Root"] != nil
    }

    private func loadXRef(at pos: Int) -> [String: PDFObj]? {
        var lx = Lexer(bytes, at: pos)
        if lx.keyword("xref") {
            while let start = lx.plainInt() {
                guard let count = lx.plainInt() else { return nil }
                var n = start
                while n < start + count {
                    guard let off = lx.plainInt(), lx.plainInt() != nil else { return nil }
                    if lx.keyword("n") {
                        if entries[n] == nil { entries[n] = .offset(off) }
                    } else if lx.keyword("f") {
                        if entries[n] == nil { entries[n] = .free }
                    } else {
                        return nil
                    }
                    n += 1
                }
            }
            guard lx.keyword("trailer") else { return nil }
            return lx.object()?.dictValue
        }
        guard let s = parseIndirect(at: pos)?.1.streamValue, let data = decode(s),
              let w = s.dict["W"]?.arrayValue?.compactMap({ $0.intValue }), w.count >= 3,
              w.allSatisfy({ (0...8).contains($0) }), w.reduce(0, +) > 0 else { return nil }
        usesXRefStreams = true
        let index = s.dict["Index"]?.arrayValue?.compactMap { $0.intValue } ?? [0, s.dict["Size"]?.intValue ?? 0]
        var p = 0
        func field(_ width: Int, _ def: Int) -> Int {
            guard width > 0 else { return def }
            var v = 0
            for _ in 0..<width { v = (v & 0xFFFFFFFFFFFF) << 8 | Int(data[p]); p += 1 }
            return v
        }
        let rowSize = w.reduce(0, +)
        for k in stride(from: 0, to: index.count - 1, by: 2) where index[k + 1] > 0 {
            for n in index[k]..<(index[k] + index[k + 1]) {
                guard p + rowSize <= data.count else { return s.dict }
                let type = field(w[0], 1), a = field(w[1], 0), c = field(w[2], 0)
                guard entries[n] == nil else { continue }
                switch type {
                case 1: entries[n] = .offset(a)
                case 2: entries[n] = .packed(stream: a, index: c)
                default: entries[n] = .free
                }
            }
        }
        return s.dict
    }

    /// Recovers a damaged file by scanning for `n g obj`.
    private func rebuild() {
        guard !rebuilt else { return }
        rebuilt = true
        entries = [:]
        cache = [:]
        packs = [:]
        var found: [String: PDFObj] = [:]
        var order: [Int] = []
        let obj = Array("obj".utf8), tr = Array("trailer".utf8)
        var i = 0
        while i + 3 <= bytes.count {
            if bytes[i] == 111, i > 3, bytes[i..<(i + 3)].elementsEqual(obj), Lexer.isSpace(bytes[i - 1]) || Lexer.isDigit(bytes[i - 1]) {
                var j = i - 1
                while j >= 0, Lexer.isSpace(bytes[j]) { j -= 1 }
                let g = j
                while j >= 0, Lexer.isDigit(bytes[j]) { j -= 1 }
                if j < g, j >= 0, Lexer.isSpace(bytes[j]) {
                    while j >= 0, Lexer.isSpace(bytes[j]) { j -= 1 }
                    let e = j
                    while j >= 0, Lexer.isDigit(bytes[j]) { j -= 1 }
                    var lx = Lexer(bytes, at: j + 1)
                    if j < e, let n = lx.plainInt() { entries[n] = .offset(j + 1); order.append(n) }
                }
                i += 3
            } else if bytes[i] == 116, i + 7 <= bytes.count, bytes[i..<(i + 7)].elementsEqual(tr) {
                var lx = Lexer(bytes, at: i + 7)
                if let d = lx.object()?.dictValue { found.merge(d) { $1 } }
                i += 7
            } else {
                i += 1
            }
        }
        for n in Set(order).sorted() {
            guard case .offset(let off)? = entries[n], let (_, o) = parseIndirect(at: off), let d = o.dictValue else { continue }
            switch d["Type"]?.nameValue {
            case "ObjStm"?:
                for k in unpack(n).keys where entries[k] == nil { entries[k] = .packed(stream: n, index: 0) }
            case "XRef"?:
                for k in ["Root", "Info", "ID", "Encrypt"] where d[k] != nil { found[k] = d[k] }
            default: break
            }
        }
        if resolve(resolve(found["Root"]).dictValue?["Pages"]).dictValue == nil, found["Encrypt"] == nil {
            for n in entries.keys.sorted() where object(n).dictValue?["Type"]?.nameValue == "Catalog" { found["Root"] = .ref(n) }
        }
        trailer = found
    }

    // MARK: Writing

    /// Writes only reachable objects, so whatever was removed is really gone from the copy.
    func write(overrides: [Int: PDFObj]) -> Data {
        func get(_ n: Int) -> PDFObj { overrides[n] ?? object(n) }
        var top: [String: PDFObj] = [:]
        for k in ["Root", "Info", "ID"] { top[k] = trailer[k] }

        var order: [Int] = []
        var map: [Int: Int] = [:]
        var queue: [Int] = []
        func visit(_ n: Int) {
            guard map[n] == nil else { return }
            if case .null = get(n) { return }
            order.append(n)
            map[n] = order.count
            queue.append(n)
        }
        for k in ["Root", "Info", "ID"] { top[k]?.forEachRef(visit) }
        while let n = queue.popLast() { get(n).forEachRef(visit) }

        var out = Array("%PDF-1.7\n%".utf8) + [0xE2, 0xE3, 0xCF, 0xD3, 10]
        var offsets = [Int](repeating: 0, count: order.count + 1)
        let renumber: (Int) -> Int? = { map[$0] }

        guard usesXRefStreams else {
            for (i, n) in order.enumerated() {
                offsets[i + 1] = out.count
                out += Array("\(i + 1) 0 obj\n".utf8)
                get(n).write(to: &out, renumber: renumber)
                out += Array("\nendobj\n".utf8)
            }
            let start = out.count
            out += Array("xref\n0 \(order.count + 1)\n0000000000 65535 f \n".utf8)
            for o in offsets.dropFirst() { out += Array(String(format: "%010d 00000 n \n", o).utf8) }
            top["Size"] = .int(order.count + 1)
            out += Array("trailer\n".utf8)
            PDFObj.dict(top).write(to: &out, renumber: renumber)
            out += Array("\nstartxref\n\(start)\n%%EOF\n".utf8)
            return Data(out)
        }

        var rows: [(Int, Int, Int)] = [(0, 0, 65535)] + order.map { _ in (0, 0, 0) }
        var packed: [Int] = []
        for (i, n) in order.enumerated() {
            guard case .stream = get(n) else { packed.append(i); continue }
            rows[i + 1] = (1, out.count, 0)
            out += Array("\(i + 1) 0 obj\n".utf8)
            get(n).write(to: &out, renumber: renumber)
            out += Array("\nendobj\n".utf8)
        }
        for s in stride(from: 0, to: packed.count, by: 200) {
            let id = rows.count
            var head = "", body: [UInt8] = []
            let part = packed[s..<min(s + 200, packed.count)]
            for (k, i) in part.enumerated() {
                head += "\(i + 1) \(body.count) "
                get(order[i]).write(to: &body, renumber: renumber)
                body.append(10)
                rows[i + 1] = (2, id, k)
            }
            let h = Array(head.utf8)
            rows.append((1, out.count, 0))
            out += Array("\(id) 0 obj\n".utf8)
            PDFObj.stream(PDFStream(
                dict: ["Type": .name("ObjStm"), "N": .int(part.count), "First": .int(h.count), "Filter": .name("FlateDecode")],
                raw: Filters.deflate(h + body))).write(to: &out, renumber: renumber)
            out += Array("\nendobj\n".utf8)
        }
        let start = out.count
        rows.append((1, start, 0))
        var table: [UInt8] = []
        for r in rows {
            table.append(UInt8(r.0))
            for sh in stride(from: 32, through: 0, by: -8) { table.append(UInt8(truncatingIfNeeded: r.1 >> sh)) }
            table.append(UInt8(truncatingIfNeeded: r.2 >> 8))
            table.append(UInt8(truncatingIfNeeded: r.2))
        }
        top["Type"] = .name("XRef")
        top["Size"] = .int(rows.count)
        top["W"] = .array([.int(1), .int(5), .int(2)])
        top["Filter"] = .name("FlateDecode")
        out += Array("\(rows.count - 1) 0 obj\n".utf8)
        PDFObj.stream(PDFStream(dict: top, raw: Filters.deflate(table))).write(to: &out, renumber: renumber)
        out += Array("\nendobj\nstartxref\n\(start)\n%%EOF\n".utf8)
        return Data(out)
    }
}
