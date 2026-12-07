import Accelerate
import Photos
import SwiftUI

/// Agrupamento incremental: cada rosto entra no grupo mais parecido, ou abre um grupo novo.
final class ClusterEngine {
    private let store: FaceStore
    private let threshold: Float
    private var clusters: [ClusterRecord]
    /// Centróides normalizados, um por linha, para comparar todos de uma vez.
    private var centroids: [Float] = []
    private var dimension = 0
    private var dirty: Set<Int> = []
    /// Distribuição da melhor similaridade de cada rosto (faixas de 0,05), para calibrar o limiar.
    private(set) var histogram = [Int](repeating: 0, count: 20)

    init(store: FaceStore, threshold: Float) {
        self.store = store
        self.threshold = threshold
        clusters = store.loadClusters()
        dimension = clusters.first?.sum.count ?? 0
        for cluster in clusters { centroids.append(contentsOf: Self.normalized(cluster.sum)) }
    }

    func assign(_ vector: [Float]) -> Int64 {
        if dimension == 0 { dimension = vector.count }
        guard vector.count == dimension else { return create(vector) }

        if !clusters.isEmpty {
            var similarities = [Float](repeating: 0, count: clusters.count)
            vDSP_mmul(centroids, 1, vector, 1, &similarities, 1,
                      vDSP_Length(clusters.count), 1, vDSP_Length(dimension))
            var best: Float = 0
            var bestIndex: vDSP_Length = 0
            vDSP_maxvi(similarities, 1, &best, &bestIndex, vDSP_Length(clusters.count))
            histogram[min(19, max(0, Int(best * 20)))] += 1
            if best >= threshold {
                let index = Int(bestIndex)
                vDSP_vadd(clusters[index].sum, 1, vector, 1, &clusters[index].sum, 1, vDSP_Length(dimension))
                clusters[index].count += 1
                let row = Self.normalized(clusters[index].sum)
                centroids.replaceSubrange(index * dimension..<(index + 1) * dimension, with: row)
                dirty.insert(index)
                return clusters[index].id
            }
        }
        return create(vector)
    }

    /// Grava no banco os grupos alterados desde a última chamada.
    func flush() {
        for index in dirty { store.updateCluster(clusters[index]) }
        dirty.removeAll()
    }

    private func create(_ vector: [Float]) -> Int64 {
        let id = store.insertCluster(sum: vector, count: 1)
        guard vector.count == dimension else { return id }
        clusters.append(ClusterRecord(id: id, sum: vector, count: 1))
        centroids.append(contentsOf: vector)
        return id
    }

    private static func normalized(_ vector: [Float]) -> [Float] {
        var copy = vector
        FaceGeometry.normalize(&copy)
        return copy
    }
}

/// Coordena a análise da biblioteca em segundo plano e expõe o progresso para a interface.
@MainActor
@Observable
final class FaceIndexer {
    let store: FaceStore

    private(set) var isRunning = false
    /// Fotos com nota.
    private(set) var processed = 0
    /// Fotos tentadas que não puderam ser lidas (em geral, só no iCloud).
    private(set) var failed = 0
    private(set) var faceCount = 0
    /// Fotos com nota cuja nitidez ainda vem da medida antiga (foto inteira).
    private(set) var outdated = 0
    private(set) var total = 0
    /// Muda sempre que pessoas ou grupos mudam; as telas observam para recarregar.
    private(set) var revision = 0

    private var task: Task<Void, Never>?

    /// Similaridade mínima (cosseno) para dois rostos caírem no mesmo grupo.
    static var similarityThreshold: Float {
        let stored = UserDefaults.standard.double(forKey: "clusterSimilarity")
        return stored > 0 ? Float(stored) : 0.5
    }

    init(store: FaceStore) {
        self.store = store
        refreshCounts()
    }

    func refreshCounts() {
        let counts = store.counts()
        processed = counts.assets
        failed = counts.failed
        faceCount = counts.faces
        outdated = counts.outdated
    }

    func touch() { revision += 1 }

    func pause() {
        task?.cancel()
    }

    func reset() {
        guard !isRunning else { return }
        store.reset()
        refreshCounts()
        touch()
    }

    /// Se a análise pode baixar do iCloud as fotos que não estão no Mac (Ajustes; ligado por padrão).
    static var downloadsFromCloud: Bool {
        UserDefaults.standard.object(forKey: "downloadForAnalysis") as? Bool ?? true
    }

    /// `retryFailed` inclui as fotos que já foram tentadas e não puderam ser lidas.
    /// `refreshOutdated` refaz a nota das fotos medidas com a nitidez antiga.
    func start(photos: PHFetchResult<PHAsset>, retryFailed: Bool = false, refreshOutdated: Bool = false) {
        guard !isRunning else { return }
        isRunning = true
        total = photos.count
        let store = store
        let threshold = Self.similarityThreshold
        let allowNetwork = Self.downloadsFromCloud

        task = Task.detached(priority: .utility) { [weak self] in
            // Cada foto precisa de duas coisas: rostos indexados e nota. Só refaz o que falta.
            let facesDone = store.processedAssetIDs(includingFailed: !retryFailed)
            let scoresDone = store.scoredAssetIDs(includingFailed: !retryFailed)
            let stale = refreshOutdated ? store.outdatedSharpnessAssetIDs() : []
            var pending: [(asset: PHAsset, needFaces: Bool)] = []
            photos.enumerateObjects { asset, _, _ in
                let id = asset.localIdentifier
                let needFaces = !facesDone.contains(id)
                if needFaces || !scoresDone.contains(id) || stale.contains(id) { pending.append((asset, needFaces)) }
            }
            // As mais recentes primeiro: são as que mais interessam enquanto o resto é refeito.
            if refreshOutdated {
                pending.sort { ($0.asset.creationDate ?? .distantPast) > ($1.asset.creationDate ?? .distantPast) }
            }

            let engine = ClusterEngine(store: store, threshold: threshold)
            guard let embedder = try? SFaceEmbedder() else {
                Diagnostics.log("não foi possível carregar o modelo SFace")
                await MainActor.run { self?.isRunning = false }
                return
            }
            let chunkSize = min(6, max(2, ProcessInfo.processInfo.activeProcessorCount / 2))
            var index = 0
            var batches = 0

            while index < pending.count, !Task.isCancelled {
                let chunk = Array(pending[index..<min(index + chunkSize, pending.count)])
                index += chunk.count

                // O Vision bloqueia a thread enquanto trabalha; por isso roda em filas do GCD,
                // fora do pool de concorrência do Swift (onde isso causa travamento).
                let results: [(String, Bool, PhotoAnalysis?)] = await withCheckedContinuation { continuation in
                    DispatchQueue.global(qos: .utility).async {
                        var collected = [(String, Bool, PhotoAnalysis?)](repeating: ("", false, nil), count: chunk.count)
                        let lock = NSLock()
                        DispatchQueue.concurrentPerform(iterations: chunk.count) { position in
                            let item = chunk[position]
                            let analysis = FaceAnalyzer.analyze(
                                item.asset, embedder: embedder, needFaces: item.needFaces, allowNetwork: allowNetwork
                            )
                            lock.lock()
                            collected[position] = (item.asset.localIdentifier, item.needFaces, analysis)
                            lock.unlock()
                        }
                        continuation.resume(returning: collected)
                    }
                }

                var newFaces = 0
                store.transaction {
                    for (assetID, needFaces, analysis) in results {
                        if needFaces {
                            store.markAsset(assetID, faceCount: analysis?.faces.count ?? -1)
                            for face in analysis?.faces ?? [] {
                                let clusterID = engine.assign(face.embedding)
                                store.insertFace(assetID: assetID, face: face, clusterID: clusterID)
                                newFaces += 1
                            }
                        }
                        // Se a foto não pôde ser lida agora, a nota que ela já tinha fica como está.
                        if analysis == nil, stale.contains(assetID) { continue }
                        store.insertScore(assetID: assetID, score: analysis?.score)
                    }
                    engine.flush()
                }

                batches += 1
                let refresh = batches % 40 == 0
                let counts = store.counts()
                await MainActor.run {
                    guard let self else { return }
                    self.processed = counts.assets
                    self.failed = counts.failed
                    self.faceCount = counts.faces
                    self.outdated = counts.outdated
                    if refresh { self.revision += 1 }
                }
            }

            Diagnostics.log("similaridades \(engine.histogram.map(String.init).joined(separator: ","))")
            store.logScoreStatistics()
            await MainActor.run {
                guard let self else { return }
                self.isRunning = false
                self.refreshCounts()
                self.revision += 1
            }
        }
    }
}
