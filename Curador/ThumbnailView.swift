import Photos
import SwiftUI

struct ThumbnailView: View {
    @Environment(PhotoLibrary.self) private var library

    let asset: PHAsset
    let isSelected: Bool
    var score: Float?
    /// Nota do Claude, quando a foto já foi criticada.
    var critiqueScore: Float?
    var onShowDetail: () -> Void = {}
    /// Marca ou desmarca a foto como favorita; sem isto, o menu não oferece a opção.
    var onToggleFavorite: (() -> Void)?

    @State private var image: NSImage?
    @State private var requestID: PHImageRequestID?
    /// A foto cuja imagem está em `image`.
    @State private var loadedID: String?

    /// Muda quando a foto é editada no Fotos (por exemplo, ao salvar uma melhoria).
    private var contentVersion: Int { library.contentVersions[asset.localIdentifier] ?? 0 }

    var body: some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    Rectangle().fill(.quaternary)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay {
                if isSelected {
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(Color.accentColor, lineWidth: 3)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title2)
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, Color.accentColor)
                        .padding(6)
                }
            }
            .overlay(alignment: .topLeading) {
                if let score {
                    Button(action: onShowDetail) {
                        Text(ScoreStyle.text(score))
                            .font(.caption.weight(.semibold))
                            .monospacedDigit()
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.black.opacity(0.65), in: Capsule())
                            .foregroundStyle(ScoreStyle.color(score))
                    }
                    .buttonStyle(.plain)
                    .padding(5)
                    .help("Ver detalhes da nota")
                    .accessibilityLabel("Nota \(ScoreStyle.text(score)), ver detalhes")
                }
            }
            .overlay(alignment: .topTrailing) {
                if let critiqueScore {
                    Label(ScoreStyle.text(critiqueScore), systemImage: "sparkles")
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.black.opacity(0.65), in: Capsule())
                        .foregroundStyle(.white)
                        .padding(5)
                        .help("Nota do Claude")
                        .accessibilityLabel("Nota do Claude \(ScoreStyle.text(critiqueScore))")
                }
            }
            .overlay(alignment: .bottomLeading) {
                if library.isFavorite(asset) {
                    Image(systemName: "heart.fill")
                        .font(.caption)
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.7), radius: 2)
                        .padding(7)
                        .accessibilityLabel("Favorita")
                }
            }
            .contentShape(Rectangle())
            // Mantém o selo de nota como elemento próprio, sem tomar a miniatura inteira.
            .accessibilityElement(children: .contain)
            .contextMenu {
                Button("Ver detalhes", action: onShowDetail)
                if let onToggleFavorite {
                    Button(library.isFavorite(asset) ? "Remover dos favoritos" : "Favoritar", action: onToggleFavorite)
                }
            }
            // A célula pode ser reaproveitada para outra foto quando o filtro ou a ordem mudam.
            // E a mesma foto pode mudar de imagem quando é editada.
            .task(id: "\(asset.localIdentifier)|\(contentVersion)") {
                cancel()
                // Na mesma foto, a imagem antiga fica até a nova chegar, para a célula não piscar.
                if loadedID != asset.localIdentifier { image = nil }
                loadedID = asset.localIdentifier
                load()
            }
            .onDisappear(perform: cancel)
    }

    private func load() {
        guard requestID == nil else { return }
        // Depois de uma edição, o objeto guardado na grade está desatualizado: busca o atual.
        let asset = contentVersion > 0
            ? library.assets(withIdentifiers: [asset.localIdentifier]).first ?? asset
            : asset
        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = true

        requestID = library.imageManager.requestImage(
            for: asset,
            targetSize: CGSize(width: 440, height: 440),
            contentMode: .aspectFill,
            options: options
        ) { result, _ in
            guard let result else { return }
            DispatchQueue.main.async { image = result }
        }
    }

    private func cancel() {
        if let requestID {
            library.imageManager.cancelImageRequest(requestID)
        }
        requestID = nil
    }
}
