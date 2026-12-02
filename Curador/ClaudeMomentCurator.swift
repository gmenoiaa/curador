import Foundation

/// Curadoria de um momento feita pelo Claude: o conjunto que conta a história, com título e motivos.
struct MomentCuration: Codable, Equatable {
    struct Pick: Codable, Equatable {
        let assetID: String
        let reason: String
        /// Correção desta foto para o conjunto ficar uniforme, em pontos de −100 a 100.
        var exposure: Int?
        var temperature: Int?
    }

    let title: String
    let summary: String
    /// Na ordem em que o Claude sugere ver as fotos.
    let picks: [Pick]
    let coverID: String
    /// Estilo de tratamento para o álbum inteiro (ausente em curadorias antigas).
    var styleID: String?
    var styleReason: String?

    var style: PhotoStyle? { PhotoStyle.named(styleID) }

    /// Ajustes de uma foto escolhida: o estilo do álbum mais a correção individual dela.
    func treatment(for assetID: String) -> Adjustments? {
        guard let style, let pick = picks.first(where: { $0.assetID == assetID }) else { return nil }
        let correction = Adjustments(
            exposure: Double(pick.exposure ?? 0) / 100, temperature: Double(pick.temperature ?? 0) / 100
        )
        return style.adjustments + correction
    }
}

enum ClaudeMomentCurator {
    /// Uma foto candidata, já reduzida, com o que o app sabe sobre ela.
    struct Entry {
        let assetID: String
        let jpeg: Data
        let time: Date
        let people: [String]
        let localScore: Float
    }

    struct Context {
        let place: String?
        let dateText: String
        let isTrip: Bool
        /// O que o dono escreveu sobre a ocasião, se escreveu.
        var occasion = ""
        let totalPhotos: Int
        let minimum: Int
        let maximum: Int
    }

    private static let systemPrompt = """
    Você é um editor de fotografia montando um álbum de um momento da vida de uma família \
    (uma festa, um passeio, uma viagem). Você recebe fotos candidatas, já filtradas de repetições, \
    numeradas e em ordem cronológica, com horário, pessoas presentes (nomes dados pelo dono) e uma nota técnica local.

    Escolha o conjunto que melhor conta a história do momento. Pense no conjunto, não em fotos isoladas:
    - as fotos devem conversar entre si: abrir situando o lugar ou a ocasião, mostrar as pessoas e os \
    acontecimentos, e fechar bem;
    - varie planos (aberto, grupo, retrato, detalhe) e evite duas fotos que digam a mesma coisa;
    - dê espaço a todas as pessoas importantes do momento, sem deixar alguém de fora por acaso;
    - prefira expressão e emoção a perfeição técnica; a nota local é só um apoio;
    - deixe de fora fotos fracas mesmo que isso reduza o conjunto.

    Não tente identificar quem são as pessoas além dos nomes fornecidos. Escreva em português do Brasil. \
    O título deve ser curto (até 5 palavras), dizer a ocasião ou o lugar, e não incluir a data.

    Escolha também um único estilo de tratamento para o álbum inteiro, para as fotos terem a mesma cara:
    \(PhotoStyle.all.map { "\($0.id) (\($0.summary.lowercased()))" }.joined(separator: "; ")).
    Para cada foto escolhida, dê só a correção individual que a deixa coerente com as outras: exposure \
    (pontos de -100 a 100; 25 já é meio ponto de luz; 0 se a luz já está boa) e temperature (positivo \
    esquenta, negativo esfria; 0 se a cor já combina com o conjunto). Seja contido: valores entre -30 e 30.
    """

    private static let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "title": ["type": "string", "description": "Título curto do álbum, sem data"],
            "summary": ["type": "string", "description": "O que é este momento e como o conjunto conta a história, em duas ou três frases"],
            "picks": [
                "type": "array",
                "description": "Fotos escolhidas, na ordem sugerida de leitura",
                "items": [
                    "type": "object",
                    "properties": [
                        "index": ["type": "integer", "description": "Número da foto candidata"],
                        "reason": ["type": "string", "description": "O papel desta foto no conjunto, em uma frase"],
                        "exposure": ["type": "integer", "description": "Correção de exposição desta foto, de -100 a 100"],
                        "temperature": ["type": "integer", "description": "Correção de temperatura desta foto, de -100 a 100"],
                    ],
                    "required": ["index", "reason", "exposure", "temperature"],
                    "additionalProperties": false,
                ],
            ],
            "cover": ["type": "integer", "description": "Número da foto que deve ser a capa; precisa estar entre as escolhidas"],
            "style": ["type": "string", "enum": PhotoStyle.all.map(\.id), "description": "Estilo de tratamento do álbum"],
            "style_reason": ["type": "string", "description": "Por que este estilo combina com o momento, em uma frase"],
        ],
        "required": ["title", "summary", "picks", "cover", "style", "style_reason"],
        "additionalProperties": false,
    ]

    private struct Response: Decodable {
        struct Pick: Decodable {
            let index: Int
            let reason: String
            let exposure: Int
            let temperature: Int
        }
        let title: String
        let summary: String
        let picks: [Pick]
        let cover: Int
        let style: String
        let style_reason: String
    }

    static func curate(_ entries: [Entry], context: Context, apiKey: String? = nil) async throws -> MomentCuration {
        guard let key = apiKey ?? APIKeyStore.read(), !key.isEmpty else { throw ClaudeError.missingKey }
        guard !entries.isEmpty else { throw ClaudeError.imageUnavailable }

        let time = DateFormatter()
        time.setLocalizedDateFormatFromTemplate(context.isTrip ? "d MMM HH:mm" : "HH:mm")

        var intro = "Momento: \(context.place.map { "\($0), " } ?? "")\(context.dateText)."
        if context.isTrip { intro += " É uma viagem de vários dias." }
        if !context.occasion.isEmpty { intro += " Ocasião, nas palavras do dono: “\(context.occasion)”." }
        intro += " O momento tem \(context.totalPhotos) fotos no total; abaixo estão \(entries.count) candidatas."
        intro += " Escolha entre \(context.minimum) e \(context.maximum) fotos."

        var content: [[String: Any]] = [["type": "text", "text": intro]]
        for (offset, entry) in entries.enumerated() {
            var label = "Foto \(offset + 1) — \(time.string(from: entry.time))"
            if !entry.people.isEmpty { label += " · pessoas: \(entry.people.joined(separator: ", "))" }
            label += " · nota local \(entry.localScore.formatted(.number.precision(.fractionLength(1))))"
            content.append(["type": "text", "text": label])
            content.append(ClaudeAPI.image(entry.jpeg))
        }

        let data = try await ClaudeAPI.complete(system: systemPrompt, content: content, schema: schema, apiKey: key)
        let response: Response
        do {
            response = try JSONDecoder().decode(Response.self, from: data)
        } catch {
            Diagnostics.log("curadoria: JSON não decodificou: \(error)")
            throw ClaudeError.badResponse
        }

        // Descarta números fora da lista e repetições.
        var seen: Set<Int> = []
        let picks = response.picks.compactMap { pick -> MomentCuration.Pick? in
            guard entries.indices.contains(pick.index - 1), seen.insert(pick.index).inserted else { return nil }
            return MomentCuration.Pick(
                assetID: entries[pick.index - 1].assetID, reason: pick.reason,
                exposure: max(-100, min(100, pick.exposure)), temperature: max(-100, min(100, pick.temperature))
            )
        }
        guard !picks.isEmpty else {
            Diagnostics.log("curadoria: nenhum índice válido em \(response.picks.map(\.index)) para \(entries.count) candidatas")
            throw ClaudeError.badResponse
        }
        let cover = seen.contains(response.cover) ? entries[response.cover - 1].assetID : picks[0].assetID
        return MomentCuration(
            title: response.title, summary: response.summary, picks: picks, coverID: cover,
            styleID: response.style, styleReason: response.style_reason
        )
    }
}
