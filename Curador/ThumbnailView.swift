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

    @State private var image: NSImage?
    @State private var requestID: PHImageRequestID?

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
            .contentShape(Rectangle())
            // Mantém o selo de nota como elemento próprio, sem tomar a miniatura inteira.
            .accessibilityElement(children: .contain)
            .contextMenu {
                Button("Ver detalhes", action: onShowDetail)
            }
            // A célula pode ser reaproveitada para outra foto quando o filtro ou a ordem mudam.
            .task(id: asset.localIdentifier) {
                cancel()
                image = nil
                load()
            }
            .onDisappear(perform: cancel)
    }

    private func load() {
        guard image == nil, requestID == nil else { return }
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
