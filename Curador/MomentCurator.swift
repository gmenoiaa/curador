import Accelerate
import Photos
import Vision

/// Escolhe o melhor conjunto de fotos de um momento: boas, variadas e que cubram
/// as pessoas e o decorrer do evento, sem repetir a mesma cena.
enum MomentCurator {
    struct Candidate {
        let id: String
        let date: Date
        /// Nota local, de 0 a 10.
        let score: Float
        let faceCount: Int
        let people: Set<Int64>
        /// Vetor de aparência normalizado.
        let print: [Float]
    }

    private enum Kind: Hashable {
        case scenery, portrait, smallGroup, bigGroup

        init(faceCount: Int) {
            switch faceCount {
            case 0: self = .scenery
            case 1: self = .portrait
            case 2...3: self = .smallGroup
            default: self = .bigGroup
            }
        }
    }

    /// Acima disso duas fotos contam como a mesma cena. Com 0,82 cenas diferentes do mesmo lugar se fundiam.
    private static let sameSceneSimilarity: Float = 0.9

    /// Quantas fotos sugerir para um momento com `count` fotos.
    static func targetSize(for count: Int) -> Int {
        min(30, max(6, Int((Double(count).squareRoot() * 1.6).rounded())))
    }

    /// Retorna os identificadores escolhidos, em ordem cronológica.
    static func select(_ candidates: [Candidate], target: Int) -> [String] {
        let ordered = candidates.sorted { $0.date < $1.date }
        guard !ordered.isEmpty else { return [] }

        // 1. Cenas repetidas (rajadas, várias tentativas da mesma foto) viram um grupo;
        //    fica a melhor de cada, e grupos grandes ganham um pequeno bônus (a cena importava).
        var groups: [[Int]] = []
        var leaders: [[Float]] = []
        for (index, candidate) in ordered.enumerated() {
            if let match = leaders.indices.max(by: { dot(leaders[$0], candidate.print) < dot(leaders[$1], candidate.print) }),
               dot(leaders[match], candidate.print) >= sameSceneSimilarity {
                groups[match].append(index)
            } else {
                groups.append([index])
                leaders.append(candidate.print)
            }
        }
        struct Representative {
            let candidate: Candidate
            let base: Float
        }
        let representatives: [Representative] = groups.map { members in
            let best = members.max { ordered[$0].score < ordered[$1].score }!
            let bonus = min(0.15, 0.05 * log2(Float(members.count)))
            return Representative(candidate: ordered[best], base: ordered[best].score / 10 + bonus)
        }

        // 2. Escolha gulosa: a cada passo entra a foto que mais acrescenta ao conjunto.
        let duration = max(1, ordered.last!.date.timeIntervalSince(ordered.first!.date))
        var remaining = Array(representatives.indices)
        var chosen: [Int] = []
        var coveredPeople: Set<Int64> = []
        var kindCounts: [Kind: Int] = [:]

        while chosen.count < target, !remaining.isEmpty {
            var bestIndex = remaining[0]
            var bestGain = -Float.infinity
            for index in remaining {
                let item = representatives[index]
                var gain = item.base

                // Diferente do que já entrou.
                let similarity = chosen.map { dot(representatives[$0].candidate.print, item.candidate.print) }.max() ?? 0
                gain += 0.35 * (1 - max(0, similarity))

                // Traz alguém que ainda não apareceu.
                let newPeople = item.candidate.people.subtracting(coveredPeople).count
                gain += 0.25 * min(1, Float(newPeople) / 2)

                // Cobre um trecho do evento ainda sem fotos.
                let nearest = chosen.map { abs(representatives[$0].candidate.date.timeIntervalSince(item.candidate.date)) }.min() ?? duration
                gain += 0.2 * Float(min(1, nearest / (duration * 0.25)))

                // Equilibra paisagem, retrato e grupo.
                let kind = Kind(faceCount: item.candidate.faceCount)
                gain += 0.15 * (1 - Float(kindCounts[kind] ?? 0) / Float(chosen.count + 1))

                if gain > bestGain {
                    bestGain = gain
                    bestIndex = index
                }
            }

            let pick = representatives[bestIndex]
            // Não completa o conjunto com fotos fracas.
            if chosen.count >= 6, pick.candidate.score < 4.5 { break }
            chosen.append(bestIndex)
            remaining.removeAll { $0 == bestIndex }
            coveredPeople.formUnion(pick.candidate.people)
            kindCounts[Kind(faceCount: pick.candidate.faceCount), default: 0] += 1
        }

        return chosen.map { representatives[$0].candidate }.sorted { $0.date < $1.date }.map(\.id)
    }

    private static func dot(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var result: Float = 0
        vDSP_dotpr(a, 1, b, 1, &result, vDSP_Length(a.count))
        return result
    }

    /// Calcula o vetor de aparência das fotos que ainda não têm, em paralelo.
    /// Roda em filas do GCD porque o Vision bloqueia a thread (ver `FaceIndexer`).
    static func featurePrints(for assets: [PHAsset]) async -> [String: [Float]] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var results: [String: [Float]] = [:]
                let lock = NSLock()
                DispatchQueue.concurrentPerform(iterations: assets.count) { index in
                    let asset = assets[index]
                    guard let vector = featurePrint(asset) else { return }
                    lock.lock()
                    results[asset.localIdentifier] = vector
                    lock.unlock()
                }
                continuation.resume(returning: results)
            }
        }
    }

    private static func featurePrint(_ asset: PHAsset) -> [Float]? {
        autoreleasepool {
            let options = PHImageRequestOptions()
            options.isSynchronous = true
            options.deliveryMode = .highQualityFormat
            options.resizeMode = .fast
            options.isNetworkAccessAllowed = false
            var image: CGImage?
            PHImageManager.default().requestImage(
                for: asset, targetSize: CGSize(width: 512, height: 512), contentMode: .aspectFit, options: options
            ) { result, _ in
                image = result?.cgImage(forProposedRect: nil, context: nil, hints: nil)
            }
            guard let image else { return nil }

            let request = VNGenerateImageFeaturePrintRequest()
            try? VNImageRequestHandler(cgImage: image).perform([request])
            guard let observation = request.results?.first, observation.elementType == .float else { return nil }
            var vector = observation.data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            FaceGeometry.normalize(&vector)
            return vector
        }
    }
}
