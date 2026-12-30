import Foundation

/// The encoder's output targets, split from `VideoEncoder` (AVAssetWriter + the app's image shims) so
/// `MediaOptimizationTarget` — which measures files against them — stays dependency-free and testable.
enum VideoEncoderTargets {
    /// 1080p H.264, SDR. With the audio below this is 2.53 Mbps overall: the longest clip allowed
    /// (15 minutes) comes to about 285 MB, under the 300 MB the owner set as the most a video may
    /// cost a circle, and a few seconds comes to a megabyte or two. It was 4.5 Mbps (520 MB for
    /// the same clip) until 2.2.2.
    static let videoBitrate = 2_400_000
    /// What a finished video may measure overall, audio and container included: bytes × 8 ÷
    /// seconds. 2.65 Mbps is 298 MB for fifteen minutes. `VideoEncoder.encode` encodes again until
    /// its output is under this.
    static let overallCeiling = 2_650_000
    /// VideoToolbox `DataRateLimits` (`[bytes, seconds]`) for an encode aiming at `bitrate`: at
    /// most 10% over it in any three seconds.
    static func dataRateLimits(for bitrate: Int) -> [Int] { [bitrate / 8 * 3 * 11 / 10, 3] }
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

    // MARK: - Finding the bitrate on a sample

    /// Clips shorter than this are simply encoded: a sample would be most of the clip.
    static let sampleFromSeconds = 16.0
    static let sampleLength = 2.0
    /// Where to look: short stretches across the clip. An encoder misses its aim on busy footage by as much as four
    /// times, and finding that out on the WHOLE clip meant encoding all of it up to four times.
    static func sampleStarts(seconds: Double) -> [Double] {
        guard seconds >= sampleFromSeconds else { return [] }
        return [0.12, 0.5, 0.85].map { ($0 * seconds * 10).rounded() / 10 }
    }

    /// One way to encode: how many bits, how large a picture.
    struct Aim: Equatable, Sendable {
        var bitrate: Int
        var maxDimension: Double
        /// Encodes that went into it; the last step down gives up resolution.
        var step = 0

        /// It came out at `got` overall and that is too much: aim lower by as much as it missed, with a little to
        /// spare. A clip that busy needs a smaller picture more than it needs coarser blocks.
        func lowered(got: Int) -> Aim {
            guard got > 0 else { return self }
            let next = max(300_000, Int(Double(bitrate) * Double(VideoEncoderTargets.videoBitrate) / Double(got) * 0.9))
            let smaller = step + 1 >= 3 || got > VideoEncoderTargets.overallCeiling * 2
            return Aim(bitrate: next, maxDimension: smaller ? min(maxDimension, 1280) : maxDimension, step: step + 1)
        }
    }
    static let maxSteps = 3

    /// What a video-only sample may measure for the whole file to stay under `overallCeiling`: room for the sound,
    /// and for the stretches that were not looked at.
    static let sampleCeiling = overallCeiling - audioBitrate
}
