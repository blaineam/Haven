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

    /// The PROMISE: no video Haven makes is ever larger than this, whatever encoded it. `ceiling` is what an encode aims to
    /// stay under; this is that with a little to spare (and a few hundred KB, which matter only for clips of a second or
    /// two). Larger is a failure, never a result: an encode that failed used to be
    /// followed by a system export nobody measured (Dec 30, 2026).
    static func mostBytes(seconds: Double, look: Look = .standard) -> Int {
        guard seconds.isFinite, seconds > 0 else { return 8_000_000 }      // of unknown length: a few megabytes at most
        return Int(Double(ceiling(seconds: seconds, look: look)) * seconds / 8 * 1.08) + 300_000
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
        /// Sixty frames take about 1.6 times what thirty take for the same look, so high quality keeps them only while the
        /// picture doesn't pay for it. A PAID VIDEO MUST NEVER BE THE SOFTER ONE: beyond `over` 1.45 every frame would
        /// have fewer bits than standard gives it, and in short busy clips it did (Dec 30, 2026).
        ///
        /// The high look asks for about half as much again as standard to begin with, so it may be that much further over
        /// before a smaller picture looks better.
        static func within(_ ceiling: Int, needs: Int, maxDimension: Double, frameRate: Int = 30, look: Look = .standard) -> Aim {
            let room = VideoEncoderTargets.videoRoom(ceiling)
            guard needs > room else { return Aim(bitrate: nil, maxDimension: maxDimension, frameRate: frameRate) }
            var over = Double(needs) / Double(room), rate = frameRate
            if frameRate > 30, over > 1.3 { rate = 30; over /= 1.6 }
            if look == .high { over /= 1.45 }
            return Aim(bitrate: room, maxDimension: over > 4 ? min(maxDimension, 1280) : over > 1.8 ? min(maxDimension, 1600) : maxDimension,
                       frameRate: rate)
        }

        /// It came out at `got` overall and that is over `ceiling`.
        func lowered(got: Int, ceiling: Int, look: Look = .standard) -> Aim {
            guard let bitrate, got > 0 else { return .within(ceiling, needs: max(got, ceiling), maxDimension: maxDimension, frameRate: frameRate, look: look) }
            // Asking an encoder for less is not always answered with less: give it a smaller picture as well.
            return Aim(bitrate: max(300_000, Int(Double(bitrate) * Double(ceiling) / Double(got) * 0.95)),
                       maxDimension: smallerPicture, frameRate: frameRate)
        }
        private var smallerPicture: Double { [1600, 1280, 960, 640].first { $0 < maxDimension } ?? maxDimension }

        /// A rate from the start, for a device whose encoder took the quality setting and did not keep to it: near what
        /// ordinary scenes take at our quality.
        static func steady(_ look: Look, ceiling: Int, maxDimension: Double) -> Aim {
            Aim(bitrate: min(videoRoom(ceiling), look == .high ? 6_400_000 : 3_200_000), maxDimension: maxDimension,
                frameRate: VideoEncoderTargets.maxFrameRate(look))
        }

        /// It could not be encoded at all this way: at a rate, which every encoder can do, then a smaller picture as well.
        func easier(_ look: Look, ceiling: Int) -> Aim {
            guard bitrate != nil else {
                var a = Aim.steady(look, ceiling: ceiling, maxDimension: maxDimension)
                a.frameRate = frameRate
                return a
            }
            var a = self
            a.maxDimension = min(maxDimension, 1280)
            return a
        }

        /// For the log: "quality 1920@30", "4.8 Mbps 1600@30".
        var said: String { (bitrate.map { String(format: "%.1f Mbps", Double($0) / 1e6) } ?? "quality") + " \(Int(maxDimension))@\(frameRate)" }
    }

    /// At our quality no scene takes this much. An encoder that does isn't acting on the setting.
    static func implausible(_ rate: Int, look: Look) -> Bool { rate > (look == .high ? 60_000_000 : 40_000_000) }
    /// What the picture may use of `ceiling`: room for the sound, the container and an encoder that runs a little over.
    static func videoRoom(_ ceiling: Int) -> Int { max(300_000, Int(Double(ceiling - audioBitrate) / 1.04)) }
    /// Encodes one clip may take: at our quality, at a rate, and then smaller pictures for an encoder that doesn't keep to it.
    static let maxPasses = 6
    /// From here on a file that keeps the promise is good enough, though it missed what it aimed for.
    static let settleFrom = 3
}

/// Encoding one clip until it fits. Free of AVFoundation, so that every way it can go wrong is tested.
enum VideoLadder {
    /// What one encode gave. `seconds`: of the source, or of the result where the source doesn't say.
    struct Go<T> { var made: T; var bytes: Int; var seconds: Double }
    /// Encodes in a row that may give nothing. The next one goes another way each time.
    static let maxFailures = 3

    /// The smallest file made, which keeps the promise (`VideoEncoderTargets.mostBytes`), or nil. NEVER a larger one.
    ///
    /// `direct`: begin without the graphics chip. `encode`: one go, `drop`: a result that isn't used, `stopped`: Haven
    /// left the screen, so failing says nothing.
    static func run<T>(first: VideoEncoderTargets.Aim, look: VideoEncoderTargets.Look, sourceBytes: Int, direct startDirect: Bool = false,
                       stopped: () async -> Bool = { false }, drop: (T) -> Void,
                       encode: (_ aim: VideoEncoderTargets.Aim, _ direct: Bool, _ pass: Int) async -> Go<T>?) async -> Go<T>? {
        typealias Targets = VideoEncoderTargets
        var aim = first, direct = startDirect, failures = 0, seconds = 0.0
        var best: Go<T>?
        for pass in 1...Targets.maxPasses {
            guard let got = await encode(aim, direct, pass), got.bytes > 0 else {
                failures += 1
                if failures >= maxFailures { break }
                if await stopped() { break }
                aim = aim.easier(look, ceiling: Targets.ceiling(seconds: seconds, sourceBytes: sourceBytes, look: look))
                direct.toggle()
                continue
            }
            if got.seconds.isFinite, got.seconds > 0 { seconds = got.seconds }
            if let old = best, old.bytes <= got.bytes { drop(got.made) } else { if let old = best { drop(old.made) }; best = got }
            let most = Targets.mostBytes(seconds: seconds, look: look), ceiling = Targets.ceiling(seconds: seconds, sourceBytes: sourceBytes, look: look)
            // Of unknown length: only a small file is surely right, and "far over" is all that can be said of another.
            let rate = seconds > 0 ? Int(Double(got.bytes) * 8 / seconds) : (got.bytes <= most ? 0 : ceiling * 4)
            if rate <= ceiling { break }
            if pass >= Targets.settleFrom, let best, best.bytes <= most { break }
            aim = aim.lowered(got: rate, ceiling: ceiling, look: look)
        }
        guard let best else { return nil }
        guard best.bytes <= Targets.mostBytes(seconds: seconds, look: look) else { drop(best.made); return nil }
        return best
    }
}
