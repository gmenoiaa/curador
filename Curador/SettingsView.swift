import SwiftUI

/// Ajustes do app: chave da API e confirmação de envio.
struct SettingsView: View {
    @AppStorage("confirmBeforeSending") private var confirmBeforeSending = true
    @AppStorage("downloadForAnalysis") private var downloadForAnalysis = true
    @AppStorage(PeopleSource.defaultsKey) private var peopleSource = PeopleSource.curador.rawValue
    @Environment(FaceIndexer.self) private var indexer
    @State private var isImporting = false
    @State private var importStatus: String?
    @State private var failure: PresentedError?
    @State private var draft = ""
    @State private var hasKey = APIKeyStore.read() != nil
    @State private var status: String?

    var body: some View {
        Form {
            Section {
                Picker("Origem das pessoas", selection: $peopleSource) {
                    Text("Reconhecimento do Curador").tag(PeopleSource.curador.rawValue)
                    Text("Pessoas do app Fotos").tag(PeopleSource.photos.rawValue)
                }
                .pickerStyle(.radioGroup)
                if peopleSource == PeopleSource.photos.rawValue {
                    HStack {
                        Button("Atualizar do Fotos agora") {
                            Task { await importFromPhotos() }
                        }
                        .disabled(isImporting)
                        if isImporting { ProgressView().controlSize(.small) }
                        if let importStatus {
                            Text(importStatus)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            } header: {
                Text("Pessoas")
            } footer: {
                Text("“Pessoas do app Fotos” usa as pessoas que você já nomeou no Fotos. O Curador lê o banco interno da biblioteca, só para leitura. Não é uma interface oficial da Apple: pode deixar de funcionar em uma versão futura do macOS, e nesse caso basta voltar para o reconhecimento do Curador.")
            }

            Section {
                Toggle("Baixar do iCloud as fotos que não estão no Mac", isOn: $downloadForAnalysis)
            } header: {
                Text("Análise")
            } footer: {
                Text("Com “Otimizar Armazenamento do Mac” ligado no Fotos, muitas fotos ficam só no iCloud. Sem baixá-las, o Curador não consegue dar nota e elas ficam fora das seleções. O download usa a sua rede e pode levar horas na primeira vez.")
            }

            Section {
                if hasKey {
                    LabeledContent("Chave da API") {
                        HStack {
                            Label("Salva no Keychain", systemImage: "checkmark.seal")
                                .foregroundStyle(.secondary)
                            Button("Remover", role: .destructive) {
                                APIKeyStore.delete()
                                hasKey = false
                                status = String(localized: "Chave removida.")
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
                            status = String(localized: "Chave salva no Keychain deste Mac.")
                        } else {
                            status = String(localized: "Não foi possível salvar a chave.")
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
        .errorAlert($failure)
        .onChange(of: peopleSource) { _, new in
            if new == PeopleSource.photos.rawValue {
                Task { await importFromPhotos() }
            } else {
                indexer.touch()
            }
        }
        .onAppear {
            let counts = indexer.store.photosPeopleCounts()
            if counts.people > 0 { importStatus = String(localized: "\(counts.people) pessoas, \(counts.faces) rostos") }
        }
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
    }
}

extension SettingsView {
    /// Lê as pessoas do Fotos em segundo plano. Se falhar, volta para o reconhecimento do Curador.
    fileprivate func importFromPhotos() async {
        isImporting = true
        defer { isImporting = false }
        let store = indexer.store
        do {
            let counts = try await Task.detached(priority: .userInitiated) {
                try PhotosPeopleImporter.importPeople(into: store)
            }.value
            importStatus = String(localized: "\(counts.people) pessoas, \(counts.faces) rostos")
        } catch {
            failure = PresentedError(error, title: String(localized: "Não foi possível usar as pessoas do Fotos"))
            if indexer.store.photosPeopleCounts().people == 0 { peopleSource = PeopleSource.curador.rawValue }
        }
        indexer.touch()
    }
}
