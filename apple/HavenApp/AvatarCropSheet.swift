import SwiftUI
import ImageIO

/// A picture on its way to becoming the profile photo, and the crop to start from.
struct AvatarCropRequest: Identifiable {
    let id = UUID()
    let source: PlatformImage
    var crop = AvatarCrop()
}

/// A finished profile photo, with what it was cut from so it can be adjusted again later on this device.
struct AvatarPick {
    let image: PlatformImage
    let source: PlatformImage
    let crop: AvatarCrop

    /// Longest edge of the picture kept for adjusting. At the furthest zoom that still fills the photo friends receive.
    static let sourceEdge: CGFloat = 2048
    /// Largest profile photo kept on this device. Friends get a smaller one (`ProfileStore.avatarBase64`).
    static let photoSide: CGFloat = 1024
}

/// Move and zoom a picture inside the circle everyone will see, before it becomes the profile photo.
/// Fingers, trackpad, mouse, keyboard and VoiceOver can all do both.
struct AvatarCropSheet: View {
    private let request: AvatarCropRequest
    private let picture: CGSize
    private let onUse: (AvatarPick) -> Void
    @State private var crop: AvatarCrop
    @Environment(\.dismiss) private var dismiss

    init(request: AvatarCropRequest, onUse: @escaping (AvatarPick) -> Void) {
        let size = request.source.pixelSize
        let picture = CGSize(width: max(1, size.width), height: max(1, size.height))
        self.request = request
        self.picture = picture
        self.onUse = onUse
        _crop = State(initialValue: request.crop.clamped(to: picture))
    }

    var body: some View {
        #if os(macOS)
        HavenMacSheet(String(localized: "Adjust photo")) {
            editor
        } footer: {
            Button("Done") { use() }
                .accessibilityIdentifier("avatarCropDone")
                .buttonStyle(BrandButtonStyle())
                .keyboardShortcut(.defaultAction)
        }
        #else
        NavigationStack {
            ZStack {
                HavenBackground()
                editor.padding(20)
            }
            .navigationTitle("Adjust photo")
            .havenInlineNavTitle()
            .toolbar {
                ToolbarItem(placement: .havenCancelLeading) {
                    Button("Cancel") { dismiss() }.havenToolbarPill().accessibilityIdentifier("avatarCropCancel")
                }
                ToolbarItem(placement: .havenConfirmTrailing) {
                    Button("Done") { use() }.havenToolbarPill(tint: HavenTheme.pink).accessibilityIdentifier("avatarCropDone")
                }
            }
        }
        #endif
    }

    private var editor: some View {
        VStack(spacing: 18) {
            AvatarCropSurface(source: request.source, picture: picture, crop: $crop)
                .aspectRatio(1, contentMode: .fit)
                .frame(maxWidth: 420, maxHeight: 420)
            Text("Drag to move, pinch to zoom")
                .font(.footnote).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityHidden(true)   // the picture's own actions say how
            HStack(spacing: 12) {
                zoomButton("Zoom out", icon: "minus.magnifyingglass", by: 1 / AvatarCrop.zoomStep)
                    .disabled(crop.zoom <= 1)
                Slider(value: Binding(
                    get: { crop.sliderValue(for: picture) },
                    set: { crop = crop.zoomed(to: AvatarCrop.zoom(atSlider: $0, for: picture), picture: picture) }
                ), in: 0...1) { Text("Zoom") }
                    .labelsHidden()
                    .tint(HavenTheme.pink)
                    .accessibilityValue(crop.zoomText)
                    .accessibilityIdentifier("avatarCropZoom")
                zoomButton("Zoom in", icon: "plus.magnifyingglass", by: AvatarCrop.zoomStep)
                    .disabled(crop.zoom >= AvatarCrop.maxZoom(for: picture))
            }
            .frame(maxWidth: 420)
        }
        .frame(maxWidth: .infinity)
    }

    private func zoomButton(_ label: LocalizedStringKey, icon: String, by factor: Double) -> some View {
        Button { crop = crop.zoomed(to: crop.zoom * factor, picture: picture) } label: {
            Image(systemName: icon).font(.title3).frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(label))
    }

    private func use() {
        let image = request.source.croppedSquare(crop.rect(in: picture), maxSide: AvatarPick.photoSide)
        onUse(AvatarPick(image: image, source: request.source, crop: crop))
        dismiss()
    }
}

private extension AvatarCrop {
    /// Formatted here: given the number and a format to apply, the Mac reports no value at all.
    var zoomText: Text { Text(verbatim: zoom.formatted(.percent.precision(.fractionLength(0)))) }
}

/// The picture behind a round window. It fills whatever square it is given.
private struct AvatarCropSurface: View {
    let source: PlatformImage
    let picture: CGSize
    @Binding var crop: AvatarCrop
    /// How much of the gesture in progress is already in `crop`. Each change adds only what is new, so moving and
    /// pinching at once work together. The start point tells a new gesture from one the system cut short.
    @State private var drag: (start: CGPoint, done: CGSize)?
    @State private var pinch: (start: CGPoint, done: CGFloat)?
    @FocusState private var focused: Bool

    var body: some View {
        GeometryReader { geo in
            surface(side: min(geo.size.width, geo.size.height))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear { focused = true }
    }

    private func surface(side: CGFloat) -> some View {
        let drawn = crop.pictureFrame(viewSide: side, picture: picture)
        return Image(platformImage: source)
            .resizable()
            .interpolation(.high)
            .frame(width: drawn.width, height: drawn.height)
            .position(x: drawn.midX, y: drawn.midY)
            .frame(width: side, height: side)
            .overlay { Rectangle().subtracting(Circle()).fill(.black.opacity(0.55)) }
            .overlay { Circle().strokeBorder(.white.opacity(0.9), lineWidth: 2) }
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .contentShape(Rectangle())
            .gesture(dragGesture(side: side))
            .simultaneousGesture(pinchGesture)
            .focusable()
            .focused($focused)
            .onKeyPress(phases: [.down, .repeat]) { key($0) }
            #if os(macOS)
            // The Mac drops the value of a plain group, so VoiceOver gets a text in the picture's place: its value is the zoom.
            .accessibilityRepresentation { spoken(crop.zoomText) }
            #else
            .modifier(Spoken(surface: self))
            #endif
    }

    /// What VoiceOver reads for the picture and can do with it.
    private func spoken<V: View>(_ view: V) -> some View {
        view
            .accessibilityLabel(Text("Photo"))
            .accessibilityValue(crop.zoomText)
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: zoom(by: AvatarCrop.zoomStep)
                case .decrement: zoom(by: 1 / AvatarCrop.zoomStep)
                @unknown default: break
                }
            }
            .accessibilityAction(named: Text("Move left")) { move(x: -1, y: 0) }
            .accessibilityAction(named: Text("Move right")) { move(x: 1, y: 0) }
            .accessibilityAction(named: Text("Move up")) { move(x: 0, y: -1) }
            .accessibilityAction(named: Text("Move down")) { move(x: 0, y: 1) }
            .accessibilityIdentifier("avatarCropPhoto")
    }

    #if !os(macOS)
    private struct Spoken: ViewModifier {
        let surface: AvatarCropSurface
        func body(content: Content) -> some View { surface.spoken(content.accessibilityElement(children: .ignore)) }
    }
    #endif

    private func dragGesture(side: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 1)
            .onChanged { v in
                let done: CGSize = drag.flatMap { $0.start == v.startLocation ? $0.done : nil } ?? .zero
                crop = crop.dragged(dx: v.translation.width - done.width, dy: v.translation.height - done.height,
                                    viewSide: side, picture: picture)
                drag = (v.startLocation, v.translation)
            }
            .onEnded { _ in drag = nil }
    }

    private var pinchGesture: some Gesture {
        MagnifyGesture()
            .onChanged { v in
                let done: CGFloat = pinch.flatMap { $0.start == v.startLocation ? $0.done : nil } ?? 1
                guard v.magnification > 0, done > 0 else { return }
                crop = crop.zoomed(to: crop.zoom * Double(v.magnification / done),
                                   anchorX: v.startAnchor.x, anchorY: v.startAnchor.y, picture: picture)
                pinch = (v.startLocation, v.magnification)
            }
            .onEnded { _ in pinch = nil }
    }

    /// Arrow keys move the picture the way they point; + and - zoom.
    private func key(_ press: KeyPress) -> KeyPress.Result {
        switch press.key {
        case .leftArrow: move(x: -1, y: 0)
        case .rightArrow: move(x: 1, y: 0)
        case .upArrow: move(x: 0, y: -1)
        case .downArrow: move(x: 0, y: 1)
        default:
            switch press.characters {
            case "+", "=": zoom(by: AvatarCrop.zoomStep)
            case "-": zoom(by: 1 / AvatarCrop.zoomStep)
            default: return .ignored
            }
        }
        return .handled
    }

    private func move(x: Int, y: Int) { crop = crop.nudged(x: x, y: y, picture: picture) }
    private func zoom(by factor: Double) { crop = crop.zoomed(to: crop.zoom * factor, picture: picture) }
}

// MARK: - Pick, then crop

/// Shows the photo picker, then the crop screen once the picker is off the screen AND the picture has loaded: one can't
/// open over the other, and a picture still in iCloud arrives well after the picker has closed.
private struct AvatarPhotoFlow: ViewModifier {
    @Binding var showPicker: Bool
    @Binding var request: AvatarCropRequest?
    let onUse: (AvatarPick) -> Void
    @State private var pickerClosed = false
    @State private var waiting: PlatformImage?

    func body(content: Content) -> some View {
        content
            .onChange(of: showPicker) { _, showing in
                if showing { pickerClosed = false; waiting = nil }
            }
            .sheet(isPresented: $showPicker, onDismiss: {
                pickerClosed = true
                if let picked = waiting { waiting = nil; request = AvatarCropRequest(source: picked) }
            }) {
                SingleImagePicker { picked in
                    if pickerClosed { request = AvatarCropRequest(source: picked) } else { waiting = picked }
                }
                .macSheetFrame()
            }
            .havenFullScreenCover(item: $request) { AvatarCropSheet(request: $0, onUse: onUse) }
    }
}

extension View {
    /// The one way a profile photo is chosen: pick a picture, move and zoom it, use it. Set `request` directly to
    /// adjust a picture already chosen.
    func avatarPhotoFlow(showPicker: Binding<Bool>, request: Binding<AvatarCropRequest?>,
                         onUse: @escaping (AvatarPick) -> Void) -> some View {
        modifier(AvatarPhotoFlow(showPicker: showPicker, request: request, onUse: onUse))
    }
}

// MARK: - Pixels

extension PlatformImage {
    /// The picture upright and no larger than the crop needs. Safe off the main thread on iOS.
    func avatarSource() -> PlatformImage {
        #if canImport(UIKit)
        let longest = max(pixelSize.width, pixelSize.height)
        if longest <= AvatarPick.sourceEdge, imageOrientation == .up { return self }
        let k = min(1, AvatarPick.sourceEdge / max(1, longest))
        return resized(to: CGSize(width: (pixelSize.width * k).rounded(), height: (pixelSize.height * k).rounded()))
        #else
        return downscaled(maxDimension: AvatarPick.sourceEdge)
        #endif
    }

    #if os(macOS)
    /// Same, straight from a file: ImageIO turns the picture upright and never holds the full-size pixels.
    static func avatarSource(at url: URL) -> PlatformImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: AvatarPick.sourceEdge,
        ]
        guard let file = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(file, 0, options as CFDictionary)
        else { return PlatformImage(contentsOf: url)?.avatarSource() }   // a format ImageIO doesn't read, such as PDF
        return PlatformImage(cgImage: cg)
    }
    #endif

    /// The square `rect` of this picture (in its pixels), at most `maxSide` pixels a side and never enlarged.
    /// Transparent parts become white, since the photo is stored as JPEG.
    func croppedSquare(_ rect: CGRect, maxSide: CGFloat) -> PlatformImage {
        let side = max(1, min(rect.width, maxSide).rounded())
        let k = side / max(rect.width, 1)
        let drawn = CGRect(x: -rect.minX * k, y: -rect.minY * k, width: pixelSize.width * k, height: pixelSize.height * k)
        let square = CGRect(x: 0, y: 0, width: side, height: side)
        #if canImport(UIKit)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: square.size, format: format).image { context in
            UIColor.white.setFill()
            context.fill(square)
            draw(in: drawn)
        }
        #else
        guard let cg = cgImage, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: Int(side), height: Int(side), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return self }
        context.interpolationQuality = .high
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(square)
        // Core Graphics counts up from the bottom.
        context.draw(cg, in: CGRect(x: drawn.minX, y: side - drawn.maxY, width: drawn.width, height: drawn.height))
        guard let out = context.makeImage() else { return self }
        return PlatformImage(cgImage: out)
        #endif
    }
}
