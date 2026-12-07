import AppKit
import Photos
import Security

/// Ajustes sugeridos pelo Claude, em pontos de −100 a 100.
struct SuggestedAdjustments: Codable, Equatable {
    var exposure: Int
    var contrast: Int
    var highlights: Int
    var shadows: Int
    var saturation: Int
    var vibrance: Int
    var temperature: Int
    var tint: Int
    var sharpness: Int
    var vignette: Int
    /// Ausente em sugestões salvas por versões anteriores.
    var fill: Int?
    var clarity: Int?
    var shine: Int?
    var reason: String

    var adjustments: Adjustments {
        func unit(_ points: Int) -> Double { Double(points) / 100 }
        return Adjustments(
            exposure: unit(exposure), contrast: unit(contrast), highlights: unit(highlights), shadows: unit(shadows),
            saturation: unit(saturation), vibrance: unit(vibrance), temperature: unit(temperature), tint: unit(tint),
            sharpness: unit(sharpness), vignette: unit(vignette), fill: unit(fill ?? 0),
            clarity: unit(clarity ?? 0), shine: unit(shine ?? 0)
        ).clamped()
    }

    static let guidance = """
    Ajustes de edição: valores em pontos de -100 a 100, onde 0 significa não mexer. \
    exposure: 100 equivale a +2 pontos de luz (25 já é meio ponto). contrast. \
    highlights: só de -100 a 0, negativo recupera áreas estouradas. shadows: positivo abre as sombras. \
    saturation. vibrance: como saturação, mas poupa a pele. temperature: positivo esquenta, negativo esfria. \
    tint: positivo puxa para o magenta, negativo para o verde. sharpness e vignette: de 0 a 100. \
    fill: de 0 a 100, clareia só as regiões escuras da foto (pessoas contra a luz, palco) sem mexer nas claras; \
    quando só uma parte da foto está escura, prefira fill a exposure ou shadows, que clareiam tudo e lavam o fundo. \
    clarity: de 0 a 100, contraste local que dá volume e profundidade a rostos e texturas sem endurecer a foto toda. \
    shine: de 0 a 100, atenua o brilho da pele (testa, nariz, bochechas) só dentro dos rostos; em foto sem rosto não faz nada. \
    vignette escurece as bordas em volta do rosto ou do assunto principal, não do centro da imagem. \
    Todos os ajustes valem para a foto inteira, exceto fill, shine e vignette; não há pincel nem retoque por região. \
    Seja contido: a maioria das fotos pede valores entre -30 e 30, e muitas só precisam de dois ou três ajustes. \
    Preserve tons de pele naturais e não tente compensar o que edição não resolve (foco, tremido).
    """

    static let schema: [String: Any] = {
        var properties: [String: Any] = [:]
        let names = ["exposure", "contrast", "highlights", "shadows", "saturation", "vibrance", "temperature", "tint", "sharpness", "vignette", "fill", "clarity", "shine"]
        for name in names { properties[name] = ["type": "integer"] }
        properties["reason"] = ["type": "string", "description": "O que os ajustes corrigem, em uma ou duas frases"]
        return [
            "type": "object", "properties": properties,
            "required": names + ["reason"], "additionalProperties": false,
        ]
    }()
}

/// Crítica de uma foto feita pelo Claude. Notas de 0 a 10.
struct PhotoCritique: Codable, Equatable {
    struct Crop: Codable, Equatable {
        var recommended: Bool
        /// Retângulo normalizado (0–1), origem no canto superior esquerdo.
        var x: Double
        var y: Double
        var width: Double
        var height: Double
        var reason: String

        /// O retângulo, se for utilizável.
        var rect: CGRect? {
            let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
            let rect = CGRect(x: x, y: y, width: width, height: height).intersection(unit)
            guard recommended, rect.width >= 0.2, rect.height >= 0.2, rect.width * rect.height < 0.97 else { return nil }
            return rect
        }
    }

    var overall: Double
    var composition: Double
    var lighting: Double
    var moment: Double
    var summary: String
    var strengths: [String]
    var improvements: [String]
    /// O que melhoraria a foto mas os controles do app não fazem. Ausente em críticas antigas.
    var beyond: [String]?
    var crop: Crop
    /// Ausente em críticas salvas por versões anteriores.
    var adjustments: SuggestedAdjustments?
}

/// O idioma em que o app está sendo exibido, para o Claude responder no mesmo.
enum AppLanguage {
    static var isPortuguese: Bool {
        Bundle.main.preferredLocalizations.first?.hasPrefix("pt") ?? true
    }

    /// Frase para os prompts (que são sempre escritos em português).
    static var claudeInstruction: String {
        isPortuguese
            ? "Escreva em português do Brasil."
            : "Escreva todos os textos da resposta em inglês (English), embora estas instruções estejam em português."
    }

    static var claudeName: String { isPortuguese ? "português do Brasil" : "inglês (English)" }
}

enum ClaudeError: LocalizedError {
    case missingKey
    case imageUnavailable
    case refused(category: String?)
    case http(status: Int, message: String)
    case badResponse

    var errorDescription: String? {
        switch self {
        case .missingKey: String(localized: "Adicione sua chave da API da Anthropic nos Ajustes do Curador.")
        case .imageUnavailable: String(localized: "Não foi possível preparar a foto para envio.")
        case .refused(let category):
            category.map { String(localized: "O Claude recusou este pedido (categoria: \($0)). Tente de novo.") }
                ?? String(localized: "O Claude recusou este pedido. Tente de novo.")
        case .http(let status, let message):
            switch status {
            case 401: String(localized: "A chave da API não foi aceita. Confira a chave nos Ajustes.")
            case 429: String(localized: "Limite de uso da API atingido. Tente de novo em instantes.")
            case 500...: String(localized: "O serviço da Anthropic está indisponível no momento. Tente de novo em instantes.")
            default: String(localized: "Erro da API (\(status)): \(message)")
            }
        case .badResponse: String(localized: "A resposta do Claude veio em um formato inesperado. Tente de novo.")
        }
    }
}

/// Chave da API guardada no Keychain do macOS.
enum APIKeyStore {
    private static let service = "app.curador.Curador.anthropic"
    private static let account = "api-key"

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    static func read() -> String? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            if status != errSecItemNotFound { Diagnostics.log("leitura da chave no Keychain falhou: status \(status)") }
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func save(_ key: String) -> Bool {
        SecItemDelete(query as CFDictionary)
        var item = query
        item[kSecValueData as String] = Data(key.utf8)
        let status = SecItemAdd(item as CFDictionary, nil)
        if status != errSecSuccess { Diagnostics.log("gravação da chave no Keychain falhou: status \(status)") }
        return status == errSecSuccess
    }

    static func delete() {
        SecItemDelete(query as CFDictionary)
    }
}

/// Chamada à API de mensagens da Anthropic com saída estruturada (JSON que segue um esquema).
enum ClaudeAPI {
    static let model = "claude-opus-5-5"
    private static let endpoint = URL(string: "https://api.anthropic.com/v1/messages")!

    static func image(_ jpeg: Data) -> [String: Any] {
        ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": jpeg.base64EncodedString()]]
    }

    /// Envia um pedido e devolve o JSON da resposta, já validado pelo esquema no servidor.
    static func complete(system: String, content: [[String: Any]], schema: [String: Any], apiKey: String) async throws -> Data {
        let body: [String: Any] = [
            "model": model,
            "max_tokens": 16000,
            "system": system,
            "output_config": [
                "effort": "medium",
                "format": ["type": "json_schema", "schema": schema],
            ],
            // Se o modelo principal recusar por política, a API tenta de novo em um modelo alternativo.
            "fallbacks": "default",
            "messages": [["role": "user", "content": content]],
        ]

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 300
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
        request.setValue("server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: request)
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard let http = response as? HTTPURLResponse else { throw ClaudeError.badResponse }
        guard http.statusCode == 200 else {
            let message = (object?["error"] as? [String: Any])?["message"] as? String ?? ""
            throw ClaudeError.http(status: http.statusCode, message: message)
        }
        guard let object else { throw ClaudeError.badResponse }
        if object["stop_reason"] as? String == "refusal" {
            let details = object["stop_details"] as? [String: Any]
            let category = details?["category"] as? String
            Diagnostics.log("recusa do Claude: modelo=\(object["model"] as? String ?? "?") categoria=\(category ?? "nenhuma") explicacao=\(details?["explanation"] as? String ?? "-")")
            throw ClaudeError.refused(category: category)
        }
        if let stop = object["stop_reason"] as? String, stop != "end_turn" {
            Diagnostics.log("resposta do Claude terminou com stop_reason=\(stop)")
        }

        // O raciocínio vem em blocos próprios. Pode haver mais de um bloco de texto; vale o que for JSON.
        let blocks = object["content"] as? [[String: Any]] ?? []
        let texts = blocks.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }
        guard let text = texts.last(where: { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) != nil }) else {
            Diagnostics.log("resposta sem JSON: stop_reason=\(object["stop_reason"] as? String ?? "?") blocos=\(blocks.compactMap { $0["type"] as? String }) texto=\(texts.joined(separator: " | ").prefix(600))")
            throw ClaudeError.badResponse
        }
        Diagnostics.log("resposta do Claude (\(object["model"] as? String ?? "?"), \(text.count) caracteres)")
        return Data(text.utf8)
    }
}

/// Pede ao Claude uma crítica da foto, com saída estruturada.
/// Só uma cópia reduzida da imagem sai do Mac, e apenas quando o usuário pede.
enum ClaudeCritic {
    static let model = ClaudeAPI.model

    private static let systemPrompt = """
    Você é um crítico de fotografia avaliando fotos pessoais e de família para ajudar a escolher as melhores \
    para um álbum. Seja honesto e calibrado: 5 é uma foto comum, 7 é boa, 9 ou mais é excepcional. \
    Avalie composição e enquadramento, luz e cor, e o momento (expressões, emoção, espontaneidade). \
    Não identifique pessoas. Escreva de forma direta e curta. \(AppLanguage.claudeInstruction)

    Para o corte: use coordenadas normalizadas de 0 a 1 com origem no canto superior esquerdo da imagem. \
    Só recomende corte se ele melhorar claramente o enquadramento sem cortar pessoas; caso contrário, \
    devolva recommended=false com o retângulo da imagem inteira (0, 0, 1, 1).
    As suas sugestões são aplicadas pelo app exatamente como você as devolver em adjustments e crop. Por isso, \
    em improvements liste só o que você de fato fez nesses campos, em palavras simples (ex.: "vinheta leve em volta \
    do rosto" se vignette > 0). O que melhoraria a foto mas esses controles não alcançam (retoque de objetos, \
    desfoque de fundo, foco, expressão) vai em beyond, e não em improvements.

    \(SuggestedAdjustments.guidance)
    """

    private static let refinePrompt = """
    Você é um editor de fotografia revisando uma edição. A primeira imagem é a foto original; a segunda é o \
    resultado com os ajustes atuais, informados em texto. Avalie o resultado: está natural? a pele está boa? \
    há áreas estouradas ou sombras fechadas? Devolva os valores finais corrigidos (valores completos, não a diferença). \
    Se o resultado já está bom, devolva os mesmos valores. \(AppLanguage.claudeInstruction)

    \(SuggestedAdjustments.guidance)
    """

    private static let schema: [String: Any] = {
        func number(_ description: String) -> [String: Any] { ["type": "number", "description": description] }
        func list(_ description: String) -> [String: Any] {
            ["type": "array", "items": ["type": "string"], "description": description]
        }
        let crop: [String: Any] = [
            "type": "object",
            "properties": [
                "recommended": ["type": "boolean"],
                "x": number("Borda esquerda, de 0 a 1"),
                "y": number("Borda superior, de 0 a 1"),
                "width": number("Largura, de 0 a 1"),
                "height": number("Altura, de 0 a 1"),
                "reason": ["type": "string", "description": "Por que cortar (ou por que não), em uma frase"],
            ],
            "required": ["recommended", "x", "y", "width", "height", "reason"],
            "additionalProperties": false,
        ]
        return [
            "type": "object",
            "properties": [
                "overall": number("Nota geral, de 0 a 10"),
                "composition": number("Composição e enquadramento, de 0 a 10"),
                "lighting": number("Luz e cor, de 0 a 10"),
                "moment": number("Momento e expressões, de 0 a 10"),
                "summary": ["type": "string", "description": "Avaliação em uma ou duas frases"],
                "strengths": list("Até três pontos fortes"),
                "improvements": list("Até três melhorias que você aplicou em adjustments ou crop"),
                "beyond": list("Até duas melhorias fora do alcance dos controles; lista vazia se não houver"),
                "crop": crop,
                "adjustments": SuggestedAdjustments.schema,
            ],
            "required": ["overall", "composition", "lighting", "moment", "summary", "strengths", "improvements", "beyond", "crop", "adjustments"],
            "additionalProperties": false,
        ]
    }()

    static func critique(_ asset: PHAsset) async throws -> PhotoCritique {
        guard let key = APIKeyStore.read(), !key.isEmpty else { throw ClaudeError.missingKey }
        guard let jpeg = await jpegData(for: asset) else { throw ClaudeError.imageUnavailable }
        return try await critique(jpeg: jpeg, apiKey: key)
    }

    static func critique(jpeg: Data, apiKey: String) async throws -> PhotoCritique {
        let text = try await ClaudeAPI.complete(
            system: systemPrompt,
            content: [ClaudeAPI.image(jpeg), ["type": "text", "text": "Avalie esta foto."]],
            schema: schema, apiKey: apiKey
        )
        guard var critique = try? JSONDecoder().decode(PhotoCritique.self, from: text) else {
            throw ClaudeError.badResponse
        }
        // O esquema não aceita limites numéricos; garante a faixa aqui.
        func clamp(_ value: Double) -> Double { min(10, max(0, value)) }
        critique.overall = clamp(critique.overall)
        critique.composition = clamp(critique.composition)
        critique.lighting = clamp(critique.lighting)
        critique.moment = clamp(critique.moment)
        return critique
    }

    /// Mostra ao Claude o original e o resultado atual, e recebe os ajustes corrigidos.
    static func refine(original: Data, adjusted: Data, current: Adjustments, apiKey: String? = nil) async throws -> SuggestedAdjustments {
        guard let key = apiKey ?? APIKeyStore.read(), !key.isEmpty else { throw ClaudeError.missingKey }
        let values = Adjustments.parameters.map { "\($0.id) \(Int((current[keyPath: $0.keyPath] * 100).rounded()))" }
            .joined(separator: ", ")
        let data = try await ClaudeAPI.complete(
            system: refinePrompt,
            content: [
                ["type": "text", "text": "Original:"], ClaudeAPI.image(original),
                ["type": "text", "text": "Resultado com os ajustes atuais (\(values)):"], ClaudeAPI.image(adjusted),
            ],
            schema: SuggestedAdjustments.schema, apiKey: key
        )
        guard let result = try? JSONDecoder().decode(SuggestedAdjustments.self, from: data) else {
            throw ClaudeError.badResponse
        }
        return result
    }

    /// Cópia reduzida da foto em JPEG, para envio.
    static func jpegData(for asset: PHAsset, maxDimension: CGFloat = 1568) async -> Data? {
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = true
        let image: CGImage? = await withCheckedContinuation { continuation in
            PHImageManager.default().requestImage(
                for: asset, targetSize: CGSize(width: maxDimension, height: maxDimension),
                contentMode: .aspectFit, options: options
            ) { image, _ in
                continuation.resume(returning: image?.cgImage(forProposedRect: nil, context: nil, hints: nil))
            }
        }
        guard let image else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.85])
    }
}
