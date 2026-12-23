// Dibuja el icono: swift scripts/make-icon.swift <carpeta.iconset>
import AppKit

func rgb(_ h: Int) -> CGColor {
    CGColor(srgbRed: CGFloat(h >> 16 & 255) / 255, green: CGFloat(h >> 8 & 255) / 255, blue: CGFloat(h & 255) / 255, alpha: 1)
}

func draw(_ c: CGContext) { // Lienzo de 1024 x 1024
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let tile = CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824), cornerWidth: 186, cornerHeight: 186, transform: nil)
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: CGColor(gray: 0, alpha: 0.3))
    c.addPath(tile); c.setFillColor(rgb(0x1D2B53)); c.fillPath()
    c.restoreGState()
    c.saveGState()
    c.addPath(tile); c.clip()
    c.drawLinearGradient(CGGradient(colorsSpace: space, colors: [rgb(0x34508F), rgb(0x16213F)] as CFArray, locations: [0, 1])!,
                         start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
    c.restoreGState()

    // Página con la esquina doblada
    let l: CGFloat = 282, r: CGFloat = 742, b: CGFloat = 212, t: CGFloat = 812, fold: CGFloat = 120
    let page = CGMutablePath()
    page.move(to: CGPoint(x: l, y: b + 36))
    page.addArc(tangent1End: CGPoint(x: l, y: t), tangent2End: CGPoint(x: r, y: t), radius: 36)
    page.addLine(to: CGPoint(x: r - fold, y: t))
    page.addLine(to: CGPoint(x: r, y: t - fold))
    page.addArc(tangent1End: CGPoint(x: r, y: b), tangent2End: CGPoint(x: l, y: b), radius: 36)
    page.addArc(tangent1End: CGPoint(x: l, y: b), tangent2End: CGPoint(x: l, y: t), radius: 36)
    page.closeSubpath()
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -12), blur: 30, color: CGColor(gray: 0, alpha: 0.35))
    c.addPath(page); c.setFillColor(rgb(0xFFFFFF)); c.fillPath()
    c.restoreGState()

    c.saveGState()
    c.addPath(page); c.clip()
    c.setFillColor(rgb(0xC3CDE2))
    for (y, w) in [(672, 220), (584, 340), (496, 340), (408, 340), (320, 250)] as [(CGFloat, CGFloat)] {
        c.addPath(CGPath(roundedRect: CGRect(x: 342, y: y, width: w, height: 34), cornerWidth: 17, cornerHeight: 17, transform: nil))
    }
    c.fillPath()
    // La marca, en diagonal, hasta donde llega la goma
    c.translateBy(x: 512, y: 500); c.rotate(by: .pi / 4)
    c.setFillColor(rgb(0xFF5A5F).copy(alpha: 0.88)!)
    c.fill(CGRect(x: -600, y: -62, width: 530, height: 124))
    c.restoreGState()

    c.move(to: CGPoint(x: r - fold, y: t)); c.addLine(to: CGPoint(x: r - fold, y: t - fold)); c.addLine(to: CGPoint(x: r, y: t - fold))
    c.closePath(); c.setFillColor(rgb(0xDCE3F1)); c.fillPath()

    // Goma de borrar
    c.saveGState()
    c.translateBy(x: 512, y: 500); c.rotate(by: .pi / 4)
    let eraser = CGPath(roundedRect: CGRect(x: -120, y: -100, width: 330, height: 200), cornerWidth: 44, cornerHeight: 44, transform: nil)
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -14), blur: 28, color: CGColor(gray: 0, alpha: 0.4))
    c.addPath(eraser); c.setFillColor(rgb(0xFFC53D)); c.fillPath()
    c.restoreGState()
    c.addPath(eraser); c.clip()
    c.setFillColor(rgb(0xFFF3D6)); c.fill(CGRect(x: -120, y: -100, width: 110, height: 200))
    c.restoreGState()
}

let out = URL(fileURLWithPath: CommandLine.arguments[1])
try! FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
for s in [16, 32, 128, 256, 512] {
    for k in [1, 2] {
        let n = s * k
        let c = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: 0,
                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        c.interpolationQuality = .high
        c.scaleBy(x: CGFloat(n) / 1024, y: CGFloat(n) / 1024)
        draw(c)
        let png = NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!
        try! png.write(to: out.appendingPathComponent("icon_\(s)x\(s)\(k == 2 ? "@2x" : "").png"))
    }
}
