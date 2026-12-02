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
    @State private var isNamingAlbum = false
    @State private var albumName = ""
    @State private var feedback: Feedback?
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

                Button("Criar álbum", systemImage: "rectangle.stack.badge.plus") {
                    albumName = suggestedAlbumName
                    isNamingAlbum = true
                }
                .disabled(selection.isEmpty)
                .help("Criar álbum no Fotos com as fotos selecionadas")

                Button("Favoritar", systemImage: "heart") { setFavorite(true, for: selection) }
                    .disabled(selection.isEmpty)
                    .help("Marcar as fotos selecionadas como favoritas no Fotos")

                Button("Exportar", systemImage: "square.and.arrow.down") { exportToFolder() }
                    .disabled(selection.isEmpty || exportStatus != nil)
                    .help("Salvar as fotos selecionadas como JPEG em uma pasta")

                Button("Enviar pelo WhatsApp", systemImage: "paperplane") { sendToWhatsApp() }
                    .disabled(selection.isEmpty || exportStatus != nil || PhotoExporter.whatsAppURL == nil)
                    .help(PhotoExporter.whatsAppURL == nil
                        ? "O WhatsApp não está instalado neste Mac"
                        : "Prepara as fotos selecionadas para enviar pelo WhatsApp")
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
        .alert("Novo álbum", isPresented: $isNamingAlbum) {
            TextField("Nome do álbum", text: $albumName)
            Button("Cancelar", role: .cancel) {}
            Button("Criar") { createAlbum() }
                .disabled(albumName.trimmingCharacters(in: .whitespaces).isEmpty)
        } message: {
            Text("O álbum será criado no app Fotos com \(selection.count) foto(s).")
        }
        .alert(item: $feedback) { feedback in
            if feedback.opensWhatsApp {
                Alert(
                    title: Text(feedback.title), message: Text(feedback.message),
                    primaryButton: .default(Text("Abrir o WhatsApp")) { PhotoExporter.openWhatsApp() },
                    secondaryButton: .cancel(Text("Cancelar"))
                )
            } else {
                Alert(title: Text(feedback.title), message: Text(feedback.message))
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

    /// As fotos selecionadas, como objetos da biblioteca.
    private var selectedAssets: [PHAsset] { library.assets(withIdentifiers: selection) }

    private func exportToFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = String(localized: "Exportar")
        panel.message = String(localized: "Escolha a pasta onde salvar \(selection.count) foto(s)")
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        let assets = selectedAssets
        Task {
            defer { exportStatus = nil }
            do {
                let urls = try await PhotoExporter.export(assets, to: folder) { done in
                    exportStatus = String(localized: "Exportando \(done) de \(assets.count)…")
                }
                feedback = Feedback(
                    title: String(localized: "Fotos exportadas"),
                    message: String(localized: "\(urls.count) foto(s) salva(s) em “\(folder.lastPathComponent)”.")
                )
                NSWorkspace.shared.activateFileViewerSelecting(urls)
            } catch {
                failure = PresentedError(error, title: String(localized: "Não foi possível exportar"))
            }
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

    private func sendToWhatsApp() {
        let assets = selectedAssets
        Task {
            defer { exportStatus = nil }
            do {
                let result = try await PhotoExporter.sendToWhatsApp(assets) { done in
                    exportStatus = String(localized: "Preparando \(done) de \(assets.count) para o WhatsApp…")
                }
                if result.needsPaste {
                    feedback = Feedback(
                        title: String(localized: "\(result.count) fotos copiadas"),
                        message: String(localized: "O WhatsApp só recebe uma foto por vez quando ela é aberta direto. Abra a conversa e cole com ⌘V para enviar todas juntas."),
                        opensWhatsApp: true
                    )
                }
            } catch {
                failure = PresentedError(error, title: String(localized: "Não foi possível enviar pelo WhatsApp"))
            }
        }
    }

    private func createAlbum() {
        let name = albumName.trimmingCharacters(in: .whitespaces)
        let chosen = selection
        Task {
            do {
                try await library.createAlbum(named: name, with: chosen)
                feedback = Feedback(
                    title: String(localized: "Álbum criado"),
                    message: String(localized: "“\(name)” foi criado no Fotos com \(chosen.count) foto(s).")
                )
                selection.removeAll()
            } catch {
                feedback = Feedback(
                    title: String(localized: "Não foi possível criar o álbum"),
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
    var opensWhatsApp = false
}

private struct DetailItem: Identifiable {
    let asset: PHAsset
    var id: String { asset.localIdentifier }
}
