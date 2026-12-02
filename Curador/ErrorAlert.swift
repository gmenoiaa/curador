import SwiftUI

/// Um erro pronto para aparecer em um modal.
struct PresentedError: Equatable {
    let title: String
    let message: String
    /// O erro se resolve nos Ajustes (chave da API ausente ou recusada).
    let offersSettings: Bool

    init(_ error: Error, title: String = String(localized: "Não foi possível concluir")) {
        self.title = title
        message = error.localizedDescription
        switch error as? ClaudeError {
        case .missingKey, .http(status: 401, _): offersSettings = true
        default: offersSettings = false
        }
    }
}

private struct ErrorAlert: ViewModifier {
    @Environment(\.openSettings) private var openSettings
    @Binding var error: PresentedError?

    func body(content: Content) -> some View {
        content.alert(
            error?.title ?? "",
            isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } }),
            presenting: error
        ) { presented in
            if presented.offersSettings {
                Button("Abrir Ajustes…") { openSettings() }
            }
            Button("OK", role: .cancel) {}
        } message: { presented in
            Text(presented.message)
        }
    }
}

extension View {
    /// Mostra o erro em um modal; para erros de chave, oferece abrir os Ajustes.
    func errorAlert(_ error: Binding<PresentedError?>) -> some View {
        modifier(ErrorAlert(error: error))
    }
}
