// Renders the Conductor Office app icon (1024px, macOS squircle): the office's conductor critter
// raising a baton under the stars. Regenerate with: swift scripts/render-icon.swift assets/AppIcon.png
import Foundation
import ImageIO
import UniformTypeIdentifiers

func col(_ h: String, _ a: CGFloat = 1) -> CGColor {
    var v: UInt64 = 0; Scanner(string: String(h.dropFirst())).scanHexInt64(&v)
    return CGColor(srgbRed: CGFloat((v >> 16) & 255) / 255, green: CGFloat((v >> 8) & 255) / 255,
                   blue: CGFloat(v & 255) / 255, alpha: a)
}

let SPR = [
    ".....T......",
    "....TTT.....",
    ".....T......",
    "...OOOOOO...",
    "..OHHOOOOO..",
    ".OHOOOOOOOS.",
    ".OOWEOOWEOS.",
    ".OPEEOOEEPS.",
    ".OOOOOOOOOS.",
    "..OOOOOOOS..",
    "...SSSSSS...",
    "...F....F...",
]
let BOSS: [Character: String] = ["T": "#ffd27a", "O": "#d97757", "H": "#f3a584", "S": "#b4573a",
                                 "E": "#2a1a14", "F": "#8a3d26", "W": "#ffffff", "P": "#ff9aa8"]

final class Icon {
    let S = 1024
    let ctx: CGContext
    init() {
        ctx = CGContext(data: nil, width: S, height: S, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.translateBy(x: 0, y: CGFloat(S)); ctx.scaleBy(x: 1, y: -1)   // top-left origin
        ctx.interpolationQuality = .none
        ctx.setShouldAntialias(false)
    }
    let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
    var shape: CGPath { CGPath(roundedRect: tile, cornerWidth: 185, cornerHeight: 185, transform: nil) }

    func base(_ top: String, _ bottom: String) {
        ctx.setShouldAntialias(true)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: 10), blur: 28, color: col("#000000", 0.45))
        ctx.addPath(shape); ctx.setFillColor(col(bottom)); ctx.fillPath()
        ctx.restoreGState()
        ctx.addPath(shape); ctx.clip()
        let g = CGGradient(colorsSpace: nil, colors: [col(top), col(bottom)] as CFArray, locations: [0, 1])!
        ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: 100), end: CGPoint(x: 0, y: 924), options: [])
        ctx.setShouldAntialias(false)
    }
    func glow(_ c: String, _ x: CGFloat, _ y: CGFloat, _ r: CGFloat, _ a: CGFloat) {
        let g = CGGradient(colorsSpace: nil, colors: [col(c, a), col(c, 0)] as CFArray, locations: [0, 1])!
        ctx.drawRadialGradient(g, startCenter: CGPoint(x: x, y: y), startRadius: 0,
                               endCenter: CGPoint(x: x, y: y), endRadius: r, options: [])
    }
    func rect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ c: String, _ a: CGFloat = 1) {
        ctx.setFillColor(col(c, a)); ctx.fill(CGRect(x: x, y: y, width: w, height: h))
    }
    // Pixel grid helper: u = size of one art pixel, (ox, oy) = origin in px.
    func cell(_ ox: CGFloat, _ oy: CGFloat, _ u: CGFloat, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ c: String, _ a: CGFloat = 1) {
        rect(ox + x * u, oy + y * u, w * u, h * u, c, a)
    }
    func critter(_ ox: CGFloat, _ oy: CGFloat, _ u: CGFloat, headset: Bool = true, rows: Int = 12) {
        for (r, row) in SPR.prefix(rows).enumerated() {
            for (c, ch) in row.enumerated() where ch != "." { cell(ox, oy, u, CGFloat(c), CGFloat(r), 1, 1, BOSS[ch]!) }
        }
        if headset {
            cell(ox, oy, u, 2, 2, 8, 1, "#3c4252")
            cell(ox, oy, u, 1, 3, 1, 1, "#3c4252"); cell(ox, oy, u, 10, 3, 1, 1, "#3c4252")
            cell(ox, oy, u, 0, 5, 1, 3, "#2a2f3b"); cell(ox, oy, u, 11, 5, 1, 3, "#2a2f3b")
            cell(ox, oy, u, 11, 8, 1, 1, "#2a2f3b"); cell(ox, oy, u, 9, 9, 2, 1, "#2a2f3b")
        }
    }
    func save(_ path: String) {
        let img = ctx.makeImage()!
        let d = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(d, img, nil); CGImageDestinationFinalize(d)
    }
}

let out = CommandLine.arguments[1]   // output PNG path
// B — Conductor with baton: raised baton, sparkle at the tip, stars.
do {
    let i = Icon(); i.base("#2a2440", "#14131f")
    let u: CGFloat = 44, ox: CGFloat = 512 - 8 * u, oy: CGFloat = 330
    for (x, y) in [(3, -5), (7, -4), (1, -1), (15, 9), (0, 7)] {   // stars (art px)
        i.cell(ox, oy, u, CGFloat(x), CGFloat(y), 0.5, 0.5, "#e6eaf0", 0.7)
    }
    i.glow("#ffd36b", ox + 15.5 * u, oy - 2.5 * u, 260, 0.30)
    i.cell(ox, oy, u, 2, 12, 8, 0.5, "#000000", 0.35)
    i.critter(ox, oy, u, headset: false)
    for k in 0..<4 { i.cell(ox, oy, u, CGFloat(11 + k), CGFloat(5 - k), 1, 1, k == 0 ? "#3b2a20" : "#e6eaf0") } // baton
    i.cell(ox, oy, u, 15, -3, 1, 3, "#ffd36b"); i.cell(ox, oy, u, 14, -2, 3, 1, "#ffd36b")                     // sparkle
    i.cell(ox, oy, u, 15, -2, 1, 1, "#ffffff")
    i.save(out)
}
