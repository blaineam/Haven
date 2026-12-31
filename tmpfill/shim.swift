// Stand-ins for the few SwiftUI, Combine and Haven names the backdrop uses, with Apple's signatures: a type check, not a run.
import Foundation
typealias CGFloat = Foundation.CGFloat
class PlatformImage { var size: CGSize = .zero }
@MainActor @preconcurrency protocol View { associatedtype Body: View; @ViewBuilder @MainActor @preconcurrency var body: Body { get } }
extension Never: View { var body: Never { fatalError() } }
protocol Leaf: View where Body == Never {}
extension Leaf { var body: Never { fatalError() } }
@resultBuilder struct ViewBuilder {
  static func buildExpression<C: View>(_ c: C) -> C { c }
  static func buildBlock() -> EmptyView { EmptyView() }
  static func buildBlock<C: View>(_ c: C) -> C { c }
  static func buildBlock<each C: View>(_ c: repeat each C) -> TupleView<(repeat each C)> { TupleView((repeat each c)) }
  static func buildIf<C: View>(_ c: C?) -> C? { c }
}
struct EmptyView: Leaf {}
struct TupleView<T>: Leaf { init(_ t: T) {} }
extension Optional: View where Wrapped: View { var body: Never { fatalError() } }
struct Mod<C: View>: Leaf {}
struct ZStack<C: View>: Leaf { init(@ViewBuilder content: () -> C) {} }
struct GeometryProxy { var size: CGSize = .zero }
struct GeometryReader<C: View>: Leaf { init(@ViewBuilder content: @escaping (GeometryProxy) -> C) {} }
struct NSUIColor { static var secondarySystemFill: NSUIColor { .init() } }
struct Color: Leaf { init(_ c: NSUIColor) {}; private init() {}; static var clear: Color { Color() } }
struct Rectangle: Leaf { func fill<S>(_ s: S) -> some View { Mod<EmptyView>() } }
struct Image: Leaf { init(platformImage: PlatformImage) {}; func resizable() -> Image { self } }
extension View {
  func frame(width: CGFloat? = nil, height: CGFloat? = nil) -> some View { Mod<Self>() }
  func position(x: CGFloat = 0, y: CGFloat = 0) -> some View { Mod<Self>() }
  func blur(radius: CGFloat, opaque: Bool = false) -> some View { Mod<Self>() }
  func clipped(antialiased: Bool = false) -> some View { Mod<Self>() }
  func drawingGroup(opaque: Bool = false) -> some View { Mod<Self>() }
  func allowsHitTesting(_ e: Bool) -> some View { Mod<Self>() }
  func onReceive<P: Publisher>(_ p: P, perform action: @escaping (P.Output) -> Void) -> some View where P.Failure == Never { Mod<Self>() }
  func task<T: Equatable>(id value: T, priority: TaskPriority = .userInitiated, @_inheritActorContext _ action: @escaping @Sendable () async -> Void) -> some View { Mod<Self>() }
  func background<V: View>(@ViewBuilder content: () -> V) -> some View { Mod<Self>() }
}
protocol Publisher { associatedtype Output; associatedtype Failure: Error }
@propertyWrapper struct State<V> {
  final class Box { var v: V; init(_ v: V) { self.v = v } }
  let b: Box; init(wrappedValue: V) { b = Box(wrappedValue) }
  var wrappedValue: V { get { b.v } nonmutating set { b.v = newValue } }
}
extension State where V: ExpressibleByNilLiteral { init() { self.init(wrappedValue: nil) } }
@propertyWrapper struct Published<V> { struct P: Publisher { typealias Output = V; typealias Failure = Never }
  var wrappedValue: V; init(wrappedValue: V) { self.wrappedValue = wrappedValue }; var projectedValue: P { get { P() } set {} } }
@MainActor final class MediaArrivals { static let shared = MediaArrivals(); @Published private(set) var generation: UInt64 = 0; private(set) var lastBatch: Set<String> = [] }
@MainActor final class MediaStore { static let shared = MediaStore()
  func thumbnailAsync(_ ref: String, maxDimension: CGFloat) async -> PlatformImage? { nil }
  func cachedThumbnail(_ ref: String, maxDimension: CGFloat) -> PlatformImage? { nil } }
struct Use: View { let item: [String]; let early: Bool
  func blurredBackdrop(_ ref: String) -> some View { BlurredMediaBackdrop(refs: MediaVariants.backdropSources(for: ref, in: item)) }
  var body: some View { Color.clear.background { blurredBackdrop("vid_a"); if early { Color.clear } }
    BlurredMediaBackdrop(refs: ["a"], load: { _ in PlatformImage() }) } }
