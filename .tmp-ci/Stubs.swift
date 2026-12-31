import Foundation
typealias CFData = Data
typealias CFString = String
typealias CFDictionary = [String: Any]
typealias CFURL = URL
final class StubData { var d = Data(); var length: Int { d.count } }
struct CGImage { var width: Int; var height: Int }
final class CGImageSource {}
final class CGImageDestination {}
func CGImageSourceCreateWithData(_ d: CFData, _ o: CFDictionary?) -> CGImageSource? { nil }
func CGImageSourceCreateWithURL(_ d: CFURL, _ o: CFDictionary?) -> CGImageSource? { nil }
func CGImageSourceGetCount(_ s: CGImageSource) -> Int { 0 }
func CGImageSourceGetType(_ s: CGImageSource) -> CFString? { nil }
func CGImageSourceCopyProperties(_ s: CGImageSource, _ o: CFDictionary?) -> CFDictionary? { nil }
func CGImageSourceCopyPropertiesAtIndex(_ s: CGImageSource, _ i: Int, _ o: CFDictionary?) -> CFDictionary? { nil }
func CGImageSourceCreateThumbnailAtIndex(_ s: CGImageSource, _ i: Int, _ o: CFDictionary?) -> CGImage? { nil }
func CGImageDestinationCreateWithData(_ d: StubData, _ t: CFString, _ n: Int, _ o: CFDictionary?) -> CGImageDestination? { nil }
func CGImageDestinationSetProperties(_ d: CGImageDestination, _ p: CFDictionary?) {}
func CGImageDestinationAddImage(_ d: CGImageDestination, _ i: CGImage, _ p: CFDictionary?) {}
func CGImageDestinationFinalize(_ d: CGImageDestination) -> Bool { true }
let kCGImageSourceShouldCache = "", kCGImageSourceCreateThumbnailFromImageAlways = "a", kCGImageSourceCreateThumbnailWithTransform = "b", kCGImageSourceThumbnailMaxPixelSize = "c", kCGImageSourceShouldCacheImmediately = "d"
let kCGImagePropertyHEICSDictionary = "e", kCGImagePropertyHEICSLoopCount = "f", kCGImagePropertyPNGDictionary = "g", kCGImagePropertyAPNGLoopCount = "h", kCGImagePropertyHEICSUnclampedDelayTime = "i", kCGImagePropertyHEICSDelayTime = "j", kCGImagePropertyAPNGDelayTime = "k", kCGImagePropertyPixelWidth = "l", kCGImagePropertyPixelHeight = "m"
func autoreleasepool(_ f: () -> Void) { f() }
struct UTType { var identifier: String; init?(_ s: String) { identifier = s }
    static let gif = UTType("a")!, webP = UTType("b")!, png = UTType("c")!, image = UTType("d")!
    func conforms(to: UTType) -> Bool { true } }
final class NSItemProvider: @unchecked Sendable { var registeredTypeIdentifiers: [String] = []
    func loadDataRepresentation(forTypeIdentifier: String, completionHandler: @escaping @Sendable (Data?, Error?) -> Void) -> Progress { Progress(totalUnitCount: 1) } }
class PHAssetChangeRequest {}
final class PHAssetResourceCreationOptions { var uniformTypeIdentifier: String? }
enum PHAssetResourceType { case photo }
final class PHAssetCreationRequest: PHAssetChangeRequest { static func forAsset() -> PHAssetCreationRequest { .init() }
    func addResource(with: PHAssetResourceType, fileURL: URL, options: PHAssetResourceCreationOptions?) {} }
enum AnimatedImageFfi { case still, kept(data: Data), smaller(data: Data), tooLarge }
func animatedImagePrepare(bytes: Data, smaller: Bool, highQuality: Bool, most: UInt64) -> AnimatedImageFfi { .still }
struct EmojiImageInfoFfi: Sendable { var animated: Bool }
func emojiSniffImage(bytes: Data) -> EmojiImageInfoFfi? { nil }
struct CLLocationCoordinate2D {}
enum MediaKind { case image }
struct PlatformImage { init(cgImage: CGImage) {}; init?(data: Data) {} }
enum PlusTier { static let highQualityImageMaxDimension: CGFloat = 1, highQualityImageQuality: CGFloat = 1; static func highQualityAllowed(entitled: Bool) -> Bool { true } }
enum PlusStore { static let entitledSnapshot = true }
enum PreviewCodec { static let maxBytes = 1; static func encode(_ c: CGImage) -> Data? { nil } }
enum MediaOptimizationTarget { static let requiredShrinkFactor = 0.9, imageMaxDimension: CGFloat = 1, imageQuality: CGFloat = 1, minimumInterestingBytes: Int64 = 1, dimensionSlack: CGFloat = 1, imageBytesPerPixelCeiling = 1.0
    static func shortType(_ s: String) -> String { s }
    struct Shape { var bytes: Int64, maxDimension: Int, codec: String, bitrate: Int, seconds: Double, aboveTargetReason: String? } }
let kCGImagePropertyOrientation = "n"
@MainActor final class CircleSettingsStore { static let shared = CircleSettingsStore(); func autoOptimize(_ s: String) -> Bool { true } }
@MainActor final class FeedStore { static let shared = FeedStore(); var activeCircleId = ""; static var qaLastGif: [String: Any] = [:] }
extension MediaStore {
    static let shared = MediaStore()
    func adopt(_ p: PreparedImage) -> String { p.ref }
    func addImage(_ i: PlatformImage) -> String { "" }
    func addAnimatedImage(data: Data) async -> String? { nil }
    nonisolated static func contentRef(_ k: MediaKind, _ d: Data) -> String { "" }
    nonisolated static func encodeJPEG(_ c: CGImage, quality: CGFloat) -> Data? { nil }
    nonisolated static func encodeThumbCompanion(fromJPEG: Data) -> Data? { nil }
    nonisolated static func gpsCoordinate(fromProperties: [CFString: Any]?) -> CLLocationCoordinate2D? { nil }
}
