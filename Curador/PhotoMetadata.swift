import ImageIO
import Photos

/// Informações técnicas de uma foto: arquivo, câmera, ajustes do disparo e local.
struct PhotoMetadata {
    var fileName: String?
    var format: String?
    var fileSize: Int64?
    var pixelWidth = 0
    var pixelHeight = 0
    var date: Date?
    var camera: String?
    var lens: String?
    var focalLength: Double?
    var focalLength35mm: Double?
    var aperture: Double?
    var exposureTime: Double?
    var iso: Int?
    var latitude: Double?
    var longitude: Double?
    var isFavorite = false

    /// O que o Fotos sabe sem abrir o arquivo.
    init(asset: PHAsset) {
        pixelWidth = asset.pixelWidth
        pixelHeight = asset.pixelHeight
        date = asset.creationDate
        latitude = asset.location?.coordinate.latitude
        longitude = asset.location?.coordinate.longitude
        isFavorite = asset.isFavorite
        let resources = PHAssetResource.assetResources(for: asset)
        let original = resources.first { $0.type == .photo } ?? resources.first
        fileName = original?.originalFilename
        if let name = fileName, let dot = name.lastIndex(of: ".") {
            format = name[name.index(after: dot)...].uppercased()
        }
    }

    /// Completa com os dados gravados pela câmera no arquivo (EXIF).
    mutating func readFile(at url: URL) {
        fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map(Int64.init)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return }
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]

        let make = (tiff[kCGImagePropertyTIFFMake] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
        let model = (tiff[kCGImagePropertyTIFFModel] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
        // Muitos modelos já trazem a marca no nome ("iPhone 15 Pro" não precisa de "Apple" na frente).
        let name = model.lowercased().hasPrefix(make.lowercased()) || make == "Apple" ? model : "\(make) \(model)"
        camera = name.trimmingCharacters(in: .whitespaces).isEmpty ? nil : name.trimmingCharacters(in: .whitespaces)
        lens = exif[kCGImagePropertyExifLensModel] as? String
        focalLength = exif[kCGImagePropertyExifFocalLength] as? Double
        focalLength35mm = exif[kCGImagePropertyExifFocalLenIn35mmFilm] as? Double
        aperture = exif[kCGImagePropertyExifFNumber] as? Double
        exposureTime = exif[kCGImagePropertyExifExposureTime] as? Double
        iso = (exif[kCGImagePropertyExifISOSpeedRatings] as? [Int])?.first
    }

    var resolutionText: String {
        let megapixels = Double(pixelWidth * pixelHeight) / 1_000_000
        return "\(pixelWidth) × \(pixelHeight) (\(megapixels.formatted(.number.precision(.fractionLength(1)))) MP)"
    }

    var fileText: String? {
        let parts = [format, fileSize.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Ajustes do disparo em uma linha, como "26 mm · f/1,8 · 1/120 s · ISO 80".
    var exposureText: String? {
        var parts: [String] = []
        if let focal = focalLength35mm ?? focalLength {
            parts.append("\(focal.formatted(.number.precision(.fractionLength(0)))) mm")
        }
        if let aperture {
            parts.append("f/\(aperture.formatted(.number.precision(.fractionLength(0...1))))")
        }
        if let exposureTime, exposureTime > 0 {
            parts.append(exposureTime >= 1
                ? "\(exposureTime.formatted(.number.precision(.fractionLength(0...1)))) s"
                : "1/\(Int((1 / exposureTime).rounded())) s")
        }
        if let iso { parts.append("ISO \(iso)") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var coordinatesText: String? {
        guard let latitude, let longitude else { return nil }
        let format = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(5))
        return "\(latitude.formatted(format)), \(longitude.formatted(format))"
    }
}
