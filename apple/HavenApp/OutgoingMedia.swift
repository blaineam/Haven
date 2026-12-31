import SwiftUI

/// The photos and videos of a post that is still on its way, laid out as they will be once it is out: one fills the card
/// in its own shape, two to ten are pages to swipe, more are the two rows of the feed. So nothing jumps when the real post
/// takes its place. The sizes are `PostMediaView`'s.
struct OutgoingMedia: View {
    let media: [String]
    let stills: [String: PlatformImage]
    /// What is happening to it, and how far that is (nil: cannot be measured yet). nil: nothing is.
    var progress: (line: String, fraction: Double?)?

    @State private var width = lastKnownMediaWidth
    @State private var page: Int?
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var hSizeClass
    private var tallest: CGFloat { hSizeClass == .compact ? 680 : 820 }
    #else
    private let tallest: CGFloat = 820
    #endif

    static func shown(_ media: [String]) -> [String] {
        MediaVariants.displayRefs(media).filter { SharedLocation.parse($0) == nil }
    }

    /// The shape of the page: its own for one, the median of several, as in the feed.
    static func aspect(_ all: [CGFloat]) -> CGFloat {
        let a = all.filter { $0.isFinite && $0 > 0 }.sorted()
        return a.isEmpty ? 4.0 / 3.0 : a[a.count / 2]
    }
    static func height(width: CGFloat, aspect: CGFloat, tallest: CGFloat) -> CGFloat {
        width > 0 && aspect > 0 ? min(tallest, width / aspect) : 300
    }

    private func aspect(of ref: String) -> CGFloat {
        if let s = stills[ref] { return s.size.width / max(1, s.size.height) }
        return PendingAttachment.isPending(ref) ? 4.0 / 3.0 : postSingleAspect(ref, in: media)
    }

    var body: some View {
        let refs = Self.shown(media)
        Group {
            if refs.count > 10 { rows(refs) } else if !refs.isEmpty { pages(refs) }
        }
        .frame(maxWidth: .infinity)
        .background(GeometryReader { g in
            Color.clear.onAppear { measured(g.size.width) }.onChange(of: g.size.width) { _, w in measured(w) }
        })
    }
    private func measured(_ w: CGFloat) { if w > 0 { width = w } }

    @ViewBuilder private func pages(_ refs: [String]) -> some View {
        let h = Self.height(width: width, aspect: Self.aspect(refs.map(aspect(of:))), tallest: tallest)
        Group {
            if refs.count == 1 { picture(refs[0], fill: false) } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 0) {
                        ForEach(Array(refs.enumerated()), id: \.offset) { i, ref in
                            picture(ref, fill: false).containerRelativeFrame(.horizontal).id(i)
                        }
                    }
                    .scrollTargetLayout()
                }
                .scrollTargetBehavior(.paging)
                .scrollPosition(id: $page)
                .scrollIndicators(.never)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: h)
        .overlay(alignment: .bottom) {
            VStack(spacing: 0) {
                if refs.count > 1 { PostCarouselDots(count: refs.count, currentPage: page ?? 0) }
                strip
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    private func rows(_ refs: [String]) -> some View {
        let h: CGFloat = 150
        return ScrollView(.horizontal, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(0..<2, id: \.self) { r in
                    HStack(spacing: 6) {
                        ForEach(refs.enumerated().filter { $0.offset % 2 == r }.map { $0.element }, id: \.self) { ref in
                            picture(ref, fill: true)
                                .frame(width: h * min(2.4, max(0.6, aspect(of: ref))), height: h)
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                        }
                    }
                }
            }
            .padding(.horizontal, 2)
        }
        .frame(height: 2 * h + 6)
        .overlay(alignment: .bottom) { strip }
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    /// `fill`: a tile of its own shape. Otherwise a page, where another shape stands on a blurred copy of itself.
    private func picture(_ ref: String, fill: Bool) -> some View {
        // `Color.clear` takes the space; the picture never gets to say how large the card is.
        Color.clear
            .overlay {
                if let still = stills[ref] {
                    if !fill { Image(platformImage: still).resizable().scaledToFill().blur(radius: 24, opaque: true).overlay(Color.black.opacity(0.15)) }
                    Image(platformImage: still).resizable().aspectRatio(contentMode: fill ? .fill : .fit)
                } else if PendingAttachment.isPending(ref) {
                    ZStack {
                        Rectangle().fill(Color(.tertiarySystemFill))
                        ProgressView()
                    }
                } else if MediaKind(ref: ref) == .file {
                    PostFileAttachmentPage(ref: ref)
                } else {
                    let still = MediaKind(ref: ref) == .video ? MediaVariants.poster(for: ref, in: media) ?? ref : ref
                    if !fill { BlurredMediaBackdrop(refs: MediaVariants.backdropSources(for: ref, in: media)) }
                    FeedImage(ref: still, maxDimension: fill ? 450 : 1200, contentMode: fill ? .fill : .fit) { Color.clear }
                }
            }
            .clipped()
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(PendingAttachment.isPending(ref) ? Text("Preparing attachment") : MediaKind(ref: ref) == .video ? Text("Video") : Text("Photo"))
    }

    /// How far it is, on the picture: the card stays the size of the post it becomes.
    @ViewBuilder private var strip: some View {
        if let progress {
            VStack(spacing: 6) {
                HStack(spacing: 8) {
                    if progress.fraction == nil { ProgressView().controlSize(.small).tint(.white) }
                    Text(progress.line).lineLimit(1).minimumScaleFactor(0.7)
                    Spacer(minLength: 0)
                    if let f = progress.fraction { Text(f, format: .percent.precision(.fractionLength(0))).monospacedDigit() }
                }
                .font(.footnote.weight(.semibold))
                if let f = progress.fraction { ProgressView(value: f).progressViewStyle(.linear).tint(.white) }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 14).padding(.bottom, 12).padding(.top, 28)
            .background(LinearGradient(colors: [.clear, .black.opacity(0.65)], startPoint: .top, endPoint: .bottom))
            .environment(\.colorScheme, .dark)
            .allowsHitTesting(false)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("outgoing.progress")
        }
    }
}
