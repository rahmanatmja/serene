import CoreImage
import UniformTypeIdentifiers

/// Opens Apple ProRAW / DNG files with the highlight headroom kept (values above 1.0 survive),
/// so Exposure and Highlights in the editor can bring back blown skies.
enum RawDecoder {
    static func isRaw(_ url: URL) -> Bool {
        if let t = UTType(filenameExtension: url.pathExtension), t.conforms(to: .rawImage) { return true }
        return url.pathExtension.lowercased() == "dng"
    }

    static func decode(url: URL) -> CIImage? {
        guard let f = CIRAWFilter(imageURL: url) else { return nil }
        return configure(f)
    }

    static func decode(data: Data) -> CIImage? {
        guard let f = CIRAWFilter(imageData: data, identifierHint: nil) else { return nil }
        return configure(f)
    }

    private static func configure(_ f: CIRAWFilter) -> CIImage? {
        f.extendedDynamicRangeAmount = 1     // keep highlight detail above 1.0
        f.isGamutMappingEnabled = true
        f.orientation = .up                  // callers apply the file orientation themselves
        return f.outputImage
    }
}
