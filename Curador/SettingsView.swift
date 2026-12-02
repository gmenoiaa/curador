import SwiftUI

/// Ajustes do app: chave da API e confirmação de envio.
struct SettingsView: View {
    @AppStorage("confirmBeforeSending") private var confirmBeforeSending = true
    @State private var draft = ""
    @State private var hasKey = APIKeyStore.read() != nil
    @State private var status: String?

    var body: some View {
        Form {
            Section {
                if hasKey {
                    LabeledContent("Chave da API") {
                        HStack {
                            Label("Salva no Keychain", systemImage: "checkmark.seal")
                                .foregroundStyle(.secondary)
                            Button("Remover", role: .destructive) {
                                APIKeyStore.delete()
                                hasKey = false
                                status = "Chave removida."
                            }
                        }
                    }
                } else {
                    SecureField("Chave da API", text: $draft, prompt: Text("sk-ant-…"))
                    Button("Salvar chave") {
                        let key = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                        if APIKeyStore.save(key) {
                            hasKey = true
                            draft = ""
                            status = "Chave salva no Keychain deste Mac."
                        } else {
                            status = "Não foi possível salvar a chave."
                        }
                    }
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if let status {
                    Text(status)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Claude (Anthropic)")
            } footer: {
                Text("A crítica do Claude usa sua própria chave da API da Anthropic e é cobrada na sua conta. Crie uma chave em console.anthropic.com.")
            }

            Section {
                Toggle("Perguntar antes de cada envio", isOn: $confirmBeforeSending)
            } footer: {
                Text("Ao pedir uma crítica, uma cópia reduzida da foto é enviada à Anthropic. Rostos, notas locais e o restante da biblioteca nunca saem do Mac.")
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
    }
}
