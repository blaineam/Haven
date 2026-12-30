import Foundation

/// Which part of a picture becomes the round profile photo: a square, by its centre and how far in it is zoomed.
///
/// Kept apart from any view so the rules (never past the picture's edge, a pinch holds the point under the
/// fingers) can be tested on their own. The centre is a fraction of the picture, not pixels, so a crop chosen on
/// one size of the picture means the same on another. Android's `AvatarCrop.kt` and desktop's `avatarCrop`
/// follow the same rules.
struct AvatarCrop: Codable, Equatable {
    /// Centre of the square, as a fraction of the picture's width and height.
    var centerX: Double = 0.5
    var centerY: Double = 0.5
    /// 1 is the largest square the picture holds, which is what Haven showed before a picture could be cropped.
    var zoom: Double = 1

    /// The photo friends receive is this many pixels a side.
    static let wireSide: Double = 192
    /// One press of an arrow key, or one VoiceOver move, as a share of the square.
    static let nudge: Double = 0.08
    /// One press of a zoom button.
    static let zoomStep: Double = 1.25

    /// The furthest zoom: up to 8 times, while the square still fills the photo friends receive. A small picture can
    /// always be zoomed 3 times, so the control never does nothing.
    static func maxZoom(for picture: CGSize) -> Double {
        max(3, min(8, shortSide(picture) / wireSide))
    }

    /// The square, in the picture's pixels.
    func rect(in picture: CGSize) -> CGRect {
        let side = Self.shortSide(picture) / zoom
        return CGRect(x: centerX * picture.width - side / 2, y: centerY * picture.height - side / 2, width: side, height: side)
    }

    /// Where the whole picture is drawn so that the square exactly fills a view of `viewSide`.
    func pictureFrame(viewSide: Double, picture: CGSize) -> CGRect {
        let r = rect(in: picture)
        let k = viewSide / r.width
        return CGRect(x: -r.minX * k, y: -r.minY * k, width: picture.width * k, height: picture.height * k)
    }

    /// The nearest crop that stays inside the picture and the zoom range.
    func clamped(to picture: CGSize) -> AvatarCrop {
        var c = self
        c.zoom = min(max(zoom.isFinite ? zoom : 1, 1), Self.maxZoom(for: picture))
        let half = Self.shortSide(picture) / c.zoom / 2
        c.centerX = Self.inside(centerX, half / picture.width)
        c.centerY = Self.inside(centerY, half / picture.height)
        return c
    }

    /// The picture dragged by `dx`, `dy` points in a view of `viewSide`: it follows the finger, so the square goes the
    /// other way.
    func dragged(dx: Double, dy: Double, viewSide: Double, picture: CGSize) -> AvatarCrop {
        guard viewSide > 0 else { return self }
        let perPoint = Self.shortSide(picture) / zoom / viewSide
        var c = self
        c.centerX -= dx * perPoint / picture.width
        c.centerY -= dy * perPoint / picture.height
        return c.clamped(to: picture)
    }

    /// The picture moved one step, for keys and VoiceOver.
    func nudged(x: Int, y: Int, picture: CGSize) -> AvatarCrop {
        dragged(dx: Double(x) * Self.nudge, dy: Double(y) * Self.nudge, viewSide: 1, picture: picture)
    }

    /// Zoomed to `target` while the point at `anchorX`, `anchorY` (fractions of the square) stays where it is.
    func zoomed(to target: Double, anchorX: Double = 0.5, anchorY: Double = 0.5, picture: CGSize) -> AvatarCrop {
        let before = rect(in: picture)
        var c = self
        c.zoom = target
        c.zoom = c.clamped(to: picture).zoom
        let side = Self.shortSide(picture) / c.zoom
        c.centerX = (before.minX + anchorX * before.width + (0.5 - anchorX) * side) / picture.width
        c.centerY = (before.minY + anchorY * before.height + (0.5 - anchorY) * side) / picture.height
        return c.clamped(to: picture)
    }

    /// The slider runs 0 to 1 and every bit of travel zooms by the same factor.
    func sliderValue(for picture: CGSize) -> Double {
        min(1, max(0, log(zoom) / log(Self.maxZoom(for: picture))))
    }
    static func zoom(atSlider value: Double, for picture: CGSize) -> Double {
        pow(maxZoom(for: picture), min(max(value, 0), 1))
    }

    private static func shortSide(_ picture: CGSize) -> Double {
        max(1, Double(min(picture.width, picture.height)))
    }
    private static func inside(_ center: Double, _ half: Double) -> Double {
        guard center.isFinite, half < 0.5 else { return 0.5 }
        return min(max(center, half), 1 - half)
    }
}
