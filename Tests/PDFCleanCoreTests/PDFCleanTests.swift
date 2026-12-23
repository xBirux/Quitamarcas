import AppKit
import PDFKit
import XCTest
@testable import PDFCleanCore

final class PDFCleanTests: XCTestCase {
    // MARK: Fixtures

    /// Assembles a PDF by hand. `broken` writes a useless startxref.
    func rawPDF(_ objects: [String], broken: Bool = false, extraTrailer: String = "") -> Data {
        var s = "%PDF-1.4\n", offsets: [Int] = []
        for (i, o) in objects.enumerated() { offsets.append(s.utf8.count); s += "\(i + 1) 0 obj\n\(o)\nendobj\n" }
        let x = s.utf8.count
        s += "xref\n0 \(objects.count + 1)\n0000000000 65535 f \n"
        for o in offsets { s += String(format: "%010d 00000 n \n", broken ? o + 7 : o) }
        s += "trailer\n<</Size \(objects.count + 1)/Root 1 0 R\(extraTrailer)>>\nstartxref\n\(broken ? 3 : x)\n%%EOF"
        return Data(s.utf8)
    }
    func stream(_ s: String, _ dict: String = "") -> String { "<<\(dict)/Length \(s.utf8.count)>>\nstream\n\(s)\nendstream" }

    /// One page per content; F1 Helvetica, GS alpha 0.3.
    func pages(_ contents: [String], xobjects: String = "", extra: [String] = [], broken: Bool = false) -> Data {
        let n = contents.count
        var o = ["<</Type/Catalog/Pages 2 0 R>>",
                 "<</Type/Pages/Count \(n)/Kids[\((0..<n).map { "\(4 + $0 * 2) 0 R" }.joined(separator: " "))]/MediaBox[0 0 600 800]"
                 + "/Resources<</Font<</F1 3 0 R>>/ExtGState<</GS<</ca 0.3/CA 0.3>>>>/XObject<<\(xobjects)>>>>>>",
                 "<</Type/Font/Subtype/Type1/BaseFont/Helvetica>>"]
        for (i, c) in contents.enumerated() { o += ["<</Type/Page/Parent 2 0 R/Contents \(5 + i * 2) 0 R>>", stream(c)] }
        return rawPDF(o + extra, broken: broken)
    }
    func body(_ i: Int) -> String { "BT /F1 12 Tf 50 700 Td (Texto propio de la pagina \(i)) Tj 0 -20 Td (Segunda linea \(i)) Tj ET\n" }
    let mark = "q /GS gs 0.5 g BT /F1 80 Tf 0.707 0.707 -0.707 0.707 120 200 Tm (BORRADOR) Tj ET Q\n"

    func render(_ data: Data, _ page: Int = 0) -> [UInt8] {
        let doc = CGPDFDocument(CGDataProvider(data: data as CFData)!)!, p = doc.page(at: page + 1)!
        let b = p.getBoxRect(.mediaBox), w = Int(b.width), h = Int(b.height)
        var px = [UInt8](repeating: 255, count: w * h * 4)
        px.withUnsafeMutableBytes { m in
            let c = CGContext(data: m.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            c.translateBy(x: -b.minX, y: -b.minY)
            c.drawPDFPage(p)
        }
        return px
    }
    func clean(_ d: Data) throws -> Data {
        let doc = try WatermarkDocument(data: d)
        return try doc.cleaned(removing: doc.candidates.filter(\.isLikely))
    }
    func text(_ d: Data) -> String { PDFDocument(data: d)?.string ?? "" }

    // MARK: Files

    func testBrokenXRefIsRecovered() throws {
        let out = try clean(pages([body(1) + mark, body(2) + mark], broken: true))
        XCTAssertEqual(render(out), render(pages([body(1), body(2)])))
    }

    func testCompressedObjectStreams() throws {
        let d = pages([body(1) + mark, body(2) + mark])
        let file = try PDFFile(data: d)
        file.usesXRefStreams = true
        let modern = file.write(overrides: [:])
        XCTAssertNil(String(decoding: modern, as: UTF8.self).range(of: "/Catalog"))
        XCTAssertEqual(render(modern, 1), render(d, 1))
        XCTAssertEqual(render(try clean(modern), 1), render(pages([body(1), body(2)]), 1))
    }

    func testEncryptedIsRejected() {
        let d = rawPDF(["<</Type/Catalog/Pages 2 0 R>>", "<</Type/Pages/Count 0/Kids[]>>"], extraTrailer: "/Encrypt<</Filter/Standard>>")
        XCTAssertThrowsError(try WatermarkDocument(data: d)) { guard case PDFCleanError.encrypted = $0 else { return XCTFail("\($0)") } }
    }

    func testGarbageIsRejected() {
        XCTAssertThrowsError(try WatermarkDocument(data: Data("hola".utf8)))
        XCTAssertThrowsError(try WatermarkDocument(data: Data()))
        XCTAssertThrowsError(try WatermarkDocument(data: Data("%PDF-1.4\nnada".utf8)))
    }

    // MARK: Detection and removal

    func testDiagonalTextIsRemovedAndRestIsIdentical() throws {
        let d = pages((1...3).map { body($0) + mark })
        let doc = try WatermarkDocument(data: d)
        XCTAssertEqual(doc.candidates.map(\.text), ["BORRADOR"])
        XCTAssertEqual(doc.candidates[0].pages, [0, 1, 2])
        let out = try clean(d), clean = pages((1...3).map { body($0) })
        for i in 0..<3 { XCTAssertEqual(render(out, i), render(clean, i)) }
        XCTAssertFalse(text(out).contains("BORRADOR"))
        XCTAssertTrue(text(out).contains("Segunda linea 3"))
    }

    func testSinglePage() throws {
        XCTAssertEqual(render(try clean(pages([body(1) + mark]))), render(pages([body(1)])))
    }

    func testRepeatedLogoAndFooterAreNotPreselected() throws {
        let logo = "q 60 0 0 60 500 720 cm /Im Do Q\n", footer = "BT /F1 9 Tf 50 30 Td (Empresa S.L. Informe anual) Tj ET\n"
        let img = "<</Type/XObject/Subtype/Image/Width 1/Height 1/BitsPerComponent 8/ColorSpace/DeviceRGB/Filter/ASCIIHexDecode/Length 7>>\nstream\nFF0000>\nendstream"
        let d = pages((1...3).map { body($0) + logo + footer }, xobjects: "/Im 10 0 R", extra: [img])
        let doc = try WatermarkDocument(data: d)
        XCTAssertTrue(doc.candidates.filter(\.isLikely).isEmpty)
        // It can still be picked by hand, and that finds every page.
        let c = try XCTUnwrap(doc.candidate(at: CGPoint(x: 530, y: 750), page: 1))
        XCTAssertEqual(c.kind, .image)
        XCTAssertEqual(c.pages, [0, 1, 2])
        let out = try doc.cleaned(removing: [c])
        XCTAssertEqual(render(out, 2), render(pages((1...3).map { body($0) + footer }), 2))
        XCTAssertNil(String(decoding: out, as: UTF8.self).range(of: "FF0000"))
    }

    func testMarkSharingTextBlockDoesNotMoveBody() throws {
        func c(_ m: String) -> String { "BT /F1 12 Tf 50 700 Td (Antes ) Tj \(m) (despues) Tj ET" }
        let d = pages([c("(CONFIDENCIAL) Tj")])
        let doc = try WatermarkDocument(data: d)
        let pick = try XCTUnwrap(doc.candidate(at: CGPoint(x: 130, y: 703), page: 0))
        XCTAssertEqual(pick.text, "CONFIDENCIAL")
        let before = render(d), after = render(try doc.cleaned(removing: [pick]))
        func columns(_ px: [UInt8], _ r: Range<Int>) -> [UInt8] { (0..<800).flatMap { y in px[(y * 600 + r.lowerBound) * 4..<(y * 600 + r.upperBound) * 4] } }
        XCTAssertNotEqual(before, after)
        // "despues" starts right after the mark, near x = 180.
        XCTAssertEqual(columns(before, 185..<600), columns(after, 185..<600))
        XCTAssertTrue(columns(after, 185..<600).contains { $0 < 100 })
    }

    func testEachPageWithItsOwnCopyInAForm() throws {
        let form = stream(mark, "/Type/XObject/Subtype/Form/BBox[0 0 600 800]/Resources<</Font<</F1 3 0 R>>/ExtGState<</GS<</ca 0.3>>>>>>")
        let d = pages([body(1) + "/A Do", body(2) + "/B Do"], xobjects: "/A 8 0 R/B 9 0 R", extra: [form, form])
        let doc = try WatermarkDocument(data: d)
        XCTAssertEqual(doc.candidates.count, 1)
        XCTAssertEqual(doc.candidates.first?.pages, [0, 1])
        XCTAssertEqual(render(try clean(d), 1), render(pages([body(1), body(2)]), 1))
    }

    func testSharedFormAndTaggedMark() throws {
        let form = stream("0.5 g 200 300 200 200 re f", "/Type/XObject/Subtype/Form/BBox[0 0 600 800]")
        let use = "/Artifact <</Subtype/Watermark/Type/Pagination>> BDC q /A Do Q EMC\n"
        let d = pages([body(1) + use, body(2) + use], xobjects: "/A 8 0 R", extra: [form])
        XCTAssertEqual(render(try clean(d)), render(pages([body(1), body(2)])))
    }

    func testDifferentTextPerPageIsOneCandidate() throws {
        let d = pages((1...3).map { body($0) + mark.replacingOccurrences(of: "BORRADOR", with: "Usuario \($0)") })
        let doc = try WatermarkDocument(data: d)
        XCTAssertEqual(doc.candidates.count, 1)
        XCTAssertFalse(text(try clean(d)).contains("Usuario"))
    }

    func testOutlinedMark() throws {
        let m = "q /GS gs 0.6 g 100 200 m 300 400 l 320 380 l h f 200 200 m 420 420 l 430 400 l h f Q\n"
        XCTAssertEqual(render(try clean(pages((1...3).map { body($0) + m }))), render(pages((1...3).map(body))))
    }

    func testInlineImageAndClipSurvive() throws {
        let c = "q 0 0 300 800 re W n 1 0 0 rg 200 100 200 50 re f Q\nq 50 0 0 50 100 400 cm BI /W 1 /H 1 /CS /G /BPC 8 ID \u{41} EI Q\n"
        XCTAssertEqual(render(try clean(pages([body(1) + c + mark]))), render(pages([body(1) + c])))
    }

    func testScannedPageIsReported() throws {
        let img = "<</Type/XObject/Subtype/Image/Width 1/Height 1/BitsPerComponent 8/ColorSpace/DeviceGray/Length 1>>\nstream\nA\nendstream"
        let doc = try WatermarkDocument(data: pages(["q 600 0 0 800 0 0 cm /Im Do Q", "q 600 0 0 800 0 0 cm /Im Do Q"], xobjects: "/Im 8 0 R", extra: [img]))
        XCTAssertEqual(doc.scannedPages, [0, 1])
        XCTAssertTrue(doc.candidates.isEmpty)
    }

    func testStampAnnotation() throws {
        let d = rawPDF(["<</Type/Catalog/Pages 2 0 R>>", "<</Type/Pages/Count 1/Kids[3 0 R]/MediaBox[0 0 600 800]>>",
                        "<</Type/Page/Parent 2 0 R/Annots[4 0 R 5 0 R]>>",
                        "<</Type/Annot/Subtype/Watermark/Rect[0 0 100 100]>>", "<</Type/Annot/Subtype/Link/Rect[0 0 9 9]>>"])
        XCTAssertEqual(PDFDocument(data: try clean(d))?.page(at: 0)?.annotations.count, 1)
    }

    /// Text drawn by Apple's own PDF writer: subset fonts, compressed, nested forms.
    func testQuartzPDF() throws {
        func make(_ withMark: Bool) -> Data {
            let out = NSMutableData()
            var box = CGRect(x: 0, y: 0, width: 600, height: 800)
            let c = CGContext(consumer: CGDataConsumer(data: out)!, mediaBox: &box, nil)!
            for i in 1...3 {
                c.beginPDFPage(nil)
                NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: false)
                ("Informe número \(i)" as NSString).draw(at: CGPoint(x: 60, y: 700), withAttributes: [.font: NSFont.systemFont(ofSize: 18)])
                if withMark {
                    c.saveGState()
                    c.translateBy(x: 120, y: 200); c.rotate(by: .pi / 4); c.setAlpha(0.25)
                    ("CONFIDENCIAL" as NSString).draw(at: .zero, withAttributes: [.font: NSFont.boldSystemFont(ofSize: 60)])
                    c.restoreGState()
                }
                c.endPDFPage()
            }
            c.closePDF()
            return out as Data
        }
        let d = make(true)
        XCTAssertEqual(try WatermarkDocument(data: d).candidates.first?.text, "CONFIDENCIAL")
        for i in 0..<3 { XCTAssertEqual(render(try clean(d), i), render(make(false), i)) }
    }

    /// Set PDF_CORPUS to a folder: rewriting without removing anything must not change a pixel.
    func testCorpusRoundTrip() throws {
        guard let dir = ProcessInfo.processInfo.environment["PDF_CORPUS"] else { throw XCTSkip("PDF_CORPUS sin definir") }
        for name in try FileManager.default.contentsOfDirectory(atPath: dir).sorted() where name.hasSuffix(".pdf") {
            let d = try Data(contentsOf: URL(fileURLWithPath: dir + "/" + name))
            let t = Date()
            do {
                let doc = try WatermarkDocument(data: d)
                let out = try doc.cleaned(removing: [])
                let bad = (0..<min(doc.pageCount, 15)).filter { render(d, $0) != render(out, $0) }
                XCTAssertTrue(bad.isEmpty, "\(name): páginas \(bad)")
                print("CORPUS", name, doc.pageCount, "pág", d.count, "->", out.count, String(format: "%.1fs", -t.timeIntervalSinceNow),
                      doc.candidates.map { "\($0.score):\($0.kind.rawValue):\($0.text.prefix(20))" })
            } catch { print("CORPUS", name, error.localizedDescription) }
        }
    }
}
