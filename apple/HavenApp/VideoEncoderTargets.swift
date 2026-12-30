import Foundation

/// The encoder's output targets, split from `VideoEncoder` (AVAssetWriter + the app's image shims) so
/// `MediaOptimizationTarget` — which measures files against them — stays dependency-free and testable.
enum VideoEncoderTargets {
    // MARK: - How large a video may be

    /// The most a finished video may measure overall, audio and container included: bytes × 8 ÷ seconds. It depends on
    /// the LENGTH: what matters is what a clip weighs. One rate for all (2.4 Mbps) gave ten seconds of a thousand
    /// little lights as few bits as fifteen minutes of someone talking, which is where the blocks came from.
    ///
    /// Up to five minutes at `shortRate`: 195 MB for five minutes, under the 200 MB the owner set for them (Dec 30, 2026),
    /// and below what an ordinary connection carries, so a video can play while it loads. A longer clip gets what keeps
    /// it at `share`, but never less than `longRate`: 298 MB for the longest allowed (15 minutes), under the 300 MB set for that.
    static func ceiling(seconds: Double) -> Int {
        guard seconds.isFinite, seconds > 0 else { return longRate }
        return Int(min(Double(shortRate), max(Double(longRate), Double(share) * 8 / seconds)))
    }
    static let shortRate = 5_200_000
    static let longRate = 2_650_000
    static let share = 195_000_000

    /// The same for one file: a clip that is lean already (a screen recording, something sent before) is not blown up.
    static func ceiling(seconds: Double, sourceBytes: Int) -> Int {
        let most = ceiling(seconds: seconds)
        guard seconds.isFinite, seconds > 0, sourceBytes > 0 else { return most }
        return min(most, max(600_000, Int(Double(sourceBytes) * 8 / seconds * 1.25)))
    }

    // MARK: - How good it should look

    /// VideoToolbox's constant quality, 0…1. The encoder spends what the scene takes: measured on Apple's hardware
    /// encoder at 1080p30, about 3 Mbps for a calm street and 7 for a walk through thousands of lights at night, for the
    /// same look. A clip that would need more than its ceiling is encoded at a rate instead (`Aim.within`).
    static let quality = 0.55

    /// VideoToolbox `DataRateLimits` (`[bytes, seconds]`) for an encode aiming at `bitrate`: half as much again in any
    /// one second. The old limit (10% over in three seconds) allowed no burst, and made the encoder end a fifth UNDER
    /// what it was asked for.
    static func dataRateLimits(for bitrate: Int) -> [Int] { [bitrate / 8 * 3 / 2, 1] }
    /// Transparent for speech, and usually far leaner than the camera's original track.
    static let audioBitrate = 128_000
    /// Target for audio-only files. Speech-friendly and a fraction of an uncompressed source.
    static let standaloneAudioBitrate = 96_000

    // MARK: - Frame rate

    /// What a phone screen needs. A camera set to 60 fps doubles the frames to decode, scale and encode, and
    /// halves the bits each one gets, for something nobody sees in a feed.
    static let maxFrameRate = 30
    /// Only a source clearly above it: 29.97 and 30.02 are both "30" and keep their own frame times.
    static func capsFrameRate(_ nominal: Float) -> Bool { nominal.isFinite && nominal > Float(maxFrameRate) * 1.1 }

    // MARK: - Finding out on a sample

    /// Clips shorter than this are simply encoded: a sample would be most of the clip.
    static let sampleFromSeconds = 16.0
    static let sampleLength = 2.0
    /// Where to look: short stretches across the clip, to know what it takes without encoding all of it twice.
    static func sampleStarts(seconds: Double) -> [Double] {
        guard seconds >= sampleFromSeconds else { return [] }
        return [0.12, 0.5, 0.85].map { ($0 * seconds * 10).rounded() / 10 }
    }

    /// One way to encode: at our quality (`bitrate` nil) or at a rate, and how large a picture.
    struct Aim: Equatable, Sendable {
        var bitrate: Int?
        var maxDimension: Double

        /// At our quality the picture takes `needs` bits a second. More than the clip may have: a rate that fits, and
        /// when it is about twice that, a smaller picture too. Too few bits for the pixels is what makes blocks. Up to
        /// there the full picture looks better at the same rate (measured), so it keeps its size.
        static func within(_ ceiling: Int, needs: Int, maxDimension: Double) -> Aim {
            let room = VideoEncoderTargets.videoRoom(ceiling)
            guard needs > room else { return Aim(bitrate: nil, maxDimension: maxDimension) }
            let over = Double(needs) / Double(room)
            return Aim(bitrate: room, maxDimension: over > 4 ? min(maxDimension, 1280) : over > 1.8 ? min(maxDimension, 1600) : maxDimension)
        }

        /// It came out at `got` overall and that is over `ceiling`.
        func lowered(got: Int, ceiling: Int) -> Aim {
            guard let bitrate, got > 0 else { return .within(ceiling, needs: max(got, ceiling), maxDimension: maxDimension) }
            // Asking an encoder for less is not always answered with less: give it a smaller picture as well.
            return Aim(bitrate: max(300_000, Int(Double(bitrate) * Double(ceiling) / Double(got) * 0.95)), maxDimension: maxDimension > 1600 ? 1600 : min(maxDimension, 1280))
        }
    }
    /// What the picture may use of `ceiling`: room for the sound, the container and an encoder that runs a little over.
    static func videoRoom(_ ceiling: Int) -> Int { max(300_000, Int(Double(ceiling - audioBitrate) / 1.04)) }
    /// Encodes one clip may take: at our quality, at a rate, and once more for an encoder that didn't keep to it.
    static let maxPasses = 3
}
