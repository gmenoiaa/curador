import Photos
import SwiftUI

struct PhotoGridView: View {
    @Environment(PhotoLibrary.self) private var library

    let source: PhotoSource
    let scores: [String: Float]
    /// Nota do Claude das fotos que já têm crítica.
    var critiqueScores: [String: Float] = [:]
    var title = "Curador"
    /// Nome que já vem preenchido ao criar um álbum.
    var suggestedAlbumName = ""
    /// Quando muda, substitui a seleção (ex.: a seleção sugerida de um momento).
    var preselection: Set<String>?
    /// Ajustes que já vêm aplicados ao abrir os detalhes de uma foto (ex.: tratamento do álbum).
    var adjustmentsFor: ((String) -> Adjustments?)?

    @State private var selection: Set<String> = []
    /// No modo de seleção, o clique marca fotos; fora dele, o clique duplo abre os detalhes.
    @State private var isSelecting = false
    @State private var detail: DetailItem?
    /// Texto de andamento enquanto as fotos são exportadas.
    @State private var exportStatus: String?
    @State private var failure: PresentedError?

    private let columns = [GridItem(.adaptive(minimum: 140, maximum: 220), spacing: 6)]

    var body: some View {
        let count = source.count

        ScrollView {
            LazyVGrid(columns: columns, spacing: 6) {
                ForEach(0..<count, id: \.self) { index in
                    if let asset = source.asset(at: index) {
                        let id = asset.localIdentifier
                        ThumbnailView(
                            asset: asset,
                            isSelected: isSelecting && selection.contains(id),
                            score: scores[id],
                            critiqueScore: critiqueScores[id],
                            onShowDetail: { detail = DetailItem(asset: asset) },
                            onToggleFavorite: { setFavorite(!library.isFavorite(asset), for: [id]) }
                        )
                        // Só um gesto por modo: com os dois juntos, o clique simples espera para ver se vem o segundo.
                        .gesture(TapGesture(count: 2).onEnded { detail = DetailItem(asset: asset) }, including: isSelecting ? .none : .all)
                        .gesture(TapGesture().onEnded { toggle(id) }, including: isSelecting ? .all : .none)
                    }
                }
            }
            .padding(6)
        }
        // Conjunto novo de fotos = grade nova, de volta ao topo.
        .id(source.identity)
        .overlay {
            if count == 0 {
                ContentUnavailableView("Nenhuma foto encontrada", systemImage: "photo")
            }
        }
        // Uma seleção sugerida (de um momento) já entra no modo de seleção, para as marcas aparecerem.
        .onChange(of: preselection) { _, new in
            if let new {
                selection = new
                isSelecting = true
            }
        }
        .onAppear {
            if let preselection, selection.isEmpty {
                selection = preselection
                isSelecting = true
            }
        }
        .navigationTitle(title)
        .photoActions(
            selection: selection, isActive: isSelecting, suggestedAlbumName: suggestedAlbumName,
            status: $exportStatus, onAlbumCreated: { selection.removeAll() }
        )
        .navigationSubtitle(subtitle(total: count))
        .toolbar {
            ToolbarItemGroup {
                if isSelecting {
                Button("Selecionar todas", systemImage: "checkmark.circle") {
                    selection.formUnion(source.allIdentifiers())
                }
                .keyboardShortcut("a", modifiers: .command)
                .disabled(count == 0)
                .help("Selecionar todas as \(count) fotos mostradas")

                Button("Limpar seleção", systemImage: "xmark.circle") {
                    selection.removeAll()
                }
                .disabled(selection.isEmpty)
                .help("Limpar seleção")

                }

                Button(isSelecting ? "Concluir" : "Selecionar") {
                    isSelecting.toggle()
                    if !isSelecting { selection.removeAll() }
                }
                .help(isSelecting
                    ? "Sair do modo de seleção"
                    : "Selecionar várias fotos, por exemplo para criar um álbum")
            }
        }
        .errorAlert($failure)
        .sheet(item: $detail) { item in
            PhotoDetailView(asset: item.asset, initialAdjustments: adjustmentsFor?(item.id))
        }
    }

    private func subtitle(total: Int) -> String {
        if let exportStatus { return exportStatus }
        return isSelecting ? String(localized: "\(selection.count) de \(total) selecionadas") : String(localized: "\(total) fotos")
    }

    private func toggle(_ id: String) {
        if selection.contains(id) {
            selection.remove(id)
        } else {
            selection.insert(id)
        }
    }

    private func setFavorite(_ value: Bool, for identifiers: Set<String>) {
        Task {
            do {
                try await library.setFavorite(value, for: identifiers)
            } catch {
                failure = PresentedError(error, title: String(localized: "Não foi possível alterar os favoritos"))
            }
        }
    }

}

private struct DetailItem: Identifiable {
    let asset: PHAsset
    var id: String { asset.localIdentifier }
}
