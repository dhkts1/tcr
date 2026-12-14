import AppKit
import Foundation

/// The app mark, drawn in code.
///
/// ## Why code and not an asset
///
/// A committed `.icns` is a binary that drifts silently: change the mark and the
/// icon keeps the old one, and nothing fails. Drawing it here means the whole
/// icon set regenerates from one command.
///
/// ## What it means
///
/// The site's mark (`docs/site/mark.svg`, in its own units): a radial quota chart. Eight rays round
/// a hub, one per account, each as long as that account's quota left, in the
/// panel's ready green, near amber and spent red, over dim full-length tracks.
/// The white hub is the proxy. The tracks and the hub are what keep it from
/// reading as a spark or a spinner. The lengths are a fixed picture of a healthy
/// pool with one account near its limit and one nearly spent, the same as the
/// site, not a live reading.
///
/// ## Small sizes
///
/// At 32 px and below (the Finder list and the Login Items row, which is where
/// the icon is mostly seen) the tracks blur into the rays, so those slots drop
/// them and draw thicker rays and a bigger hub.
enum AppIcon {

    /// Each ray's length as a fraction of its track, clockwise from 12 o'clock,
    /// and its colour: the site mark's eight rays, measured off `mark.svg`.
    private static let rays: [(length: CGFloat, color: NSColor)] = [
        (1.00, ready), (0.75, ready), (0.94, ready), (0.57, ready),
        (0.81, ready), (0.35, near), (0.69, ready), (0.15, spent),
    ]
    private static let ready = srgb(0x66, 0xd0, 0x81)
    private static let near = srgb(0xff, 0xd1, 0x6b)
    private static let spent = srgb(0xea, 0x5a, 0x56)
    private static let track = srgb(0x2f, 0x33, 0x39)
    private static let hub = srgb(0xf2, 0xf2, 0xef)

    private static func srgb(_ r: Int, _ g: Int, _ b: Int) -> NSColor {
        NSColor(
            srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
    }

    /// The squircle's material, from the recommended mark's app icon
    /// (`docs/design/mark-recommendation.html`, 4c): a top-lit vertical
    /// gradient and a fine inner edge, rather than one flat fill.
    private static let groundTop = srgb(0x15, 0x19, 0x1e)
    private static let groundBottom = srgb(0x05, 0x07, 0x0a)
    private static let edge = NSColor(
        srgbRed: CGFloat(0x3a) / 255, green: CGFloat(0x3f) / 255, blue: CGFloat(0x45) / 255,
        alpha: 0.9)
    /// The light catching the top lip, fading out down the body.
    private static let highlight = NSColor(white: 1, alpha: 0.13)

    /// One `mark.svg` unit in the 1024 design space. The site mark is drawn on
    /// a 32-unit square, and that square is the icon's body here (824 wide),
    /// so the mark keeps the site's proportions: rays from 4.4 to 12.5 units
    /// out, 2.6 thick, round a hub of 2.3.
    private static let unit: CGFloat = 824.0 / 32.0

    /// Draw the mark at `size` points, square.
    static func image(size: CGFloat) -> NSImage {
        NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            let s = size / 1024.0  // design space is 1024, the largest icns slot
            let small = size <= 32
            let u = unit * s

            // macOS icons do not fill their square: the grid leaves a margin so
            // adjacent icons breathe, and the drop shadow lives in it.
            let ground = rect.insetBy(dx: 100 * s, dy: 100 * s)
            let squircle = NSBezierPath(
                roundedRect: ground, xRadius: 185 * s, yRadius: 185 * s)

            // A soft shadow under the body, as on every stock macOS icon. Not
            // at 32 px and below, where it is a grey smudge round the edge.
            if !small, let context = NSGraphicsContext.current?.cgContext {
                context.saveGState()
                context.setShadow(
                    offset: CGSize(width: 0, height: -12 * s), blur: 28 * s,
                    color: NSColor(white: 0, alpha: 0.45).cgColor)
                groundBottom.setFill()
                squircle.fill()
                context.restoreGState()
            }

            // Lit from above: lighter at the top, the site's near-black at the
            // foot. Pure black reads as a hole next to real macOS icons.
            if let light = NSGradient(starting: groundTop, ending: groundBottom) {
                light.draw(in: squircle, angle: -90)
            } else {
                FileHandle.standardError.write(Data("icon: no gradient, flat body\n".utf8))
                groundBottom.setFill()
                squircle.fill()
            }

            // A fine edge so the body still has a rim on a dark wallpaper.
            // Stroked inside the body (clipped, twice the width), so it never
            // grows the silhouette. Its true width, with no one-pixel floor:
            // floored, it became a light ring that dominated the 64 px tile
            // and framed the 16 px one. At 32 px and below there is none; the
            // lighter top of the body is edge enough there.
            if !small {
                NSGraphicsContext.saveGraphicsState()
                squircle.addClip()
                edge.setStroke()
                squircle.lineWidth = 2 * 6.6 * s
                squircle.stroke()
                NSGraphicsContext.restoreGraphicsState()
            }

            // A thin highlight on the inside of the top lip, fading out within
            // the top fifth: the light the gradient implies, caught by the
            // edge. Below 128 px it is under a pixel and only greys the rim.
            if size >= 128, let context = NSGraphicsContext.current?.cgContext,
                let sheen = NSGradient(starting: highlight, ending: highlight.withAlphaComponent(0))
            {
                context.saveGState()
                squircle.addClip()
                // The same rounded rect as `squircle`, as a CGPath:
                // `NSBezierPath.cgPath` needs macOS 14 and this targets 13.
                context.addPath(
                    CGPath(
                        roundedRect: ground, cornerWidth: 185 * s, cornerHeight: 185 * s,
                        transform: nil))
                context.setLineWidth(2 * 5 * s)
                context.replacePathWithStrokedPath()
                context.clip()
                let fade = NSRect(
                    x: ground.minX, y: ground.maxY - 0.2 * ground.height,
                    width: ground.width, height: 0.2 * ground.height)
                sheen.draw(in: fade, angle: -90)
                context.restoreGState()
            }

            // At 32 px and below the rays thicken and the hub grows a little,
            // with the rays' inner ends pushed out to keep them off the hub.
            let centre = NSPoint(x: rect.midX, y: rect.midY)
            var inner = (small ? 4.7 : 4.4) * u
            var outer = (small ? 12.3 : 12.5) * u
            var width = (small ? 3.3 : 2.6) * u
            var hubRadius = (small ? 2.6 : 2.3) * u
            let pixelHinted = size <= 16
            if pixelHinted {
                // Hinted to whole pixels. The centre of a 16 px canvas is a
                // pixel corner, so an upright ray straddles two columns and
                // is only as bright as its width: 1.6 px gives two columns
                // at ~80%. The 45° rays run through pixel centres, so they
                // are drawn as whole pixels (``diagonalPixels``): stroked,
                // their antialiased edges turned the short red and amber
                // ends into brown smudges. The rays start close to the hub
                // so the diagonals reach far enough to read. The hub covers
                // the 2x2 pixels round the corner nearly whole, so it stays
                // white.
                inner = 1.9
                outer = 5.3
                width = 1.6
                hubRadius = 1.3
            }

            func ray(_ index: Int, length: CGFloat) -> NSBezierPath {
                // 0 is 12 o'clock, counting clockwise; y grows upwards here.
                let angle = 2 * Double.pi * Double(index) / Double(rays.count)
                let dx = CGFloat(sin(angle))
                let dy = CGFloat(cos(angle))
                let end = inner + max(length, 0.02) * (outer - inner)
                let path = NSBezierPath()
                path.move(to: NSPoint(x: centre.x + dx * inner, y: centre.y + dy * inner))
                path.line(to: NSPoint(x: centre.x + dx * end, y: centre.y + dy * end))
                path.lineWidth = width
                path.lineCapStyle = .round
                return path
            }

            /// A diagonal ray as the whole pixels it runs through: the k-th
            /// pixel out has its centre (k + 0.5)·√2 from the canvas centre,
            /// and is lit when that centre lies within half a pixel of the
            /// ray (`core`). `flank` is the two pixels beside each step from
            /// the second out, which a stroke of ~1.4 px would half-cover:
            /// drawn faint, they give the staircase a stroke's mass. Only for
            /// ``pixelHinted``, where the centre is a pixel corner and the
            /// canvas is one point per pixel.
            func diagonalPixels(_ index: Int, length: CGFloat) -> (
                core: NSBezierPath, flank: NSBezierPath
            ) {
                let angle = 2 * Double.pi * Double(index) / Double(rays.count)
                let sx: CGFloat = sin(angle) > 0 ? 1 : -1
                let sy: CGFloat = cos(angle) > 0 ? 1 : -1
                let end = inner + max(length, 0.02) * (outer - inner)
                let core = NSBezierPath()
                let flank = NSBezierPath()
                for k in 0..<Int(size / 2) {
                    let distance = (CGFloat(k) + 0.5) * CGFloat(2).squareRoot()
                    guard distance >= inner - 0.5, distance <= end + 0.5 else { continue }
                    let x = sx > 0 ? centre.x + CGFloat(k) : centre.x - CGFloat(k) - 1
                    let y = sy > 0 ? centre.y + CGFloat(k) : centre.y - CGFloat(k) - 1
                    core.appendRect(NSRect(x: x, y: y, width: 1, height: 1))
                    if k >= 2 {
                        flank.appendRect(NSRect(x: x - sx, y: y, width: 1, height: 1))
                        flank.appendRect(NSRect(x: x, y: y - sy, width: 1, height: 1))
                    }
                }
                return (core, flank)
            }

            // Without tracks (32 px and below) the diagonals, which carry the
            // mark's shortest lengths, fall well short of the uprights and
            // the eight rays read as a plus. So there every length is pulled
            // toward full, order kept: red stays the shortest and amber the
            // next. At 16 px the pull is strongest; no length difference is
            // legible there, and the colours carry near and spent.
            let reach: CGFloat = pixelHinted ? 0.6 : (small ? 0.4 : 0)

            if !small {
                track.setStroke()
                for index in rays.indices { ray(index, length: 1).stroke() }
            }
            for (index, value) in rays.enumerated() {
                let length = reach + (1 - reach) * value.length
                if pixelHinted, !index.isMultiple(of: 2) {
                    let pixels = diagonalPixels(index, length: length)
                    // Only green gets flanks: a faint red or amber pixel on
                    // the dark body reads brown.
                    if value.color == ready {
                        value.color.withAlphaComponent(0.45).setFill()
                        pixels.flank.fill()
                    }
                    value.color.setFill()
                    pixels.core.fill()
                } else {
                    value.color.setStroke()
                    ray(index, length: length).stroke()
                }
            }

            hub.setFill()
            NSBezierPath(
                ovalIn: NSRect(
                    x: centre.x - hubRadius, y: centre.y - hubRadius,
                    width: hubRadius * 2, height: hubRadius * 2)
            ).fill()

            return true
        }
    }

    /// Every slot `iconutil` expects. Missing one does not fail the build — it just
    /// makes macOS scale a neighbour, which is where a soft, slightly wrong icon in
    /// the Dock comes from.
    private static let slots: [(name: String, points: CGFloat, scale: CGFloat)] = [
        ("icon_16x16", 16, 1), ("icon_16x16@2x", 16, 2),
        ("icon_32x32", 32, 1), ("icon_32x32@2x", 32, 2),
        ("icon_128x128", 128, 1), ("icon_128x128@2x", 128, 2),
        ("icon_256x256", 256, 1), ("icon_256x256@2x", 256, 2),
        ("icon_512x512", 512, 1), ("icon_512x512@2x", 512, 2),
    ]

    static let flag = "--render-icon"

    static func requestedDirectory(_ arguments: [String] = CommandLine.arguments) -> URL? {
        guard let i = arguments.firstIndex(of: flag), i + 1 < arguments.count else { return nil }
        return URL(fileURLWithPath: arguments[i + 1])
    }

    /// Write a full `.iconset` directory, which `iconutil -c icns` turns into the
    /// bundle's icon.
    static func writeIconSet(to directory: URL) -> Never {
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true)
        } catch {
            FileHandle.standardError.write(Data("cannot create \(directory.path)\n".utf8))
            exit(1)
        }

        var written = 0
        for slot in slots {
            let pixels = slot.points * slot.scale
            let image = image(size: pixels)
            guard let tiff = image.tiffRepresentation,
                let rep = NSBitmapImageRep(data: tiff),
                let png = rep.representation(using: .png, properties: [:])
            else {
                FileHandle.standardError.write(Data("render failed: \(slot.name)\n".utf8))
                continue
            }
            let url = directory.appendingPathComponent("\(slot.name).png")
            do {
                try png.write(to: url)
                written += 1
            } catch {
                FileHandle.standardError.write(Data("write failed: \(slot.name)\n".utf8))
            }
        }
        print("wrote \(written)/\(slots.count) icon slots into \(directory.path)")
        exit(written == slots.count ? 0 : 1)
    }
}
