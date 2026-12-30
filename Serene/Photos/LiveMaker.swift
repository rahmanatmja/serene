import AVFoundation
import CoreMedia
import ImageIO
import UniformTypeIdentifiers

/// Makes the two halves of a Live Photo out of a film: a still and a movie that carry the same identifier.
enum LiveMaker {
    enum Problem: Error { case failed }

    static func photo(_ image: CGImage, id: String? = nil) -> Data? {
        let data = NSMutableData()
        guard let d = CGImageDestinationCreateWithData(data, UTType.heic.identifier as CFString, 1, nil) else { return nil }
        var props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.92]
        if let id { props[kCGImagePropertyMakerAppleDictionary] = ["17": id] }
        CGImageDestinationAddImage(d, image, props as CFDictionary)
        return CGImageDestinationFinalize(d) ? data as Data : nil
    }

    /// Copies picture and sound as they are and adds the identifier and the moment of the still.
    static func movie(from url: URL, to out: URL, still: CMTime, id: String) async throws {
        let asset = AVURLAsset(url: url)
        let reader = try AVAssetReader(asset: asset), writer = try AVAssetWriter(outputURL: out, fileType: .mov)
        let name = AVMutableMetadataItem()
        name.identifier = AVMetadataIdentifier("mdta/com.apple.quicktime.content.identifier")
        name.dataType = kCMMetadataBaseDataType_UTF8 as String
        name.value = id as NSString
        writer.metadata = [name]

        var pairs: [(AVAssetReaderTrackOutput, AVAssetWriterInput)] = []
        for type in [AVMediaType.video, .audio] {
            for t in try await asset.loadTracks(withMediaType: type) {
                let from = AVAssetReaderTrackOutput(track: t, outputSettings: nil)
                from.alwaysCopiesSampleData = false
                let to = AVAssetWriterInput(mediaType: type, outputSettings: nil, sourceFormatHint: try await t.load(.formatDescriptions).first)
                to.expectsMediaDataInRealTime = false
                if type == .video { to.transform = try await t.load(.preferredTransform) }
                guard reader.canAdd(from), writer.canAdd(to) else { continue }
                reader.add(from)
                writer.add(to)
                pairs.append((from, to))
            }
        }
        let spec: [String: Any] = [
            kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier as String: "mdta/com.apple.quicktime.still-image-time",
            kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType as String: kCMMetadataBaseDataType_SInt8 as String,
        ]
        var format: CMFormatDescription?
        CMMetadataFormatDescriptionCreateWithMetadataSpecifications(allocator: kCFAllocatorDefault, metadataType: kCMMetadataFormatType_Boxed,
                                                                    metadataSpecifications: [spec] as CFArray, formatDescriptionOut: &format)
        let marks = AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: format)
        let adaptor = AVAssetWriterInputMetadataAdaptor(assetWriterInput: marks)
        guard !pairs.isEmpty, writer.canAdd(marks) else { throw Problem.failed }
        writer.add(marks)

        guard reader.startReading(), writer.startWriting() else { throw writer.error ?? reader.error ?? Problem.failed }
        writer.startSession(atSourceTime: .zero)
        let mark = AVMutableMetadataItem()
        mark.identifier = AVMetadataIdentifier("mdta/com.apple.quicktime.still-image-time")
        mark.dataType = kCMMetadataBaseDataType_SInt8 as String
        mark.value = 0 as NSNumber
        adaptor.append(AVTimedMetadataGroup(items: [mark], timeRange: CMTimeRange(start: still, duration: CMTime(value: 1, timescale: 600))))
        marks.markAsFinished()

        let group = DispatchGroup()
        for (i, (from, to)) in pairs.enumerated() {
            group.enter()
            to.requestMediaDataWhenReady(on: DispatchQueue(label: "serene.live.\(i)")) {
                while to.isReadyForMoreMediaData {
                    guard let s = from.copyNextSampleBuffer(), to.append(s) else {
                        to.markAsFinished()
                        group.leave()
                        return
                    }
                }
            }
        }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            group.notify(queue: .global()) { c.resume() }
        }
        await writer.finishWriting()
        guard writer.status == .completed, reader.status != .failed else { throw writer.error ?? reader.error ?? Problem.failed }
    }
}
