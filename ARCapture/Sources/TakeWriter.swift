import Foundation
import AVFoundation
import CoreMedia

/// 4K HEVC video straight from ARKit's captured frames (unstabilised, sensor orientation), with the
/// ARFrame timestamp as the presentation time so video frames line up 1:1 with frames.jsonl.
final class TakeWriter {
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private(set) var started = false
    private(set) var firstTime: Double = 0
    private(set) var written = 0
    private(set) var dropped = 0

    init(url: URL, width: Int, height: Int, bitrate: Int = 80_000_000) throws {
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let compression: [String: Any] = [
            AVVideoAverageBitRateKey: bitrate,
            AVVideoExpectedSourceFrameRateKey: 30,
        ]
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: compression,
        ]
        input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = true
        // Display rotation only: pixels stay in sensor (landscape) orientation to match the intrinsics.
        input.transform = CGAffineTransform(rotationAngle: .pi / 2)
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        if writer.canAdd(input) { writer.add(input) }
    }

    /// Returns true if the frame was written.
    func append(_ pb: CVPixelBuffer, time: Double) -> Bool {
        let t = CMTime(seconds: time, preferredTimescale: 1_000_000)
        if !started {
            guard writer.startWriting() else { dropped += 1; return false }
            writer.startSession(atSourceTime: t)
            started = true
            firstTime = time
        }
        guard writer.status == .writing, input.isReadyForMoreMediaData else { dropped += 1; return false }
        if adaptor.append(pb, withPresentationTime: t) {
            written += 1
            return true
        }
        dropped += 1
        return false
    }

    var errorText: String? { writer.error?.localizedDescription }

    func finish(_ done: @escaping () -> Void) {
        guard started else { writer.cancelWriting(); done(); return }
        input.markAsFinished()
        writer.finishWriting { done() }
    }
}
