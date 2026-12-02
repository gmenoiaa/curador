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
                    if changeInstance.changeDetails(for: asset)?.assetContentChanged == true {
                        self.contentVersions[asset.localIdentifier, default: 0] += 1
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
