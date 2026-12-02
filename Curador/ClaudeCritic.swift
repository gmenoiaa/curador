import AppKit
import Photos
import Security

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
    var crop: Crop
}

enum ClaudeError: LocalizedError {
    case missingKey
    case imageUnavailable
    case refused
    case http(status: Int, message: String)
    case badResponse

    var errorDescription: String? {
        switch self {
        case .missingKey: "Adicione sua chave da API da Anthropic nos Ajustes do Curador."
        case .imageUnavailable: "Não foi possível preparar a foto para envio."
        case .refused: "O Claude não pôde avaliar esta foto."
        case .http(let status, let message):
            switch status {
            case 401: "A chave da API não foi aceita. Confira a chave nos Ajustes."
            case 429: "Limite de uso da API atingido. Tente de novo em instantes."
            case 500...: "O serviço da Anthropic está indisponível no momento. Tente de novo em instantes."
            default: "Erro da API (\(status)): \(message)"
            }
        case .badResponse: "A resposta do Claude veio em um formato inesperado."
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
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func save(_ key: String) -> Bool {
        SecItemDelete(query as CFDictionary)
        var item = query
        item[kSecValueData as String] = Data(key.utf8)
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    static func delete() {
        SecItemDelete(query as CFDictionary)
    }
}

/// Pede ao Claude uma crítica da foto, com saída estruturada.
/// Só uma cópia reduzida da imagem sai do Mac, e apenas quando o usuário pede.
enum ClaudeCritic {
    static let model = "claude-opus-5-5"
    private static let endpoint = URL(string: "https://api.anthropic.com/v1/messages")!
    private static let maxDimension: CGFloat = 1568

    private static let systemPrompt = """
    Você é um crítico de fotografia avaliando fotos pessoais e de família para ajudar a escolher as melhores \
    para um álbum. Seja honesto e calibrado: 5 é uma foto comum, 7 é boa, 9 ou mais é excepcional. \
    Avalie composição e enquadramento, luz e cor, e o momento (expressões, emoção, espontaneidade). \
    Não identifique pessoas. Escreva em português do Brasil, de forma direta e curta.

    Para o corte: use coordenadas normalizadas de 0 a 1 com origem no canto superior esquerdo da imagem. \
    Só recomende corte se ele melhorar claramente o enquadramento sem cortar pessoas; caso contrário, \
    devolva recommended=false com o retângulo da imagem inteira (0, 0, 1, 1).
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
                "improvements": list("Até três sugestões de melhoria na edição"),
                "crop": crop,
            ],
            "required": ["overall", "composition", "lighting", "moment", "summary", "strengths", "improvements", "crop"],
            "additionalProperties": false,
        ]
    }()

    static func critique(_ asset: PHAsset) async throws -> PhotoCritique {
        guard let key = APIKeyStore.read(), !key.isEmpty else { throw ClaudeError.missingKey }
        guard let jpeg = await jpegData(for: asset) else { throw ClaudeError.imageUnavailable }
        return try await critique(jpeg: jpeg, apiKey: key)
    }

    static func critique(jpeg: Data, apiKey: String) async throws -> PhotoCritique {
        let body: [String: Any] = [
            "model": model,
            "max_tokens": 16000,
            "system": systemPrompt,
            "output_config": [
                "effort": "medium",
                "format": ["type": "json_schema", "schema": schema],
            ],
            // Se o modelo principal recusar por política, a API tenta de novo em um modelo alternativo.
            "fallbacks": "default",
            "messages": [[
                "role": "user",
                "content": [
                    ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": jpeg.base64EncodedString()]],
                    ["type": "text", "text": "Avalie esta foto."],
                ],
            ]],
        ]

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 180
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
        if object["stop_reason"] as? String == "refusal" { throw ClaudeError.refused }

        // O raciocínio vem em blocos próprios; o JSON está no primeiro bloco de texto.
        let blocks = object["content"] as? [[String: Any]] ?? []
        guard let text = blocks.first(where: { $0["type"] as? String == "text" })?["text"] as? String,
              var critique = try? JSONDecoder().decode(PhotoCritique.self, from: Data(text.utf8)) else {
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

    /// Cópia reduzida da foto em JPEG, para envio.
    static func jpegData(for asset: PHAsset) async -> Data? {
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
