import Photos
import SwiftUI

/// Ações sobre um conjunto de fotos escolhidas: criar álbum, favoritar, exportar e enviar pelo WhatsApp.
/// Põe os botões na barra de ferramentas e cuida dos avisos; serve à grade de fotos e à visão de cenas.
struct PhotoActions: ViewModifier {
    @Environment(PhotoLibrary.self) private var library

    let selection: Set<String>
    /// Os botões só aparecem quando há o que escolher (modo de seleção, visão de cenas).
    var isActive = true
    /// Nome que já vem preenchido ao criar um álbum.
    var suggestedAlbumName = ""
    /// Texto de andamento enquanto as fotos são exportadas, para a tela mostrar onde quiser.
    @Binding var status: String?
    var onAlbumCreated: () -> Void = {}

    @State private var isNamingAlbum = false
    @State private var albumName = ""
    @State private var feedback: Feedback?
    @State private var failure: PresentedError?

    func body(content: Content) -> some View {
        content
            .toolbar {
                ToolbarItemGroup {
                    if isActive {
                        Button("Criar álbum", systemImage: "rectangle.stack.badge.plus") {
                            albumName = suggestedAlbumName
                            isNamingAlbum = true
                        }
                        .disabled(selection.isEmpty)
                        .help("Criar álbum no Fotos com as fotos selecionadas")

                        Button("Favoritar", systemImage: "heart") { favorite() }
                            .disabled(selection.isEmpty)
                            .help("Marcar as fotos selecionadas como favoritas no Fotos")

                        Button("Exportar", systemImage: "square.and.arrow.down") { exportToFolder() }
                            .disabled(selection.isEmpty || status != nil)
                            .help("Salvar as fotos selecionadas como JPEG em uma pasta")

                        Button("Enviar pelo WhatsApp", systemImage: "paperplane") { sendToWhatsApp() }
                            .disabled(selection.isEmpty || status != nil || PhotoExporter.whatsAppURL == nil)
                            .help(PhotoExporter.whatsAppURL == nil
                                ? "O WhatsApp não está instalado neste Mac"
                                : "Prepara as fotos selecionadas para enviar pelo WhatsApp")
                    }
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
    }

    private var selectedAssets: [PHAsset] { library.assets(withIdentifiers: selection) }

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
                onAlbumCreated()
            } catch {
                failure = PresentedError(error, title: String(localized: "Não foi possível criar o álbum"))
            }
        }
    }

    private func favorite() {
        let chosen = selection
        Task {
            do {
                try await library.setFavorite(true, for: chosen)
            } catch {
                failure = PresentedError(error, title: String(localized: "Não foi possível alterar os favoritos"))
            }
        }
    }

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
            defer { status = nil }
            do {
                let urls = try await PhotoExporter.export(assets, to: folder) { done in
                    status = String(localized: "Exportando \(done) de \(assets.count)…")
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

    private func sendToWhatsApp() {
        let assets = selectedAssets
        Task {
            defer { status = nil }
            do {
                let result = try await PhotoExporter.sendToWhatsApp(assets) { done in
                    status = String(localized: "Preparando \(done) de \(assets.count) para o WhatsApp…")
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
}

private struct Feedback: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    var opensWhatsApp = false
}

extension View {
    func photoActions(
        selection: Set<String>, isActive: Bool = true, suggestedAlbumName: String = "",
        status: Binding<String?>, onAlbumCreated: @escaping () -> Void = {}
    ) -> some View {
        modifier(PhotoActions(
            selection: selection, isActive: isActive, suggestedAlbumName: suggestedAlbumName,
            status: status, onAlbumCreated: onAlbumCreated
        ))
    }
}
