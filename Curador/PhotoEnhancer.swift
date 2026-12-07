import AppKit
import CoreImage
import Photos
import UniformTypeIdentifiers
import Vision

/// Quais melhorias aplicar.
struct EnhancementOptions: Codable, Equatable {
    var light = true
    var level = true
    var crop = true
    /// Corte escolhido no lugar do sugerido localmente (ex.: o do Claude). Normalizado, origem no topo.
    var customCrop: CGRect?
    /// Ajustes manuais (controles deslizantes, estilo ou sugestão do Claude).
    var adjustments = Adjustments()
    /// Dose de luz e cor (automático e ajustes), de 0 a 1: 1 aplica por inteiro, 0 deixa como o original.
    /// Corte e nivelamento não dependem dela.
    var intensity = 1.0

    /// Há alguma mudança de luz ou cor a dosar?
    var hasTone: Bool { light || !adjustments.isNeutral }

    var isEmpty: Bool { !light && !level && !crop && adjustments.isNeutral }
}

enum EnhancementError: LocalizedError {
    case unavailable

    var errorDescription: String? {
        String(localized: "Não foi possível carregar a foto original para edição.")
    }
}

/// Sugere um corte que aproxima o assunto mantendo a proporção da foto.
enum CropAdvisor {
    /// Caixas normalizadas com origem no topo. Retorna `nil` quando o enquadramento já está bom.
    static func suggest(faces: [CGRect], salient: [CGRect]) -> CGRect? {
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        var subject: CGRect
        if let first = faces.first {
            // Amplia cada rosto para incluir cabelo e ombros.
            let heads = faces.map {
                $0.insetBy(dx: -$0.width * 0.6, dy: -$0.height * 0.7).offsetBy(dx: 0, dy: $0.height * 0.3)
            }
            _ = first
            subject = heads.dropFirst().reduce(heads[0]) { $0.union($1) }
        } else if let first = salient.first {
            subject = salient.dropFirst().reduce(first) { $0.union($1) }
        } else {
            return nil
        }
        subject = subject.intersection(unit)
        guard !subject.isEmpty else { return nil }

        // Mesmo fator nos dois eixos preserva a proporção original.
        let scale = min(1, max(subject.width * 1.5, subject.height * 1.4, 0.55))
        guard scale < 0.92 else { return nil }

        let x = min(max(subject.midX - scale / 2, 0), 1 - scale)
        let anchor: CGFloat = faces.isEmpty ? 0.5 : 0.45
        let y = min(max(subject.midY - scale * anchor, 0), 1 - scale)
        return CGRect(x: x, y: y, width: scale, height: scale)
    }
}

private final class ForeignEditFlag: @unchecked Sendable {
    var value = false
}

/// Prepara e aplica melhorias em uma foto: luz e cor automáticas, nivelamento e corte.
/// A gravação no Fotos é não destrutiva: o original fica guardado e pode ser restaurado.
final class PhotoEnhancer: @unchecked Sendable {
    private static let context = CIContext()
    private static let adjustmentFormat = "app.curador.Curador.enhance"

    let asset: PHAsset
    /// Inclinação detectada, em graus; `nil` se não há o que nivelar.
    let tiltDegrees: Double?
    /// Corte sugerido (normalizado, origem no topo, relativo à imagem já nivelada).
    let cropRect: CGRect?

    /// A foto já foi editada no Fotos ou em outro app (salvar por cima congela essas edições).
    let hasForeignEdits: Bool

    private let input: PHContentEditingInput

    /// O arquivo da foto no disco (a versão atual, já com edições, se houver).
    var imageURL: URL? { input.fullSizeImageURL }
    private let source: CIImage
    /// Arquivo RAW usado como fonte, quando o usuário escolheu trabalhar a partir dele.
    private let rawURL: URL?
    private let lightFilters: [CIFilter]
    /// Rostos e centro do assunto, para os ajustes por região (brilho da pele, vinheta).
    let subject: SubjectContext

    /// A edição parte do arquivo RAW da câmera, e não da versão JPEG.
    var usesRAW: Bool { rawURL != nil }

    /// O recurso RAW desta foto, se ela tiver um (par RAW + JPEG ou foto só em RAW).
    static func rawResource(for asset: PHAsset) -> PHAssetResource? {
        PHAssetResource.assetResources(for: asset).first { resource in
            guard [.photo, .alternatePhoto].contains(resource.type) else { return false }
            return UTType(resource.uniformTypeIdentifier)?.conforms(to: .rawImage) ?? false
        }
    }

    /// Copia o RAW para uma pasta temporária (baixando do iCloud se preciso) e reaproveita nas próximas vezes.
    private static func rawFile(for resource: PHAssetResource, asset: PHAsset) async throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("curador-raw", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = asset.localIdentifier.replacingOccurrences(of: "/", with: "_")
        let ext = (resource.originalFilename as NSString).pathExtension
        let url = folder.appendingPathComponent(name).appendingPathExtension(ext.isEmpty ? "raw" : ext)
        if FileManager.default.fileExists(atPath: url.path) { return url }
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        try await PHAssetResourceManager.default().writeData(for: resource, toFile: url, options: options)
        return url
    }

    /// Revela o RAW. `exposure` (em pontos) é aplicada na revelação, onde ainda há dados de sobra
    /// nas áreas claras e escuras; `maxDimension` reduz a imagem para a prévia ficar rápida.
    private static func developRAW(_ url: URL, exposure: Double = 0, maxDimension: CGFloat? = nil) -> CIImage? {
        guard let filter = CIRAWFilter(imageURL: url) else { return nil }
        filter.exposure = Float(exposure)
        if let maxDimension {
            let native = max(filter.nativeSize.width, filter.nativeSize.height)
            if native > 0 { filter.scaleFactor = Float(min(1, maxDimension / native)) }
        }
        return filter.outputImage.map(atOrigin)
    }

    static func load(_ asset: PHAsset, useRAW: Bool = false) async throws -> PhotoEnhancer {
        let options = PHContentEditingInputRequestOptions()
        options.isNetworkAccessAllowed = true
        // Recusar os ajustes existentes faz o Fotos entregar a versão já editada como base.
        let foreign = ForeignEditFlag()
        options.canHandleAdjustmentData = { data in
            foreign.value = data.formatIdentifier != adjustmentFormat
            return false
        }
        let input: PHContentEditingInput = try await withCheckedThrowingContinuation { continuation in
            asset.requestContentEditingInput(with: options) { input, _ in
                if let input {
                    continuation.resume(returning: input)
                } else {
                    continuation.resume(throwing: EnhancementError.unavailable)
                }
            }
        }
        guard let url = input.fullSizeImageURL,
              let image = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) else {
            throw EnhancementError.unavailable
        }
        var rawURL: URL?
        if useRAW, let resource = rawResource(for: asset) {
            let file = try await rawFile(for: resource, asset: asset)
            guard developRAW(file, maxDimension: 64) != nil else { throw EnhancementError.unavailable }
            rawURL = file
        }
        let raw = rawURL
        return await Task.detached(priority: .userInitiated) {
            PhotoEnhancer(asset: asset, input: input, source: image, rawURL: raw, hasForeignEdits: foreign.value)
        }.value
    }

    private init(asset: PHAsset, input: PHContentEditingInput, source: CIImage, rawURL: URL?, hasForeignEdits: Bool) {
        self.asset = asset
        self.hasForeignEdits = hasForeignEdits
        self.input = input
        self.source = source
        self.rawURL = rawURL

        // A análise roda em uma cópia reduzida; os ajustes valem para qualquer tamanho.
        let extent = source.extent
        let scale = min(1, 1280 / max(extent.width, extent.height))
        let small = rawURL.flatMap { Self.developRAW($0, maxDimension: 1280) }
            ?? source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        lightFilters = small.autoAdjustmentFilters(options: [.redEye: false])

        var tilt: Double?
        if let image = Self.context.createCGImage(small, from: small.extent) {
            let request = VNDetectHorizonRequest()
            try? VNImageRequestHandler(cgImage: image).perform([request])
            if let angle = request.results?.first?.angle {
                let degrees = Double(angle) * 180 / .pi
                if abs(degrees) > 1, abs(degrees) < 8 { tilt = degrees }
            }
        }
        tiltDegrees = tilt

        // Rostos e assunto na imagem como ela é: os ajustes de cor agem antes de nivelar e cortar.
        let found = Self.detectSubject(small)
        var context = SubjectContext()
        context.faces = found.faces.map { rect in
            SubjectContext.Face(rect: rect, luminance: Self.meanLuminance(small, in: rect))
        }
        let boxes = found.faces.isEmpty ? found.salient : found.faces
        if let first = boxes.first {
            let union = boxes.dropFirst().reduce(first) { $0.union($1) }
            context.center = CGPoint(x: union.midX, y: union.midY)
        }
        subject = context

        // O corte é sugerido sobre a imagem já nivelada.
        let forCrop = tilt == nil ? found : Self.detectSubject(Self.straighten(small, degrees: tilt))
        cropRect = CropAdvisor.suggest(faces: forCrop.faces, salient: forCrop.salient)
    }

    /// Rostos e regiões de atenção, em caixas normalizadas com origem no topo.
    private static func detectSubject(_ image: CIImage) -> (faces: [CGRect], salient: [CGRect]) {
        guard let rendered = context.createCGImage(image, from: image.extent) else { return ([], []) }
        let handler = VNImageRequestHandler(cgImage: rendered)
        let faces = VNDetectFaceRectanglesRequest()
        let saliency = VNGenerateAttentionBasedSaliencyImageRequest()
        try? handler.perform([faces])
        try? handler.perform([saliency])
        func topOrigin(_ box: CGRect) -> CGRect {
            CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height)
        }
        return (
            (faces.results ?? []).map { topOrigin($0.boundingBox) },
            (saliency.results?.first?.salientObjects ?? []).map { topOrigin($0.boundingBox) }
        )
    }

    /// Luminância média (0–1) de uma região normalizada com origem no topo.
    private static func meanLuminance(_ image: CIImage, in rect: CGRect) -> Double {
        let extent = image.extent
        let region = CGRect(
            x: extent.minX + rect.minX * extent.width, y: extent.minY + (1 - rect.maxY) * extent.height,
            width: rect.width * extent.width, height: rect.height * extent.height
        ).intersection(extent)
        guard !region.isEmpty else { return 0.5 }
        let average = image.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: region)])
        var pixel = [UInt8](repeating: 0, count: 4)
        context.render(
            average, toBitmap: &pixel, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
            format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)
        )
        return (0.299 * Double(pixel[0]) + 0.587 * Double(pixel[1]) + 0.114 * Double(pixel[2])) / 255
    }

    /// A foto tem uma edição feita por este app, que pode ser desfeita com segurança?
    static func hasCuradorEdit(_ asset: PHAsset) async -> Bool {
        guard PHAssetResource.assetResources(for: asset).contains(where: { $0.type == .adjustmentData }) else {
            return false
        }
        let options = PHContentEditingInputRequestOptions()
        options.isNetworkAccessAllowed = false
        let flag = ForeignEditFlag()
        flag.value = true
        options.canHandleAdjustmentData = { data in
            flag.value = data.formatIdentifier != adjustmentFormat
            return false
        }
        return await withCheckedContinuation { continuation in
            asset.requestContentEditingInput(with: options) { _, _ in
                continuation.resume(returning: !flag.value)
            }
        }
    }

    /// `maxDimension` só afeta o RAW, que pode ser revelado já reduzido; os demais casos saem em tamanho cheio.
    func render(_ options: EnhancementOptions, maxDimension: CGFloat? = nil) -> CIImage {
        var image = source
        var adjustments = options.adjustments
        let intensity = min(1, max(0, options.intensity))
        // No RAW a exposição entra na revelação, já na dose pedida; não se aplica de novo depois.
        if let rawURL, let developed = Self.developRAW(
            rawURL, exposure: adjustments.exposure * 2 * intensity, maxDimension: maxDimension
        ) {
            image = developed
            adjustments.exposure = 0
        }
        let base = image
        if options.light {
            for filter in lightFilters {
                filter.setValue(image, forKey: kCIInputImageKey)
                image = filter.outputImage ?? image
            }
        }
        image = adjustments.apply(to: image, subject: subject)
        // A dose mistura o resultado com a imagem de partida.
        if intensity < 1, options.hasTone {
            image = base.applyingFilter("CIDissolveTransition", parameters: [
                kCIInputTargetImageKey: image, kCIInputTimeKey: intensity,
            ]).cropped(to: base.extent)
        }
        if options.level {
            image = Self.straighten(image, degrees: tiltDegrees)
        }
        if options.crop, let cropRect = options.customCrop ?? cropRect {
            let extent = image.extent
            let rect = CGRect(
                x: extent.minX + cropRect.minX * extent.width,
                y: extent.minY + (1 - cropRect.maxY) * extent.height,
                width: cropRect.width * extent.width,
                height: cropRect.height * extent.height
            ).integral
            image = Self.atOrigin(image.cropped(to: rect))
        }
        return image
    }

    func preview(_ options: EnhancementOptions, maxDimension: CGFloat = 1800) -> NSImage? {
        var image = render(options, maxDimension: maxDimension)
        let scale = min(1, maxDimension / max(image.extent.width, image.extent.height))
        image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let rendered = Self.context.createCGImage(image, from: image.extent) else { return nil }
        return NSImage(cgImage: rendered, size: NSSize(width: rendered.width, height: rendered.height))
    }

    /// Cópia reduzida em JPEG do resultado, para mostrar ao Claude.
    func jpeg(_ options: EnhancementOptions, maxDimension: CGFloat) -> Data? {
        var image = render(options, maxDimension: maxDimension)
        let scale = min(1, maxDimension / max(image.extent.width, image.extent.height))
        image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return Self.context.jpegRepresentation(
            of: image, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
            options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.85]
        )
    }

    /// Grava a versão melhorada como edição da foto no Fotos (o original é preservado).
    func save(_ options: EnhancementOptions) async throws {
        let output = PHContentEditingOutput(contentEditingInput: input)
        output.adjustmentData = PHAdjustmentData(
            formatIdentifier: Self.adjustmentFormat, formatVersion: "1", data: try JSONEncoder().encode(options)
        )
        let image = render(options)
        let colorSpace = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        try Self.context.writeJPEGRepresentation(
            of: image, to: output.renderedContentURL, colorSpace: colorSpace,
            options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.92]
        )
        let asset = asset
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest(for: asset).contentEditingOutput = output
        }
    }

    static func revert(_ asset: PHAsset) async throws {
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest(for: asset).revertAssetContentToOriginal()
        }
    }

    /// Gira para nivelar o horizonte e recorta as bordas que sobram.
    private static func straighten(_ image: CIImage, degrees: Double?) -> CIImage {
        guard let degrees else { return image }
        let filter = CIFilter(name: "CIStraightenFilter", parameters: [
            kCIInputImageKey: image,
            // Sinal conferido com uma cena sintética: girar pelo próprio ângulo detectado zera a inclinação.
            kCIInputAngleKey: degrees * .pi / 180,
        ])
        return atOrigin(filter?.outputImage ?? image)
    }

    private static func atOrigin(_ image: CIImage) -> CIImage {
        image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
    }
}
