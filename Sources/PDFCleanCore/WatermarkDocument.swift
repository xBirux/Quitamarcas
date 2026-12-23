import CoreGraphics
import Foundation

public struct Candidate: Identifiable {
    public let id: String
    public let kind: ElementKind
    /// Text of the mark, when it has any.
    public let text: String
    public let reasons: [String]
    public let score: Int
    /// Zero-based pages where it appears.
    public let pages: [Int]
    /// Outlines in page coordinates, by page.
    public let outlines: [Int: [[CGPoint]]]
    let elements: [Int: [Element]]

    /// Confident enough to remove without asking first.
    public var isLikely: Bool { score >= 5 }
}

/// Finds and removes layered watermarks. Safe to use from any thread.
public final class WatermarkDocument: @unchecked Sendable {
    private struct Page {
        var number: Int?
        var dict: [String: PDFObj]
        var resources: [String: PDFObj]
        var box: CGRect
        var content: [UInt8]
        /// Set when /Resources comes from a parent node.
        var inheritedResources: PDFObj?
        var elements: [Element] = []
    }

    private let file: PDFFile
    private let lock = NSLock()
    private var pages: [Page] = []
    private var groups: [String: Candidate] = [:]
    private var keyOf: [ObjectIdentifier: String] = [:]

    public private(set) var candidates: [Candidate] = []
    /// Pages that are a single image: a mark there is part of the picture.
    public private(set) var scannedPages: [Int] = []
    public private(set) var isSigned = false
    public var pageCount: Int { pages.count }

    public init(data: Data) throws {
        file = try PDFFile(data: data)
        let root = file.resolve(file.trailer["Root"]).dictValue ?? [:]
        collectPages(root["Pages"], inherited: [:], depth: 0)
        guard !pages.isEmpty else { throw PDFCleanError.damaged }
        if let flags = file.resolve(file.resolve(root["AcroForm"]).dictValue?["SigFlags"]).intValue { isSigned = flags & 1 == 1 }
        parsePages()
        group()
    }

    // MARK: Reading

    private var visited: Set<Int> = []
    /// Page tree nodes whose /Resources are inherited by their pages.
    private var sharedResourceNodes: [Int] = []

    private func collectPages(_ ref: PDFObj?, inherited: [String: PDFObj], depth: Int) {
        if let n = ref?.refNumber, !visited.insert(n).inserted { return }
        guard depth < 64, let d = file.resolve(ref).dictValue else { return }
        var inh = inherited
        for k in ["Resources", "MediaBox", "CropBox"] where d[k] != nil { inh[k] = d[k] }
        if let kids = file.resolve(d["Kids"]).arrayValue {
            if d["Resources"] != nil, let n = ref?.refNumber { sharedResourceNodes.append(n) }
            for k in kids { collectPages(k, inherited: inh, depth: depth + 1) }
            return
        }
        let b = (file.resolve(inh["CropBox"] ?? inh["MediaBox"]).arrayValue ?? []).compactMap { file.resolve($0).number }
        let box = b.count == 4 ? CGRect(x: min(b[0], b[2]), y: min(b[1], b[3]), width: abs(b[2] - b[0]), height: abs(b[3] - b[1]))
            : CGRect(x: 0, y: 0, width: 612, height: 792)
        var content: [UInt8] = []
        var readable = true
        let c = file.resolve(d["Contents"])
        for part in c.arrayValue?.map({ file.resolve($0) }) ?? [c] {
            guard let s = part.streamValue else { continue }
            if let bytes = file.decode(s) { content += bytes; content.append(10) } else { readable = false }
        }
        pages.append(Page(number: ref?.refNumber, dict: d, resources: file.resolve(inh["Resources"]).dictValue ?? [:],
                          box: box, content: readable ? content : [], inheritedResources: d["Resources"] == nil ? inh["Resources"] : nil))
    }

    private func parsePages() {
        let parser = ContentParser(file: file)
        var uses: [Int: Int] = [:]
        func count(_ list: [Element]) {
            for e in list { if let n = e.formNumber { uses[n, default: 0] += 1 }; count(e.children) }
        }
        for i in pages.indices {
            pages[i].elements = parser.parse(pages[i].content, container: .page(i), resources: pages[i].resources)
            count(pages[i].elements)
        }
        // A form drawn once is just a wrapper: look inside. A reused one is a unit.
        func flatten(_ list: [Element]) -> [Element] {
            list.flatMap { e -> [Element] in
                if let n = e.formNumber, uses[n] == 1, !e.children.isEmpty { return flatten(e.children) }
                return [e]
            }
        }
        for i in pages.indices { pages[i].elements = flatten(pages[i].elements) + annotations(on: i) }
    }

    private func annotations(on i: Int) -> [Element] {
        let list = file.resolve(pages[i].dict["Annots"]).arrayValue ?? []
        return list.enumerated().compactMap { index, ref in
            guard let d = file.resolve(ref).dictValue, let type = file.resolve(d["Subtype"]).nameValue,
                  ["Watermark", "Stamp", "FreeText"].contains(type) else { return nil }
            let r = (file.resolve(d["Rect"]).arrayValue ?? []).compactMap { file.resolve($0).number }
            guard r.count == 4 else { return nil }
            let rect = CGRect(x: min(r[0], r[2]), y: min(r[1], r[3]), width: abs(r[2] - r[0]), height: abs(r[3] - r[1]))
            let look = file.resolve(file.resolve(d["AP"]).dictValue?["N"]).streamValue?.raw ?? []
            let e = Element(kind: .annotation, container: .annotation(page: i), range: index..<(index + 1),
                            signature: "A|\(type)|\(hashBytes(look))|\(Int(rect.width)),\(Int(rect.height))",
                            quad: rectQuad(rect, .identity), angle: 0, alpha: file.resolve(d["CA"]).number ?? 1, luminance: nil)
            if type == "Watermark" { e.tag = "annot\(index)" }
            if let s = file.resolve(d["Contents"]).stringValue {
                e.text = s.starts(with: [0xFE, 0xFF]) ? String(bytes: s.dropFirst(2), encoding: .utf16BigEndian) ?? "" : String(decoding: s, as: UTF8.self)
            }
            return e
        }
    }

    // MARK: Detection

    private func group() {
        var pagesOf: [String: Set<Int>] = [:]
        for (i, p) in pages.enumerated() { for e in p.elements { pagesOf[e.signature, default: []].insert(i) } }

        func distinctive(_ e: Element) -> Bool { e.isTilted || e.alpha < 0.95 }
        func joins(_ a: Element, _ b: Element) -> Bool {
            if a.tag != nil || b.tag != nil { return a.tag == b.tag }
            guard a.container == b.container, a.kind == b.kind, a.kind == .text || a.kind == .path, a.styleKey == b.styleKey,
                  let s = pagesOf[a.signature], s == pagesOf[b.signature] else { return false }
            return s.count > 1 || distinctive(a)
        }

        var collected: [String: [Int: [Element]]] = [:]
        var samples: [String: [Element]] = [:]
        for (i, p) in pages.enumerated() {
            var start = 0
            while start < p.elements.count {
                var end = start + 1
                while end < p.elements.count, joins(p.elements[end - 1], p.elements[end]) { end += 1 }
                let run = Array(p.elements[start..<end]), first = run[0]
                start = end
                let key: String
                if first.tag != nil {
                    key = "W|" + (label(run).isEmpty ? first.kind.rawValue : label(run))
                } else if (pagesOf[first.signature]?.count ?? 0) > 1 {
                    key = "R|" + hashBytes(run.map(\.signature).joined(separator: "\n").utf8)
                } else if first.kind == .text, distinctive(first) {
                    key = "S|\(first.styleKey)"
                } else {
                    key = "U|" + hashBytes(run.map(\.signature).joined(separator: "\n").utf8)
                }
                collected[key, default: [:]][i, default: []] += run
                if samples[key] == nil { samples[key] = run }
                for e in run { keyOf[ObjectIdentifier(e)] = key }
            }
        }
        for (key, byPage) in collected { groups[key] = evaluate(key, byPage, sample: samples[key]!) }
        candidates = groups.values.filter {
            $0.score >= 4 && ($0.kind != .path || $0.pages.count > 1 || $0.id.hasPrefix("W|"))
        }.sorted { ($0.score, $0.pages.count, $1.id) > ($1.score, $1.pages.count, $0.id) }

        for (i, p) in pages.enumerated() {
            let area = p.box.width * p.box.height
            let full = p.elements.contains {
                guard $0.kind == .image else { return false }
                let r = $0.bounds.intersection(p.box)
                return !r.isNull && r.width * r.height >= 0.8 * area
            }
            let hasText = p.elements.contains { $0.kind == .text }
            let marked = candidates.contains { $0.isLikely && $0.elements[i] != nil }
            if full, !hasText, !marked { scannedPages.append(i) }
        }
    }

    private func label(_ run: [Element]) -> String {
        run.map(\.text).joined(separator: run.count > 1 && run.allSatisfy { $0.text.count <= 1 } ? "" : " ")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private func evaluate(_ key: String, _ byPage: [Int: [Element]], sample: [Element]) -> Candidate {
        let first = sample[0]
        let text = label(sample)
        var score = 0
        var reasons: [String] = []
        if first.tag != nil { score += 6; reasons.append("El PDF la declara como marca de agua") }
        if byPage.count >= 2, byPage.count * 2 >= pages.count { score += 2; reasons.append("Se repite en \(byPage.count) de \(pages.count) páginas") }
        if first.isTilted { score += 3; reasons.append("Está en diagonal") }
        if first.alpha < 0.95 { score += 2; reasons.append("Es semitransparente") }
        let page = byPage.keys.min()!
        let box = pages[page].box
        let extent = sample.map(\.bounds).reduce(CGRect.null) { $0.union($1) }.intersection(box)
        let large = !extent.isNull && extent.width * extent.height >= 0.1 * box.width * box.height
        if large { score += 1; reasons.append("Ocupa buena parte de la página") }
        if let l = first.luminance, l >= 0.55, l <= 0.98 { score += 1; reasons.append("Tiene un color claro") }
        if first.softMask, first.alpha >= 0.95, large { score += 2; reasons.append("Tiene fondo transparente") }
        if !text.isEmpty, text.count < 60, soundsLikeWatermark(text) { score += 2; reasons.append("El texto es típico de una marca de agua") }
        if first.kind == .annotation, first.tag == nil { score += 2; reasons.append("Es un sello o una anotación") }
        return Candidate(id: key, kind: first.kind, text: String(text.prefix(80)), reasons: reasons, score: score,
                         pages: byPage.keys.sorted(), outlines: byPage.mapValues { $0.map(\.quad) }, elements: byPage)
    }

    /// The smallest thing drawn under a point, together with its repetitions on other pages.
    public func candidate(at point: CGPoint, page: Int) -> Candidate? {
        guard pages.indices.contains(page) else { return nil }
        let hits = pages[page].elements.filter { e in
            let path = CGMutablePath()
            path.addLines(between: e.quad)
            path.closeSubpath()
            return path.contains(point) || path.copy(strokingWithWidth: 4, lineCap: .round, lineJoin: .round, miterLimit: 1).contains(point)
        }
        func area(_ e: Element) -> CGFloat {
            let q = e.quad
            return hypot(q[1].x - q[0].x, q[1].y - q[0].y) * hypot(q[3].x - q[0].x, q[3].y - q[0].y)
        }
        guard let best = hits.min(by: { area($0) < area($1) }), let key = keyOf[ObjectIdentifier(best)] else { return nil }
        return groups[key]
    }

    // MARK: Removal

    public func cleaned(removing chosen: [Candidate]) throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        var byContainer: [Container: [Element]] = [:]
        for c in chosen { for list in c.elements.values { for e in list { byContainer[e.container, default: []].append(e) } } }

        var overrides: [Int: PDFObj] = [:]
        var dicts: [Int: [String: PDFObj]] = [:]
        var nextNumber = 1 << 40 // Above any object number in the file; the writer renumbers.

        for (container, removed) in byContainer {
            switch container {
            case .page(let i):
                guard let n = pages[i].number else { throw PDFCleanError.unsupportedContent }
                var d = dicts[n] ?? pages[i].dict
                nextNumber += 1
                overrides[nextNumber] = stream([:], edit(pages[i].content, removed))
                d["Contents"] = .ref(nextNumber)
                let gone = Set(removed.map { ObjectIdentifier($0) })
                let kept = Set(pages[i].elements.filter { $0.container == container && !gone.contains(ObjectIdentifier($0)) }.compactMap(\.resourceName))
                d["Resources"] = .dict(prune(pages[i].resources, Set(removed.compactMap(\.resourceName)).subtracting(kept)))
                dicts[n] = d
            case .form(let n):
                guard let s = file.object(n).streamValue, let data = file.decode(s) else { throw PDFCleanError.unsupportedContent }
                var d = s.dict
                let gone = Set(removed.map { ObjectIdentifier($0) })
                let kept = Set(pages.flatMap(\.elements).filter { $0.container == container && !gone.contains(ObjectIdentifier($0)) }.compactMap(\.resourceName))
                if let r = file.resolve(d["Resources"]).dictValue {
                    d["Resources"] = .dict(prune(r, Set(removed.compactMap(\.resourceName)).subtracting(kept)))
                }
                overrides[n] = stream(d, edit(data, removed))
            case .annotation(let i):
                guard let n = pages[i].number else { throw PDFCleanError.unsupportedContent }
                var d = dicts[n] ?? pages[i].dict
                let drop = Set(removed.map(\.range.lowerBound))
                let list = file.resolve(pages[i].dict["Annots"]).arrayValue ?? []
                d["Annots"] = .array(list.enumerated().filter { !drop.contains($0.offset) }.map(\.element))
                dicts[n] = d
            }
        }
        // Parents would keep the removed images in the file, so each page gets its own resources.
        if !dicts.isEmpty, pages.allSatisfy({ $0.number != nil }) {
            for p in pages {
                guard let n = p.number, let r = p.inheritedResources else { continue }
                var d = dicts[n] ?? p.dict
                if d["Resources"] == nil { d["Resources"] = r }
                dicts[n] = d
            }
            for n in sharedResourceNodes {
                var d = file.object(n).dictValue ?? [:]
                d["Resources"] = nil
                dicts[n] = d
            }
        }
        for (n, d) in dicts { overrides[n] = .dict(d) }
        let data = file.write(overrides: overrides)
        guard let provider = CGDataProvider(data: data as CFData), let check = CGPDFDocument(provider),
              check.numberOfPages == pages.count else { throw PDFCleanError.unsupportedContent }
        return data
    }

    private func edit(_ content: [UInt8], _ removed: [Element]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(content.count)
        var pos = 0
        for e in removed.sorted(by: { $0.range.lowerBound < $1.range.lowerBound }) where e.range.lowerBound >= pos {
            out += content[pos..<e.range.lowerBound]
            out += Array(e.replacement.utf8)
            pos = e.range.upperBound
        }
        return out + content[pos...]
    }

    private func stream(_ dict: [String: PDFObj], _ data: [UInt8]) -> PDFObj {
        var d = dict
        d["DecodeParms"] = nil
        d["Filter"] = .name("FlateDecode")
        return .stream(PDFStream(dict: d, raw: Filters.deflate(data)))
    }

    private func prune(_ resources: [String: PDFObj], _ names: Set<String>) -> [String: PDFObj] {
        guard !names.isEmpty, var x = file.resolve(resources["XObject"]).dictValue else { return resources }
        names.forEach { x[$0] = nil }
        var r = resources
        r["XObject"] = .dict(x)
        return r
    }
}
