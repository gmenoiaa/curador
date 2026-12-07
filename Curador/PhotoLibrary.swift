import Photos
import SwiftUI

/// Ponto único de acesso à biblioteca do app Fotos.
@MainActor
@Observable
final class PhotoLibrary: NSObject, PHPhotoLibraryChangeObserver {
    private(set) var status: PHAuthorizationStatus
    /// Fotos da biblioteca, da mais recente para a mais antiga.
    private(set) var photos: PHFetchResult<PHAsset>?

    /// Quantas vezes a imagem de cada foto mudou (edição salva ou desfeita) desde que o app abriu.
    /// As miniaturas observam isto para se recarregar sem a grade inteira ser refeita.
    private(set) var contentVersions: [String: Int] = [:]

    /// Favoritos que mudaram desde que o app abriu (aqui ou no Fotos).
    /// Os objetos guardados nas grades não se atualizam sozinhos; isto vale mais que o `isFavorite` deles.
    private(set) var favoriteChanges: [String: Bool] = [:]

    let imageManager = PHCachingImageManager()
    private var isObserving = false

    override init() {
        status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        super.init()
        if hasAccess { startObservingAndLoad() }
    }

    var hasAccess: Bool {
        status == .authorized || status == .limited
    }

    func requestAccess() async {
        status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        if hasAccess { startObservingAndLoad() }
    }

    func reload() {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        photos = PHAsset.fetchAssets(with: .image, options: options)
    }

    /// Fotos com os identificadores dados, da mais recente para a mais antiga.
    func fetch(identifiers: [String]) -> PHFetchResult<PHAsset> {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        return PHAsset.fetchAssets(withLocalIdentifiers: identifiers, options: options)
    }

    func assets(withIdentifiers identifiers: Set<String>) -> [PHAsset] {
        let result = PHAsset.fetchAssets(withLocalIdentifiers: Array(identifiers), options: nil)
        var assets: [PHAsset] = []
        assets.reserveCapacity(result.count)
        result.enumerateObjects { asset, _, _ in assets.append(asset) }
        return assets
    }

    /// Cria um álbum no Fotos contendo as fotos indicadas.
    func createAlbum(named title: String, with identifiers: Set<String>) async throws {
        let assets = assets(withIdentifiers: identifiers)
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: title)
            request.addAssets(assets as NSArray)
        }
    }

    func isFavorite(_ asset: PHAsset) -> Bool {
        favoriteChanges[asset.localIdentifier] ?? asset.isFavorite
    }

    /// Marca ou desmarca as fotos como favoritas no Fotos.
    func setFavorite(_ value: Bool, for identifiers: Set<String>) async throws {
        let assets = assets(withIdentifiers: identifiers)
        guard !assets.isEmpty else { return }
        try await PHPhotoLibrary.shared().performChanges {
            for asset in assets {
                PHAssetChangeRequest(for: asset).isFavorite = value
            }
        }
        for asset in assets { favoriteChanges[asset.localIdentifier] = value }
    }

    /// A classificação por estrelas do Fotos só existe a partir do macOS 27.
    static var supportsRatings: Bool {
        if #available(macOS 27, *) { true } else { false }
    }

    /// Grava estrelas (1 a 5) no Fotos. `previous` são as que o próprio Curador gravou antes: essas
    /// podem ser atualizadas; as demais estrelas já existentes (dadas à mão) ficam como estão.
    /// Devolve o que foi gravado e quantas fotos foram puladas por já terem estrelas.
    func setRatings(_ stars: [String: Int], previous: [String: Int]) async throws -> (written: [String: Int], kept: Int) {
        guard #available(macOS 27, *) else { return ([:], 0) }
        var changes: [(asset: PHAsset, rating: PHAsset.Rating, stars: Int)] = []
        var kept = 0
        for asset in assets(withIdentifiers: Set(stars.keys)) {
            let id = asset.localIdentifier
            guard let value = stars[id], let rating = PHAsset.Rating(rawValue: value) else { continue }
            let current = asset.rating.rawValue
            if current != 0, current != previous[id] {
                kept += 1
            } else if current != value {
                changes.append((asset, rating, value))
            }
        }
        var written: [String: Int] = [:]
        // Em lotes, para uma seleção grande não virar uma única mudança gigante.
        for start in stride(from: 0, to: changes.count, by: 500) {
            let batch = Array(changes[start..<min(start + 500, changes.count)])
            try await PHPhotoLibrary.shared().performChanges {
                for change in batch { PHAssetChangeRequest(for: change.asset).rating = change.rating }
            }
            for change in batch { written[change.asset.localIdentifier] = change.stars }
        }
        return (written, kept)
    }

    /// Remove as estrelas que o Curador gravou. Fotos cuja classificação foi mudada depois, à mão,
    /// não são tocadas. Devolve as fotos que ficaram sem estrelas.
    func clearRatings(written: [String: Int]) async throws -> Set<String> {
        guard #available(macOS 27, *), let unset = PHAsset.Rating(rawValue: 0) else { return [] }
        let targets = assets(withIdentifiers: Set(written.keys)).filter { $0.rating.rawValue == written[$0.localIdentifier] }
        for start in stride(from: 0, to: targets.count, by: 500) {
            let batch = Array(targets[start..<min(start + 500, targets.count)])
            try await PHPhotoLibrary.shared().performChanges {
                for asset in batch { PHAssetChangeRequest(for: asset).rating = unset }
            }
        }
        return Set(targets.map(\.localIdentifier))
    }

    private func startObservingAndLoad() {
        if !isObserving {
            PHPhotoLibrary.shared().register(self)
            isObserving = true
        }
        reload()
    }

    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor in
            guard let current = self.photos,
                  let details = changeInstance.changeDetails(for: current) else { return }
            if details.hasIncrementalChanges, let changed = details.changedIndexes, !changed.isEmpty {
                let before = details.fetchResultBeforeChanges
                for index in changed where index < before.count {
                    let asset = before.object(at: index)
                    let change = changeInstance.changeDetails(for: asset)
                    if change?.assetContentChanged == true {
                        self.contentVersions[asset.localIdentifier, default: 0] += 1
                    }
                    // Só grava quando muda de fato, para não redesenhar as miniaturas à toa.
                    if let now = change?.objectAfterChanges?.isFavorite,
                       now != (self.favoriteChanges[asset.localIdentifier] ?? asset.isFavorite) {
                        self.favoriteChanges[asset.localIdentifier] = now
                    }
                }
            }
            // Só troca a lista quando fotos entram ou saem. Mudanças no conteúdo (por exemplo, o download
            // de uma foto do iCloud durante a análise) não justificam redesenhar todas as telas.
            if details.hasIncrementalChanges,
               (details.insertedIndexes?.isEmpty ?? true), (details.removedIndexes?.isEmpty ?? true) { return }
            self.photos = details.fetchResultAfterChanges
        }
    }
}
