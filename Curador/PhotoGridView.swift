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
    @State private var isNamingAlbum = false
    @State private var albumName = ""
    @State private var feedback: Feedback?
    @State private var detail: DetailItem?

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
                            isSelected: selection.contains(id),
                            score: scores[id],
                            critiqueScore: critiqueScores[id],
                            onShowDetail: { detail = DetailItem(asset: asset) }
                        )
                        .onTapGesture { toggle(id) }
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
        .onChange(of: preselection) { _, new in
            if let new { selection = new }
        }
        .onAppear {
            if let preselection, selection.isEmpty { selection = preselection }
        }
        .navigationTitle(title)
        .navigationSubtitle(subtitle(total: count))
        .toolbar {
            ToolbarItemGroup {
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

                Button("Criar álbum", systemImage: "rectangle.stack.badge.plus") {
                    albumName = suggestedAlbumName
                    isNamingAlbum = true
                }
                .disabled(selection.isEmpty)
                .help("Criar álbum no Fotos com as fotos selecionadas")
            }
        }
        .alert("Novo álbum", isPresented: $isNamingAlbum) {
            TextField("Nome do álbum", text: $albumName)
            Button("Cancelar", role: .cancel) {}
            Button("Criar") { createAlbum() }
                .disabled(albumName.trimmingCharacters(in: .whitespaces).isEmpty)
        } message: {
            Text("O álbum será criado no app Fotos com \(selection.count) foto(s).")
        }
        .alert(item: $feedback) { feedback in
            Alert(title: Text(feedback.title), message: Text(feedback.message))
        }
        .sheet(item: $detail) { item in
            PhotoDetailView(asset: item.asset, initialAdjustments: adjustmentsFor?(item.id))
        }
    }

    private func subtitle(total: Int) -> String {
        selection.isEmpty ? "\(total) fotos" : "\(selection.count) de \(total) selecionadas"
    }

    private func toggle(_ id: String) {
        if selection.contains(id) {
            selection.remove(id)
        } else {
            selection.insert(id)
        }
    }

    private func createAlbum() {
        let name = albumName.trimmingCharacters(in: .whitespaces)
        let chosen = selection
        Task {
            do {
                try await library.createAlbum(named: name, with: chosen)
                feedback = Feedback(
                    title: "Álbum criado",
                    message: "“\(name)” foi criado no Fotos com \(chosen.count) foto(s)."
                )
                selection.removeAll()
            } catch {
                feedback = Feedback(
                    title: "Não foi possível criar o álbum",
                    message: error.localizedDescription
                )
            }
        }
    }
}

private struct Feedback: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

private struct DetailItem: Identifiable {
    let asset: PHAsset
    var id: String { asset.localIdentifier }
}
