import AppKit
import CoreML
import Photos
import Vision

/// Imagem decodificada em RGBA de 8 bits, linha 0 no topo.
struct RGBAImage {
    let width: Int
    let height: Int
    let pixels: [UInt8]

    init?(_ image: CGImage) {
        width = image.width
        height = image.height
        var buffer = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = buffer.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(
                data: bytes.baseAddress, width: image.width, height: image.height,
                bitsPerComponent: 8, bytesPerRow: image.width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return true
        }
        guard drawn else { return nil }
        pixels = buffer
    }
}

/// Gera o vetor de identidade de um rosto com o modelo SFace (OpenCV Zoo, Apache 2.0).
/// O rosto é alinhado por cinco pontos (olhos, nariz, cantos da boca) antes de entrar no modelo.
final class SFaceEmbedder: @unchecked Sendable {
    /// Versão do embedding; mudar invalida o índice salvo.
    static let version: Int32 = 2

    private static let side = 112
    /// Posição padrão dos cinco pontos em um rosto 112×112 (gabarito ArcFace).
    private static let template: [CGPoint] = [
        CGPoint(x: 38.2946, y: 51.6963), CGPoint(x: 73.5318, y: 51.5014),
        CGPoint(x: 56.0252, y: 71.7366),
        CGPoint(x: 41.5493, y: 92.3655), CGPoint(x: 70.7299, y: 92.2041),
    ]

    private let model: SFace
    private let lock = NSLock()

    init() throws {
        model = try SFace(configuration: MLModelConfiguration())
    }

    /// `points`: olho esquerdo, olho direito, nariz, canto esquerdo e direito da boca
    /// (esquerda/direita como aparecem na imagem), em pixels com origem no topo.
    func embed(_ image: RGBAImage, points: [CGPoint]) -> [Float]? {
        guard points.count == 5,
              let transform = Self.similarity(from: points, to: Self.template),
              let input = try? MLMultiArray(shape: [1, 3, 112, 112], dataType: .float32) else { return nil }

        // Para cada pixel do rosto alinhado, busca o ponto correspondente na foto (bilinear).
        let (a, b, tx, ty) = transform
        let scale = a * a + b * b
        let side = Self.side
        input.withUnsafeMutableBytes { raw, _ in
            let out = raw.bindMemory(to: Float.self)
            for v in 0..<side {
                for u in 0..<side {
                    let dx = Double(u) - tx
                    let dy = Double(v) - ty
                    let x = (a * dx + b * dy) / scale
                    let y = (-b * dx + a * dy) / scale
                    let color = Self.sample(image, x: x, y: y)
                    let offset = v * side + u
                    out[offset] = color.0
                    out[side * side + offset] = color.1
                    out[2 * side * side + offset] = color.2
                }
            }
        }

        lock.lock()
        let output = try? model.prediction(face: input).embedding
        lock.unlock()
        guard let output else { return nil }

        var vector = (0..<output.count).map { output[$0].floatValue }
        FaceGeometry.normalize(&vector)
        return vector
    }

    /// Transformação de similaridade (escala, rotação, translação) por mínimos quadrados:
    /// destino = [a −b; b a] · origem + (tx, ty).
    private static func similarity(from source: [CGPoint], to target: [CGPoint]) -> (Double, Double, Double, Double)? {
        let count = Double(source.count)
        let sourceMean = CGPoint(x: source.reduce(0) { $0 + $1.x } / count, y: source.reduce(0) { $0 + $1.y } / count)
        let targetMean = CGPoint(x: target.reduce(0) { $0 + $1.x } / count, y: target.reduce(0) { $0 + $1.y } / count)
        var dot = 0.0, cross = 0.0, spread = 0.0
        for (p, q) in zip(source, target) {
            let px = p.x - sourceMean.x, py = p.y - sourceMean.y
            let qx = q.x - targetMean.x, qy = q.y - targetMean.y
            dot += px * qx + py * qy
            cross += px * qy - py * qx
            spread += px * px + py * py
        }
        guard spread > 0 else { return nil }
        let a = dot / spread
        let b = cross / spread
        guard a * a + b * b > 0 else { return nil }
        let tx = targetMean.x - (a * sourceMean.x - b * sourceMean.y)
        let ty = targetMean.y - (b * sourceMean.x + a * sourceMean.y)
        return (a, b, tx, ty)
    }

    private static func sample(_ image: RGBAImage, x: Double, y: Double) -> (Float, Float, Float) {
        let maxX = Double(image.width - 1), maxY = Double(image.height - 1)
        guard x >= 0, y >= 0, x <= maxX, y <= maxY else { return (0, 0, 0) }
        let x0 = Int(x), y0 = Int(y)
        let x1 = min(x0 + 1, image.width - 1), y1 = min(y0 + 1, image.height - 1)
        let fx = Float(x - Double(x0)), fy = Float(y - Double(y0))

        func channel(_ c: Int) -> Float {
            let p00 = Float(image.pixels[(y0 * image.width + x0) * 4 + c])
            let p10 = Float(image.pixels[(y0 * image.width + x1) * 4 + c])
            let p01 = Float(image.pixels[(y1 * image.width + x0) * 4 + c])
            let p11 = Float(image.pixels[(y1 * image.width + x1) * 4 + c])
            let top = p00 + (p10 - p00) * fx
            let bottom = p01 + (p11 - p01) * fx
            return top + (bottom - top) * fy
        }
        return (channel(0), channel(1), channel(2))
    }
}

enum FaceGeometry {
    /// Recorte quadrado em pixels ao redor de um rosto normalizado (origem no topo), limitado à imagem.
    static func squareCrop(for rect: CGRect, imageSize: CGSize, scale: CGFloat) -> CGRect {
        let width = rect.width * imageSize.width
        let height = rect.height * imageSize.height
        let side = max(width, height) * scale
        let centerX = rect.midX * imageSize.width
        let centerY = rect.midY * imageSize.height
        let crop = CGRect(x: centerX - side / 2, y: centerY - side / 2, width: side, height: side)
        return crop.intersection(CGRect(origin: .zero, size: imageSize)).integral
    }

    static func normalize(_ vector: inout [Float]) {
        let norm = vector.reduce(0) { $0 + $1 * $1 }.squareRoot()
        guard norm > 0 else { return }
        for index in vector.indices { vector[index] /= norm }
    }

    /// Os cinco pontos de alinhamento, em pixels com origem no topo.
    static func alignmentPoints(_ landmarks: VNFaceLandmarks2D, imageSize: CGSize) -> [CGPoint]? {
        func points(_ region: VNFaceLandmarkRegion2D?) -> [CGPoint] {
            (region?.pointsInImage(imageSize: imageSize) ?? []).map {
                CGPoint(x: $0.x, y: imageSize.height - $0.y)
            }
        }
        func center(_ list: [CGPoint]) -> CGPoint? {
            guard !list.isEmpty else { return nil }
            let count = CGFloat(list.count)
            return CGPoint(x: list.reduce(0) { $0 + $1.x } / count, y: list.reduce(0) { $0 + $1.y } / count)
        }

        let lips = points(landmarks.outerLips)
        let crest = points(landmarks.noseCrest).isEmpty ? points(landmarks.nose) : points(landmarks.noseCrest)
        guard let eyeA = center(points(landmarks.leftPupil)) ?? center(points(landmarks.leftEye)),
              let eyeB = center(points(landmarks.rightPupil)) ?? center(points(landmarks.rightEye)),
              let mouthLeft = lips.min(by: { $0.x < $1.x }),
              let mouthRight = lips.max(by: { $0.x < $1.x }),
              let mouthCenter = center(lips),
              // A ponta do nariz é o ponto da crista mais próximo da boca.
              let nose = crest.min(by: {
                  hypot($0.x - mouthCenter.x, $0.y - mouthCenter.y) < hypot($1.x - mouthCenter.x, $1.y - mouthCenter.y)
              }) else { return nil }

        let eyes = [eyeA, eyeB].sorted { $0.x < $1.x }
        return [eyes[0], eyes[1], nose, mouthLeft, mouthRight]
    }
}

struct PhotoAnalysis {
    let faces: [DetectedFace]
    let score: PhotoScore
}

enum FaceAnalyzer {
    private static let analysisSize = CGSize(width: 1280, height: 1280)
    private static let minimumFacePixels: CGFloat = 56
    private static let minimumQuality: Float = 0.2

    /// Analisa uma foto: nota e, se pedido, os rostos para o índice de pessoas.
    /// Retorna `nil` quando a imagem não está disponível localmente.
    static func analyze(
        _ asset: PHAsset, embedder: SFaceEmbedder, needFaces: Bool, allowNetwork: Bool = false
    ) -> PhotoAnalysis? {
        autoreleasepool {
            guard let image = loadImage(asset, allowNetwork: allowNetwork), let pixels = RGBAImage(image) else { return nil }
            let size = CGSize(width: image.width, height: image.height)
            let handler = VNImageRequestHandler(cgImage: image)

            let qualityRequest = VNDetectFaceCaptureQualityRequest()
            let aestheticsRequest = VNCalculateImageAestheticsScoresRequest()
            let saliencyRequest = VNGenerateAttentionBasedSaliencyImageRequest()
            let horizonRequest = VNDetectHorizonRequest()
            // Um pedido por vez: se um falhar, os outros ainda contam.
            for request in [qualityRequest, aestheticsRequest, saliencyRequest, horizonRequest] as [VNRequest] {
                try? handler.perform([request])
            }

            let detected = qualityRequest.results ?? []
            let candidates = detected.filter { observation in
                let box = observation.boundingBox
                return (observation.faceCaptureQuality ?? 0) >= minimumQuality
                    && min(box.width * size.width, box.height * size.height) >= minimumFacePixels
            }

            var faces: [DetectedFace] = []
            if needFaces, !candidates.isEmpty {
                let landmarksRequest = VNDetectFaceLandmarksRequest()
                landmarksRequest.inputFaceObservations = candidates
                try? handler.perform([landmarksRequest])
                for observation in landmarksRequest.results ?? [] {
                    let box = observation.boundingBox
                    // A qualidade vem do candidato cuja caixa está mais próxima desta.
                    let source = candidates.min {
                        distance($0.boundingBox, box) < distance($1.boundingBox, box)
                    }
                    guard let landmarks = observation.landmarks,
                          let points = FaceGeometry.alignmentPoints(landmarks, imageSize: size),
                          let embedding = embedder.embed(pixels, points: points) else { continue }
                    faces.append(DetectedFace(
                        rect: topOrigin(box), quality: source?.faceCaptureQuality ?? 0, embedding: embedding
                    ))
                }
            }

            let aesthetics = aestheticsRequest.results?.first
            let salient = (saliencyRequest.results?.first?.salientObjects ?? []).map { topOrigin($0.boundingBox) }
            let score = PhotoScorer.score(
                pixels: pixels,
                faces: detected
                    .filter { $0.boundingBox.height * size.height >= 40 }
                    .map { ScoredFace(rect: topOrigin($0.boundingBox), quality: $0.faceCaptureQuality ?? 0) },
                aestheticScore: aesthetics?.overallScore,
                isUtility: aesthetics?.isUtility ?? false,
                salientRects: salient,
                horizonDegrees: horizonRequest.results?.first.map { Double($0.angle) * 180 / .pi }
            )
            return PhotoAnalysis(faces: faces, score: score)
        }
    }

    /// O Vision usa origem embaixo; guardamos com origem no topo.
    private static func topOrigin(_ box: CGRect) -> CGRect {
        CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height)
    }

    private static func distance(_ a: CGRect, _ b: CGRect) -> CGFloat {
        hypot(a.midX - b.midX, a.midY - b.midY)
    }

    private static func loadImage(_ asset: PHAsset, allowNetwork: Bool) -> CGImage? {
        let options = PHImageRequestOptions()
        options.isSynchronous = true
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .fast
        // Fotos que só estão no iCloud precisam ser baixadas para ter nota.
        options.isNetworkAccessAllowed = allowNetwork

        var result: CGImage?
        PHImageManager.default().requestImage(
            for: asset, targetSize: analysisSize, contentMode: .aspectFit, options: options
        ) { image, _ in
            result = image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        }
        return result
    }
}

/// Carrega o recorte de um rosto para exibição, com cache em memória.
enum FaceCropLoader {
    private static let cache = NSCache<NSString, NSImage>()

    static func crop(for face: FaceRef) async -> NSImage? {
        let key = "\(face.assetID)|\(face.rect)" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [face.assetID], options: nil).firstObject else {
            return nil
        }

        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = true
        let full: CGImage? = await withCheckedContinuation { continuation in
            PHImageManager.default().requestImage(
                for: asset, targetSize: CGSize(width: 1280, height: 1280), contentMode: .aspectFit, options: options
            ) { image, _ in
                continuation.resume(returning: image?.cgImage(forProposedRect: nil, context: nil, hints: nil))
            }
        }
        guard let full else { return nil }

        let size = CGSize(width: full.width, height: full.height)
        let rect = FaceGeometry.squareCrop(for: face.rect, imageSize: size, scale: 1.7)
        guard let cropped = full.cropping(to: rect) else { return nil }
        let image = NSImage(cgImage: cropped, size: NSSize(width: cropped.width, height: cropped.height))
        cache.setObject(image, forKey: key)
        return image
    }
}
