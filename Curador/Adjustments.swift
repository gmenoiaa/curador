import CoreImage

/// O que se sabe do assunto da foto, para os ajustes que agem por região.
/// Coordenadas normalizadas (0–1) com origem no topo, relativas à imagem antes de nivelar e cortar.
struct SubjectContext {
    struct Face {
        var rect: CGRect
        /// Luminância média do rosto (0–1), medida na imagem de partida.
        var luminance: Double
    }

    var faces: [Face] = []
    /// Centro dos rostos ou, sem rostos, do assunto principal.
    var center: CGPoint?
}

/// Ajustes manuais de luz e cor. Todos os valores vão de −1 a 1 (0 = sem mudança).
struct Adjustments: Codable, Equatable {
    /// 1 equivale a +2 pontos de exposição.
    var exposure = 0.0
    var contrast = 0.0
    /// Só recupera (valores negativos escurecem as áreas claras).
    var highlights = 0.0
    /// Positivo clareia as áreas escuras.
    var shadows = 0.0
    var saturation = 0.0
    /// Como a saturação, mas poupa tons de pele e cores já fortes.
    var vibrance = 0.0
    /// Positivo deixa mais quente (amarelado); negativo, mais frio (azulado).
    var temperature = 0.0
    /// Positivo puxa para o magenta; negativo, para o verde.
    var tint = 0.0
    /// De 0 a 1.
    var sharpness = 0.0
    /// De 0 a 1: escurece os cantos.
    var vignette = 0.0
    /// De 0 a 1: clareia só as regiões escuras (pessoas contra a luz, palco), sem estourar o fundo.
    var fill = 0.0
    /// De 0 a 1: contraste local, dá volume e profundidade sem mexer no contraste geral.
    var clarity = 0.0
    /// De 0 a 1: atenua o brilho da pele (testa, nariz) dentro dos rostos encontrados.
    var shine = 0.0

    var isNeutral: Bool { self == Adjustments() }

    /// Um controle da interface: nome, campo e faixa em pontos (−100 a 100).
    struct Parameter: Identifiable {
        let id: String
        let label: String
        let keyPath: WritableKeyPath<Adjustments, Double>
        let range: ClosedRange<Double>
    }

    static let parameters: [Parameter] = [
        Parameter(id: "exposure", label: String(localized: "Exposição"), keyPath: \.exposure, range: -1...1),
        Parameter(id: "contrast", label: String(localized: "Contraste"), keyPath: \.contrast, range: -1...1),
        Parameter(id: "highlights", label: String(localized: "Realces"), keyPath: \.highlights, range: -1...0),
        Parameter(id: "shadows", label: String(localized: "Sombras"), keyPath: \.shadows, range: -1...1),
        Parameter(id: "fill", label: String(localized: "Clarear escuros"), keyPath: \.fill, range: 0...1),
        Parameter(id: "saturation", label: String(localized: "Saturação"), keyPath: \.saturation, range: -1...1),
        Parameter(id: "vibrance", label: String(localized: "Vibração"), keyPath: \.vibrance, range: -1...1),
        Parameter(id: "temperature", label: String(localized: "Temperatura"), keyPath: \.temperature, range: -1...1),
        Parameter(id: "tint", label: String(localized: "Matiz"), keyPath: \.tint, range: -1...1),
        Parameter(id: "clarity", label: String(localized: "Definição"), keyPath: \.clarity, range: 0...1),
        Parameter(id: "shine", label: String(localized: "Brilho da pele"), keyPath: \.shine, range: 0...1),
        Parameter(id: "sharpness", label: String(localized: "Nitidez"), keyPath: \.sharpness, range: 0...1),
        Parameter(id: "vignette", label: String(localized: "Vinheta"), keyPath: \.vignette, range: 0...1),
    ]

    /// Garante que cada valor está na faixa do seu controle.
    func clamped() -> Adjustments {
        var result = self
        for parameter in Self.parameters {
            let value = result[keyPath: parameter.keyPath]
            result[keyPath: parameter.keyPath] = min(parameter.range.upperBound, max(parameter.range.lowerBound, value))
        }
        return result
    }

    /// Soma dois conjuntos (ex.: o estilo do álbum mais a correção de uma foto).
    static func + (lhs: Adjustments, rhs: Adjustments) -> Adjustments {
        var result = lhs
        for parameter in parameters {
            result[keyPath: parameter.keyPath] += rhs[keyPath: parameter.keyPath]
        }
        return result.clamped()
    }

    func apply(to image: CIImage, subject: SubjectContext? = nil) -> CIImage {
        guard !isNeutral else { return image }
        let extent = image.extent
        var output = image

        // Brilho da pele vem primeiro: os limiares foram medidos na imagem de partida.
        if shine > 0, let faces = subject?.faces, !faces.isEmpty {
            output = reduceShine(output, faces: faces)
        }

        func filter(_ name: String, _ parameters: [String: Any]) {
            var all = parameters
            all[kCIInputImageKey] = output
            if let result = CIFilter(name: name, parameters: all)?.outputImage {
                output = result.cropped(to: extent)
            }
        }

        if temperature != 0 || tint != 0 {
            // Sinais conferidos em imagem de teste: alvo com temperatura menor esquenta; alvo com
            // matiz negativo puxa para o magenta.
            filter("CITemperatureAndTint", [
                "inputNeutral": CIVector(x: 6500, y: 0),
                "inputTargetNeutral": CIVector(x: 6500 - temperature * 2500, y: -tint * 60),
            ])
        }
        if exposure != 0 {
            filter("CIExposureAdjust", [kCIInputEVKey: exposure * 2])
        }
        if fill > 0 {
            // Luz de preenchimento: uma cópia clareada entra só onde a imagem é escura. A máscara é a
            // luminância borrada e invertida, para a transição entre claro e escuro não criar contornos.
            // Conferido numa foto de palco: clareia os rostos mais que o ajuste de sombras, sem lavar o fundo.
            let gray = output.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0])
            let mask = gray.clampedToExtent()
                .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: max(extent.width, extent.height) / 60])
                .applyingFilter("CIColorInvert")
                .applyingFilter("CIGammaAdjust", parameters: ["inputPower": 2.0])
                .cropped(to: extent)
            let bright = output.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: fill * 3])
            output = bright.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: output, kCIInputMaskImageKey: mask,
            ]).cropped(to: extent)
        }
        if highlights != 0 || shadows != 0 {
            filter("CIHighlightShadowAdjust", [
                "inputHighlightAmount": 1 + min(0, highlights) * 0.7,
                "inputShadowAmount": shadows,
            ])
        }
        if contrast != 0 || saturation != 0 {
            filter("CIColorControls", [
                kCIInputContrastKey: 1 + contrast * 0.5,
                kCIInputSaturationKey: 1 + saturation,
            ])
        }
        if vibrance != 0 {
            filter("CIVibrance", ["inputAmount": vibrance])
        }
        if clarity > 0 {
            // Máscara de nitidez de raio largo: realça o contraste entre regiões vizinhas, não os detalhes finos.
            filter("CIUnsharpMask", [
                kCIInputRadiusKey: max(extent.width, extent.height) / 45,
                kCIInputIntensityKey: clarity * 0.6,
            ])
        }
        if sharpness > 0 {
            filter("CISharpenLuminance", [kCIInputSharpnessKey: sharpness * 1.2])
        }
        if vignette > 0 {
            // Escurecimento em volta do assunto (ou do centro da imagem, se não há assunto conhecido).
            let center = subject?.center ?? CGPoint(x: 0.5, y: 0.5)
            filter("CIVignetteEffect", [
                kCIInputCenterKey: CIVector(
                    x: extent.minX + center.x * extent.width, y: extent.minY + (1 - center.y) * extent.height
                ),
                kCIInputRadiusKey: hypot(extent.width, extent.height) / 2,
                kCIInputIntensityKey: vignette * 0.7,
                "inputFalloff": 0.6,
            ])
        }
        return output
    }

    /// Escurece e devolve cor só aos pontos mais claros de cada rosto. A máscara é uma elipse sobre
    /// o rosto (sem mapa de pele), então pode pegar também óculos ou dentes muito claros.
    private func reduceShine(_ image: CIImage, faces: [SubjectContext.Face]) -> CIImage {
        let extent = image.extent
        let gray = image.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0])
        var mask = CIImage(color: .black).cropped(to: extent)
        for face in faces {
            // O brilho é relativo ao tom da pele: começa um pouco acima da média do rosto.
            let low = min(0.85, max(0.35, face.luminance * 1.3))
            let span = 0.18
            let highlights = gray
                .applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: 1 / span, y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: 1 / span, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: 1 / span, w: 0),
                    "inputBiasVector": CIVector(x: -low / span, y: -low / span, z: -low / span, w: 0),
                ])
                .applyingFilter("CIColorClamp")

            // Elipse sobre o rosto, esticada para cima para cobrir a testa.
            let rect = CGRect(
                x: extent.minX + face.rect.minX * extent.width,
                y: extent.minY + (1 - face.rect.maxY) * extent.height,
                width: face.rect.width * extent.width, height: face.rect.height * extent.height * 1.3
            )
            let radius = rect.width / 2
            let ellipse = CIFilter(name: "CIRadialGradient", parameters: [
                kCIInputCenterKey: CIVector(x: 0, y: 0),
                "inputRadius0": radius * 0.75, "inputRadius1": radius * 1.05,
                "inputColor0": CIColor.white, "inputColor1": CIColor.black,
            ])?.outputImage?
                .transformed(by: CGAffineTransform(scaleX: 1, y: rect.height / rect.width))
                .transformed(by: CGAffineTransform(translationX: rect.midX, y: rect.midY))
                .cropped(to: extent)
            guard let ellipse else { continue }
            let faceMask = highlights.applyingFilter("CIMultiplyCompositing", parameters: [
                kCIInputBackgroundImageKey: ellipse,
            ])
            mask = faceMask.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: mask])
        }
        // Borda suave, para a correção não desenhar manchas.
        let width = faces.map { $0.rect.width * extent.width }.max() ?? extent.width / 4
        mask = mask.clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: max(1, width / 60)])
            .cropped(to: extent)

        let tamed = image
            .applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: -0.9 * shine])
            .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1 + 0.25 * shine])
        return tamed.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: image, kCIInputMaskImageKey: mask,
        ]).cropped(to: extent)
    }
}

/// Um estilo pronto: um conjunto de ajustes com nome. São estilos próprios do app,
/// seguindo ideias gerais de tratamento, não cópias de presets comerciais.
struct PhotoStyle: Identifiable, Equatable {
    let id: String
    let name: String
    let summary: String
    let adjustments: Adjustments

    static let all: [PhotoStyle] = [
        PhotoStyle(id: "natural", name: String(localized: "Natural"), summary: String(localized: "Correção leve, cores fiéis"),
                   adjustments: Adjustments(contrast: 0.10, highlights: -0.10, shadows: 0.10, vibrance: 0.15, sharpness: 0.2)),
        PhotoStyle(id: "quente", name: String(localized: "Quente"), summary: String(localized: "Tons dourados, bom para pele e fim de tarde"),
                   adjustments: Adjustments(contrast: 0.08, highlights: -0.15, shadows: 0.10, vibrance: 0.20, temperature: 0.25)),
        PhotoStyle(id: "frio", name: String(localized: "Frio"), summary: String(localized: "Tons azulados e limpos"),
                   adjustments: Adjustments(contrast: 0.10, vibrance: 0.10, temperature: -0.20)),
        PhotoStyle(id: "contrastado", name: String(localized: "Contrastado"), summary: String(localized: "Cores fortes e pretos profundos"),
                   adjustments: Adjustments(contrast: 0.30, shadows: -0.05, vibrance: 0.30, sharpness: 0.3, vignette: 0.15)),
        PhotoStyle(id: "suave", name: String(localized: "Suave"), summary: String(localized: "Claro e delicado, sombras abertas"),
                   adjustments: Adjustments(exposure: 0.08, contrast: -0.15, highlights: -0.30, shadows: 0.30, saturation: -0.08, temperature: 0.05)),
        PhotoStyle(id: "pb", name: String(localized: "Preto e branco"), summary: String(localized: "Sem cor, contraste marcado"),
                   adjustments: Adjustments(contrast: 0.25, saturation: -1, sharpness: 0.2, vignette: 0.10)),
    ]

    static func named(_ id: String?) -> PhotoStyle? {
        all.first { $0.id == id }
    }
}
