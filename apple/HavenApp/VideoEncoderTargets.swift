import Foundation

/// The encoder's output targets, split from `VideoEncoder` (AVAssetWriter + the app's image shims) so
/// `MediaOptimizationTarget` — which measures files against them — stays dependency-free and testable.
enum VideoEncoderTargets {
    // MARK: - Two looks

    /// What a video is made for. `standard` is what everyone sends: decent and small, 30 frames a second. `high` is the
    /// choice Haven Plus offers for a post: 60 frames a second where the camera had them, and a finer picture.
    enum Look: Sendable, CaseIterable { case standard, high }

    // MARK: - How large a video may be

    /// The most a finished video may measure overall, audio and container included: bytes × 8 ÷ seconds. It depends on
    /// the LENGTH: what matters is what a clip weighs. One rate for all (2.4 Mbps) gave ten seconds of a thousand
    /// little lights as few bits as fifteen minutes of someone talking, which is where the blocks came from.
    ///
    /// It is a LIMIT for clips with a lot going on, not what a clip gets: ordinary ones come out far below it (`quality`).
    /// The owner's figures (Dec 30, 2026): standard, five minutes under 200 MB and fifteen under 300, with ordinary
    /// footage near 200 for fifteen; high quality, under 8 Mbps so it plays on an ordinary connection, and fifteen
    /// minutes 400 MB.
    static func ceiling(seconds: Double, look: Look = .standard) -> Int {
        let l = limits(look)
        guard seconds.isFinite, seconds > 0 else { return l.long }
        return Int(min(Double(l.short), max(Double(l.long), Double(l.share) * 8 / seconds)))
    }
    /// `short`: any clip up to where it weighs `share`. Then what keeps it at that, never less than `long`.
    static func limits(_ look: Look) -> (short: Int, long: Int, share: Int) {
        switch look {
        case .standard: return (5_200_000, 2_650_000, 195_000_000)
        case .high: return (7_000_000, 3_450_000, 388_000_000)
        }
    }

    /// The same for one file: a clip that is lean already (a screen recording, something sent before) is not blown up.
    static func ceiling(seconds: Double, sourceBytes: Int, look: Look = .standard) -> Int {
        let most = ceiling(seconds: seconds, look: look)
        guard seconds.isFinite, seconds > 0, sourceBytes > 0 else { return most }
        return min(most, max(600_000, Int(Double(sourceBytes) * 8 / seconds * 1.25)))
    }

    // MARK: - How good it should look

    /// VideoToolbox's constant quality, 0…1. The encoder spends what the scene takes, so a calm clip is small and a busy
    /// one gets what it needs for the same look. A clip that would need more than its ceiling is encoded at a rate
    /// instead (`Aim.within`). Measured (Dec 30, 2026): it is one quantizer for the whole clip, 34 for standard and 31 for
    /// high. Standard takes 1.3 to 2.4 Mbps for ordinary scenes and 5 for a night walk through thousands of lights.
    static func quality(_ look: Look) -> Double { look == .high ? 0.55 : 0.47 }

    /// VideoToolbox `DataRateLimits` (`[bytes, seconds]`) for an encode aiming at `bitrate`: half as much again in any
    /// one second. The old limit (10% over in three seconds) allowed no burst, and made the encoder end a fifth UNDER
    /// what it was asked for.
    static func dataRateLimits(for bitrate: Int) -> [Int] { [bitrate / 8 * 3 / 2, 1] }
    /// Transparent for speech, and usually far leaner than the camera's original track.
    static let audioBitrate = 128_000
    /// Target for audio-only files. Speech-friendly and a fraction of an uncompressed source.
    static let standaloneAudioBitrate = 96_000

    // MARK: - Frame rate

    /// Standard: 30. A camera set to 60 or 120 fps leaves each frame a half or a quarter of the bits. High: 60.
    static func maxFrameRate(_ look: Look) -> Int { look == .high ? 60 : 30 }
    /// Only a source clearly above it: 29.97 and 30.02 are both "30" and keep their own frame times.
    static func capsFrameRate(_ nominal: Float, at most: Int) -> Bool { nominal.isFinite && nominal > Float(most) * 1.1 }

    // MARK: - Finding out on a sample

    /// Clips shorter than this are simply encoded: a sample would be most of the clip.
    static let sampleFromSeconds = 16.0
    static let sampleLength = 2.0
    /// Where to look: short stretches across the clip, to know what it takes without encoding all of it twice.
    static func sampleStarts(seconds: Double) -> [Double] {
        guard seconds >= sampleFromSeconds else { return [] }
        return [0.12, 0.5, 0.85].map { ($0 * seconds * 10).rounded() / 10 }
    }

    /// One way to encode: at our quality (`bitrate` nil) or at a rate, how large a picture, and how many frames.
    struct Aim: Equatable, Sendable {
        var bitrate: Int?
        var maxDimension: Double
        var frameRate = 30

        /// Where every clip starts: at our quality, the full picture.
        static func first(_ look: Look, maxDimension: Double) -> Aim {
            Aim(bitrate: nil, maxDimension: maxDimension, frameRate: VideoEncoderTargets.maxFrameRate(look))
        }

        /// At our quality the picture takes `needs` bits a second. More than the clip may have: a rate that fits, and
        /// when it is about twice that, a smaller picture too. Too few bits for the pixels is what makes blocks. Up to
        /// there the full picture looks better at the same rate (measured), so it keeps its size.
        ///
        /// Sixty frames take more than thirty for the same look, so a LONG high quality clip, whose ceiling is low, keeps
        /// them only while the picture doesn't pay for it.
        ///
        /// The high look asks for about half as much again as standard to begin with, so it may be that much further over
        /// before a smaller picture looks better: a paid video must never be the softer one.
        static func within(_ ceiling: Int, needs: Int, maxDimension: Double, frameRate: Int = 30, look: Look = .standard) -> Aim {
            let room = VideoEncoderTargets.videoRoom(ceiling)
            guard needs > room else { return Aim(bitrate: nil, maxDimension: maxDimension, frameRate: frameRate) }
            var over = Double(needs) / Double(room), rate = frameRate
            if frameRate > 30, over > 1.3, ceiling < VideoEncoderTargets.limits(.standard).short { rate = 30; over /= 1.6 }
            if look == .high { over /= 1.45 }
            return Aim(bitrate: room, maxDimension: over > 4 ? min(maxDimension, 1280) : over > 1.8 ? min(maxDimension, 1600) : maxDimension,
                       frameRate: rate)
        }

        /// It came out at `got` overall and that is over `ceiling`.
        func lowered(got: Int, ceiling: Int, look: Look = .standard) -> Aim {
            guard let bitrate, got > 0 else { return .within(ceiling, needs: max(got, ceiling), maxDimension: maxDimension, frameRate: frameRate, look: look) }
            // Asking an encoder for less is not always answered with less: give it a smaller picture as well.
            return Aim(bitrate: max(300_000, Int(Double(bitrate) * Double(ceiling) / Double(got) * 0.95)),
                       maxDimension: maxDimension > 1600 ? 1600 : min(maxDimension, 1280), frameRate: frameRate)
        }
    }
    /// What the picture may use of `ceiling`: room for the sound, the container and an encoder that runs a little over.
    static func videoRoom(_ ceiling: Int) -> Int { max(300_000, Int(Double(ceiling - audioBitrate) / 1.04)) }
    /// Encodes one clip may take: at our quality, at a rate, and once more for an encoder that didn't keep to it.
    static let maxPasses = 3
}
