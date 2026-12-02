import Photos
import SwiftUI

struct ContentView: View {
    @Environment(PhotoLibrary.self) private var library

    var body: some View {
        switch library.status {
        case .authorized, .limited:
            MainView()
        case .notDetermined:
            ContentUnavailableView {
                Label("Acesso às suas fotos", systemImage: "photo.on.rectangle.angled")
            } description: {
                Text("O Curador precisa de acesso à biblioteca do app Fotos para filtrar, avaliar e organizar suas imagens.")
            } actions: {
                Button("Permitir acesso") {
                    Task { await library.requestAccess() }
                }
                .buttonStyle(.borderedProminent)
            }
        default:
            ContentUnavailableView {
                Label("Sem acesso às fotos", systemImage: "lock")
            } description: {
                Text("Libere o acesso em Ajustes do Sistema › Privacidade e Segurança › Fotos e abra o Curador novamente.")
            } actions: {
                Button("Abrir Ajustes do Sistema") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
        }
    }
}
