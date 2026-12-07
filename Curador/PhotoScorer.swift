import CoreGraphics
import Foundation

/// Nota de uma foto, de 0 a 10, com os componentes que a formam.
struct PhotoScore {
    let overall: Float
    let aesthetics: Float
    let framing: Float
    let sharpness: Float
    /// Qualidade dos rostos; `nil` quando a foto não tem rostos.
    let face: Float?
    /// Capturas de tela, documentos, recibos etc.
    let isUtility: Bool
    /// Observações em texto que explicam descontos na nota.
    let notes: [String]
    /// Medidas brutas, guardadas para permitir recalibrar sem reanalisar as fotos.
    var rawAesthetics: Float = 0
    var rawSharpness: Float = 0
}

/// Um rosto para fins de nota. `rect` é normalizado, com origem no topo.
struct ScoredFace {
    let rect: CGRect
    let quality: Float
}

/// Nota local, sem rede. Os pesos são um ponto de partida e ainda não foram calibrados.
enum PhotoScorer {
    /// As observações são gravadas em português junto com a nota; aqui são traduzidas para exibição.
    static func localizedNote(_ note: String) -> String {
        let prefix = "Horizonte inclinado (", suffix = "°)"
        if note.hasPrefix(prefix), note.hasSuffix(suffix) {
            let degrees = String(note.dropFirst(prefix.count).dropLast(suffix.count))
            return String(localized: "Horizonte inclinado (\(degrees)°)")
        }
        return Bundle.main.localizedString(forKey: note, value: note, table: nil)
    }

    static func score(
        pixels: RGBAImage,
        faces: [ScoredFace],
        aestheticScore: Float?,
        isUtility: Bool,
        salientRects: [CGRect],
        horizonDegrees: Double?
    ) -> PhotoScore {
        var notes: [String] = []

        // Estética: o Vision devolve de −1 a 1; a maioria das fotos fica entre −0,3 e 0,6.
        let rawAesthetics = aestheticScore ?? 0
        let aesthetics = aestheticsScore(raw: rawAesthetics)

        let variance = peakLaplacianVariance(pixels)
        let sharpness = sharpnessScore(raw: variance, version: sharpnessVersion)
        if sharpness < 3.5 { notes.append("Pouca nitidez") }

        var faceScore: Float?
        if !faces.isEmpty {
            let area = faces.reduce(0) { $0 + Float($1.rect.width * $1.rect.height) }
            let weighted = faces.reduce(0) { $0 + $1.quality * Float($1.rect.width * $1.rect.height) }
            faceScore = clamp(weighted / max(area, 1e-6) * 13)
        }

        let framing = framingScore(faces: faces, salientRects: salientRects, horizonDegrees: horizonDegrees, notes: &notes)

        if isUtility { notes.append(utilityNote) }
        let overall = overallScore(
            aesthetics: aesthetics, framing: framing, sharpness: sharpness, face: faceScore,
            isUtility: isUtility, rawAesthetics: rawAesthetics
        )
        return PhotoScore(
            overall: overall, aesthetics: aesthetics, framing: framing, sharpness: sharpness,
            face: faceScore, isUtility: isUtility, notes: notes,
            rawAesthetics: rawAesthetics, rawSharpness: variance
        )
    }

    /// Estrelas (1 a 5) que correspondem a uma nota de 0 a 10, para gravar no Fotos.
    static func stars(for score: Float) -> Int {
        switch score {
        case 8.5...: 5
        case 7.5...: 4
        case 6.5...: 3
        case 5.5...: 2
        default: 1
        }
    }

    /// Versão das medidas (enquadramento, rostos). Ao mudar, as notas salvas são descartadas e refeitas.
    static let measurementVersion = 2
    /// Versão da calibração abaixo; ao mudar, as notas salvas são recalculadas das medidas brutas.
    static let calibration = 4
    static let utilityNote = "Parece foto de registro (documento, captura de tela…)"

    // Calibrado com a distribuição medida em ~3.200 fotos reais:
    // estética bruta p25 0,41 · p50 0,54 · p75 0,64 · p95 0,75.

    static func aestheticsScore(raw: Float) -> Float {
        // Quase todas as fotos comuns ficam acima de 0,3; abaixo disso a queda é mais suave.
        raw >= 0.3 ? clamp(3.5 + (raw - 0.3) * 13.3) : clamp(3.5 + (raw - 0.3) * 4)
    }

    /// Versão da medida de nitidez. A 1 media a foto inteira, e um fundo desfocado de propósito
    /// derrubava a nota; a 2 mede só as regiões mais nítidas. Fotos medidas com a versão antiga
    /// mantêm a nota até serem refeitas.
    static let sharpnessVersion = 2

    static func sharpnessScore(raw variance: Float, version: Int) -> Float {
        if version < 2 {
            // Foto inteira. Em ~35 mil fotos: log10 p5 2,40 · p50 3,37 · p95 4,10.
            return clamp((log10(variance + 1) - 2.0) / 2.2 * 10)
        }
        // Regiões mais nítidas: a medida fica maior que a da foto inteira (estimado em ~0,6 no log10).
        // Ponto de partida, ainda não calibrado com a distribuição real.
        return clamp((log10(variance + 1) - 2.6) / 2.2 * 10)
    }

    static func overallScore(
        aesthetics: Float, framing: Float, sharpness: Float, face: Float?, isUtility: Bool, rawAesthetics: Float
    ) -> Float {
        var overall: Float
        if let face {
            overall = 0.40 * aesthetics + 0.20 * framing + 0.15 * sharpness + 0.25 * face
        } else {
            overall = 0.55 * aesthetics + 0.25 * framing + 0.20 * sharpness
        }
        // O Vision marca como "utilitária" tanto capturas de tela quanto fotos reais tiradas para registro.
        // Só as de estética baixa levam o teto; as demais perdem um ponto.
        if isUtility { overall = rawAesthetics < 0.3 ? min(overall, 4) : overall - 1 }
        return overall
    }

    /// Enquadramento: parte de 10 e desconta problemas de posição, corte e inclinação.
    private static func framingScore(
        faces: [ScoredFace], salientRects: [CGRect], horizonDegrees: Double?, notes: inout [String]
    ) -> Float {
        var score: Float = 10
        let edge: CGFloat = 0.015

        if let degrees = horizonDegrees, abs(degrees) > 1, abs(degrees) < 15 {
            score -= min(3, Float(abs(degrees) - 1) * 0.6)
            if abs(degrees) >= 2 {
                notes.append("Horizonte inclinado (\(abs(degrees).formatted(.number.precision(.fractionLength(1))))°)")
            }
        }

        let subject: CGRect
        if !faces.isEmpty {
            // Aumenta a caixa de cada rosto para cobrir a cabeça inteira.
            let heads = faces.map { $0.rect.insetBy(dx: -$0.rect.width * 0.15, dy: -$0.rect.height * 0.2) }
            subject = heads.dropFirst().reduce(heads[0]) { $0.union($1) }

            let cut = faces.filter {
                $0.rect.minX < edge || $0.rect.maxX > 1 - edge || $0.rect.minY < edge || $0.rect.maxY > 1 - edge
            }.count
            if cut > 0 {
                score -= min(5, 3.5 * Float(cut))
                notes.append(cut == 1 ? "Rosto cortado pela borda" : "Rostos cortados pela borda")
            }

            let largest = faces.map(\.rect.height).max() ?? 0
            if largest < 0.06 {
                score -= 1.5
                notes.append("Rostos pequenos na cena")
            }

            // Rostos na metade de baixo deixam espaço vazio demais em cima.
            let centerY = faces.reduce(0) { $0 + $1.rect.midY } / CGFloat(faces.count)
            if centerY > 0.6 {
                score -= min(3, Float(centerY - 0.6) * 12)
                notes.append("Muito espaço acima do rosto")
            }
        } else if let first = salientRects.first {
            subject = salientRects.dropFirst().reduce(first) { $0.union($1) }
            let small = subject.width * subject.height < 0.5
            let touching = [subject.minX < edge, subject.maxX > 1 - edge, subject.minY < edge, subject.maxY > 1 - edge]
                .filter { $0 }.count
            if small, touching > 0 {
                score -= 1.0 * Float(touching)
                notes.append("Assunto muito perto da borda")
            }
        } else {
            return clamp(min(score, 6))
        }

        // Posição horizontal: perto do centro ou de um dos terços.
        let offset = [1.0 / 3, 0.5, 2.0 / 3].map { abs(subject.midX - $0) }.min() ?? 0
        if offset > 0.05 {
            score -= min(3, Float(offset) * 18)
            notes.append("Assunto descentralizado")
        }

        return clamp(score)
    }

    /// Variância do laplaciano nas regiões mais nítidas de uma versão reduzida em tons de cinza.
    /// A foto é dividida em blocos e conta a média do oitavo mais nítido: o que está em foco
    /// define a nota, e o que está desfocado (fundo, primeiro plano) não desconta.
    private static func peakLaplacianVariance(_ image: RGBAImage) -> Float {
        let step = max(1, max(image.width, image.height) / 512)
        let width = image.width / step, height = image.height / step
        guard width > 2, height > 2 else { return 0 }

        var gray = [Float](repeating: 0, count: width * height)
        image.pixels.withUnsafeBufferPointer { source in
            gray.withUnsafeMutableBufferPointer { target in
                for y in 0..<height {
                    for x in 0..<width {
                        let offset = (y * step * image.width + x * step) * 4
                        target[y * width + x] = 0.299 * Float(source[offset])
                            + 0.587 * Float(source[offset + 1]) + 0.114 * Float(source[offset + 2])
                    }
                }
            }
        }

        // Blocos de 1/8 do lado maior (64 px em uma imagem de 512).
        let cell = max(8, max(width, height) / 8)
        let columns = max(1, (width - 2) / cell), rows = max(1, (height - 2) / cell)
        var variances: [Float] = []
        variances.reserveCapacity(columns * rows)
        gray.withUnsafeBufferPointer { g in
            for row in 0..<rows {
                for column in 0..<columns {
                    let x0 = 1 + column * cell, y0 = 1 + row * cell
                    let x1 = min(width - 1, x0 + cell), y1 = min(height - 1, y0 + cell)
                    guard x1 > x0, y1 > y0 else { continue }
                    var sum: Float = 0, sumSquares: Float = 0
                    for y in y0..<y1 {
                        for x in x0..<x1 {
                            let i = y * width + x
                            let value = g[i - 1] + g[i + 1] + g[i - width] + g[i + width] - 4 * g[i]
                            sum += value
                            sumSquares += value * value
                        }
                    }
                    let count = Float((x1 - x0) * (y1 - y0))
                    let mean = sum / count
                    variances.append(sumSquares / count - mean * mean)
                }
            }
        }
        guard !variances.isEmpty else { return 0 }
        variances.sort(by: >)
        let top = variances.prefix(max(1, variances.count / 8))
        return top.reduce(0, +) / Float(top.count)
    }

    private static func clamp(_ value: Float) -> Float {
        min(10, max(0, value))
    }
}
