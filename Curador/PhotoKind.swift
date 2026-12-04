import Photos

/// Filtro por tipo de item, como o do app Fotos.
enum PhotoKind: String, CaseIterable, Identifiable {
    case all, favorites, edited, photos, screenshots, notInAlbum

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: String(localized: "Todos os itens")
        case .favorites: String(localized: "Favoritas")
        case .edited: String(localized: "Editadas")
        case .photos: String(localized: "Fotos (sem capturas de tela)")
        case .screenshots: String(localized: "Capturas de tela")
        case .notInAlbum: String(localized: "Fora de álbuns")
        }
    }

    var systemImage: String {
        switch self {
        case .all: "square.grid.3x3"
        case .favorites: "heart"
        case .edited: "slider.horizontal.3"
        case .photos: "photo"
        case .screenshots: "camera.viewfinder"
        case .notInAlbum: "rectangle.stack.badge.minus"
        }
    }

    /// Os identificadores das fotos deste tipo; `nil` quer dizer todas.
    /// Percorre a biblioteca inteira: chame fora da thread principal.
    func identifiers() -> Set<String>? {
        if self == .all { return nil }
        var albumMembers: Set<String> = []
        if self == .notInAlbum {
            let albums = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
            albums.enumerateObjects { album, _, _ in
                PHAsset.fetchAssets(in: album, options: nil).enumerateObjects { asset, _, _ in
                    albumMembers.insert(asset.localIdentifier)
                }
            }
        }
        var ids: Set<String> = []
        PHAsset.fetchAssets(with: .image, options: nil).enumerateObjects { asset, _, _ in
            let matches: Bool
            switch self {
            case .all: matches = true
            case .favorites: matches = asset.isFavorite
            case .edited: matches = asset.hasAdjustments
            case .photos: matches = !asset.mediaSubtypes.contains(.photoScreenshot)
            case .screenshots: matches = asset.mediaSubtypes.contains(.photoScreenshot)
            case .notInAlbum: matches = !albumMembers.contains(asset.localIdentifier)
            }
            if matches { ids.insert(asset.localIdentifier) }
        }
        return ids
    }
}
