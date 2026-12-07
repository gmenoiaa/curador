import Photos
import SwiftUI

enum ScoreStyle {
    static func text(_ value: Float) -> String {
        value.formatted(.number.precision(.fractionLength(1)))
    }

    static func color(_ value: Float) -> Color {
        if value >= 7.5 { return .green }
        if value >= 5.5 { return .yellow }
        return .orange
    }
}

/// Foto ampliada com a nota explicada e as melhorias sugeridas, com antes e depois.
struct PhotoDetailView: View {
    @Environment(FaceIndexer.self) private var indexer
    @Environment(PhotoLibrary.self) private var library
    @Environment(\.dismiss) private var dismiss

    let asset: PHAsset
    /// Ajustes que já vêm aplicados na prévia (ex.: o tratamento do álbum do momento).
    var initialAdjustments: Adjustments?

    @State private var score: PhotoScore?
    @State private var metadata: PhotoMetadata?
    @State private var hasRAW = false
    /// Editar a partir do arquivo RAW da câmera, em vez da versão JPEG.
    @State private var useRAW = false
    @State private var placeName: String?
    @State private var original: NSImage?
    @State private var enhanced: NSImage?
    @State private var enhancer: PhotoEnhancer?
    @State private var options = EnhancementOptions()
    @State private var showEnhanced = true
    @State private var hasEdits = false
    @State private var isWorking = false
    @State private var status: String?
    @State private var loadError: String?
    @State private var isConfirmingSave = false
    @State private var isConfirmingRevert = false
    @AppStorage("confirmBeforeSending") private var confirmBeforeSending = true
    @State private var critique: PhotoCritique?
    @State private var isCritiquing = false
    /// Etapa do pedido ao Claude: 1 avaliando, 2 conferindo o resultado, 0 parado.
    @State private var claudeStep = 0
    @State private var failure: PresentedError?
    @State private var isConfirmingSend = false
    @State private var hasAPIKey = false
    @State private var showSliders = false
    /// De onde veio a proposta em exibição; `nil` enquanto nada foi escolhido.
    @State private var proposal: ProposalSource?
    @State private var adjustmentNote: String?

    private enum ProposalSource { case automatic, claude, manual }

    private var shownImage: NSImage? {
        showEnhanced && !options.isEmpty ? (enhanced ?? original) : original
    }

    private func toggleFavorite() {
        let value = !library.isFavorite(asset)
        Task {
            do {
                try await library.setFavorite(value, for: [asset.localIdentifier])
            } catch {
                failure = PresentedError(error, title: String(localized: "Não foi possível alterar os favoritos"))
            }
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            ZStack {
                Color.black
                if let image = shownImage {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFit()
                } else {
                    ProgressView()
                }
            }
            .frame(minWidth: 520, minHeight: 460)

            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        scoreSection
                        Divider()
                        metadataSection
                        Divider()
                        enhancementSection
                        critiqueSection
                    }
                    .padding(20)
                }
                Divider()
                HStack {
                    Button(
                        library.isFavorite(asset) ? "Remover dos favoritos" : "Favoritar",
                        systemImage: library.isFavorite(asset) ? "heart.fill" : "heart"
                    ) { toggleFavorite() }
                    .help("Marca ou desmarca esta foto como favorita no Fotos")
                    Spacer()
                    Button("Fechar") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
                .padding(12)
            }
            .frame(width: 280)
        }
        .frame(minHeight: 460)
        .task { await load() }
        // A chave pode ter sido salva nos Ajustes enquanto esta tela estava aberta.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            hasAPIKey = APIKeyStore.read() != nil
        }
        .confirmationDialog("Salvar esta versão no Fotos?", isPresented: $isConfirmingSave) {
            Button("Salvar") {
                if let enhancer { Task { await save(enhancer) } }
            }
            Button("Cancelar", role: .cancel) {}
        } message: {
            Text(enhancer?.hasForeignEdits == true
                ? "A foto na sua biblioteca será substituída pela versão melhorada. Ela já tem uma edição feita em outro app: essa edição fica incorporada e, se você desfizer depois, a foto volta ao original de antes dela."
                : "A foto na sua biblioteca será substituída pela versão melhorada. O original fica guardado e pode ser restaurado.")
        }
        .confirmationDialog("Desfazer a edição do Curador?", isPresented: $isConfirmingRevert) {
            Button("Voltar ao original", role: .destructive) {
                Task { await revert() }
            }
            Button("Cancelar", role: .cancel) {}
        } message: {
            Text("A foto volta ao original da câmera. Edições anteriores feitas em outros apps não são recuperadas.")
        }
        .confirmationDialog("Enviar esta foto para a Anthropic?", isPresented: $isConfirmingSend) {
            Button("Enviar") {
                Task { await askClaude() }
            }
            Button("Cancelar", role: .cancel) {}
        } message: {
            Text("Cópias reduzidas desta foto serão enviadas à API da Anthropic: primeiro a original, para o Claude avaliar e sugerir ajustes, e depois o resultado, para ele conferir e corrigir. São duas chamadas, cobradas na sua conta da Anthropic.")
        }
        .errorAlert($failure)
        .task(id: options) { await refreshPreview() }
    }

    /// Arquivo, câmera, ajustes do disparo e local.
    @ViewBuilder
    private var metadataSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Informações")
                .font(.headline)
            if let metadata {
                if let date = metadata.date {
                    MetadataRow(icon: "calendar", text: date.formatted(date: .long, time: .shortened))
                }
                if let camera = metadata.camera {
                    MetadataRow(icon: "camera", text: camera, detail: metadata.lens)
                }
                if let exposure = metadata.exposureText {
                    MetadataRow(icon: "camera.aperture", text: exposure)
                }
                MetadataRow(icon: "aspectratio", text: metadata.resolutionText, detail: metadata.fileText)
                if let name = metadata.fileName {
                    MetadataRow(icon: "doc", text: name)
                }
                if let coordinates = metadata.coordinatesText {
                    MetadataRow(icon: "mappin.and.ellipse", text: placeName ?? coordinates, detail: placeName == nil ? nil : coordinates)
                } else {
                    MetadataRow(icon: "mappin.slash", text: String(localized: "Sem localização"))
                }
                if hasRAW {
                    MetadataRow(icon: "camera.filters", text: String(localized: "Versão RAW disponível"))
                }
                if metadata.isFavorite {
                    MetadataRow(icon: "heart.fill", text: String(localized: "Favorita no Fotos"))
                }
            }
        }
    }

    @ViewBuilder
    private var scoreSection: some View {
        if let score {
            VStack(alignment: .leading, spacing: 2) {
                Text("Nota")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(ScoreStyle.text(score.overall))
                    .font(.system(size: 44, weight: .semibold, design: .rounded))
                    .foregroundStyle(ScoreStyle.color(score.overall))
            }
            VStack(spacing: 10) {
                ScoreBar(label: String(localized: "Estética"), value: score.aesthetics)
                ScoreBar(label: String(localized: "Enquadramento"), value: score.framing)
                ScoreBar(label: String(localized: "Nitidez"), value: score.sharpness)
                if let face = score.face {
                    ScoreBar(label: String(localized: "Rostos"), value: face)
                }
            }
            if !score.notes.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Observações")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ForEach(score.notes, id: \.self) { note in
                        Label(PhotoScorer.localizedNote(note), systemImage: "exclamationmark.circle")
                            .font(.callout)
                    }
                }
            }
        } else {
            Label("Esta foto ainda não tem nota.", systemImage: "star.slash")
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var enhancementSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Melhorar")
                .font(.headline)

            if hasRAW {
                Picker("Versão", selection: $useRAW) {
                    Text("JPEG").tag(false)
                    Text("RAW").tag(true)
                }
                .pickerStyle(.segmented)
                .disabled(isWorking || isCritiquing)
                .help("Esta foto tem uma versão RAW da câmera. Escolha de qual versão as melhorias partem.")
                .onChange(of: useRAW) {
                    Task { await loadEnhancer() }
                }
            }

            if let enhancer {
                // 1. Quem sugere.
                HStack(spacing: 8) {
                    Button {
                        proposeAutomatic(enhancer)
                    } label: {
                        Label("Automático", systemImage: "wand.and.stars")
                            .frame(maxWidth: .infinity)
                    }
                    .help("Luz, cor e corte sugeridos no próprio Mac, na hora e sem custo")

                    Button {
                        if confirmBeforeSending {
                            isConfirmingSend = true
                        } else {
                            Task { await askClaude() }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            if isCritiquing { ProgressView().controlSize(.mini) } else { Image(systemName: "sparkles") }
                            Text("Pedir ao Claude…")
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .disabled(!hasAPIKey)
                    .help(hasAPIKey
                        ? "O Claude avalia a foto, sugere luz, cor e corte, confere o próprio resultado e corrige. Envia a foto e é cobrado na sua conta da Anthropic."
                        : "Adicione sua chave da API da Anthropic nos Ajustes para usar")
                }
                .disabled(isCritiquing || isWorking)

                if !hasAPIKey {
                    HStack(spacing: 4) {
                        Text("O Claude precisa da sua chave da API.")
                            .foregroundStyle(.secondary)
                        SettingsLink { Text("Abrir Ajustes…") }
                            .buttonStyle(.link)
                    }
                    .font(.caption)
                }

                if let claudeStatus {
                    Text(claudeStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                // 2. Ver e dosar.
                if !options.isEmpty {
                    if let adjustmentNote {
                        Text(adjustmentNote)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Picker("Comparar", selection: $showEnhanced) {
                        Text("Original").tag(false)
                        Text("Melhorada").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    VStack(spacing: 0) {
                        HStack {
                            Text("Intensidade")
                            Spacer()
                            Text(verbatim: "\(Int((options.intensity * 100).rounded()))%")
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        .font(.callout)
                        Slider(value: Binding(
                            get: { options.intensity },
                            set: {
                                options.intensity = $0
                                showEnhanced = true
                            }
                        ), in: 0...1)
                        .accessibilityLabel(Text("Intensidade"))
                    }
                    .disabled(!options.hasTone)
                    .help("Dose de luz e cor: 100% aplica a proposta inteira, 0% deixa como o original. Não afeta o corte.")

                    Toggle(cropLabel(enhancer), isOn: $options.crop)
                        .disabled(enhancer.cropRect == nil && options.customCrop == nil)
                    Toggle(levelLabel(enhancer), isOn: $options.level)
                        .disabled(enhancer.tiltDegrees == nil)
                        .help("Confira no antes e depois: a detecção de inclinação pode errar, principalmente em ambientes internos")
                }

                adjustmentControls

                if enhancer.usesRAW {
                    Text("Editando a partir do RAW: a exposição é aplicada na revelação, com mais margem nas áreas claras e escuras. O resultado é salvo como edição da foto.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                // 3. Salvar.
                if !options.isEmpty {
                    if enhancer.hasForeignEdits {
                        Label("Esta foto já foi editada em outro app. Salvar mantém o resultado, mas aquela edição deixa de poder ser desfeita separadamente.",
                              systemImage: "info.circle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 8) {
                        Button("Descartar") { discardProposal() }
                            .help("Volta ao original, sem nenhuma melhoria aplicada")
                        Button {
                            isConfirmingSave = true
                        } label: {
                            Text("Salvar no Fotos…")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .help("Grava como edição da foto; o original fica guardado e pode ser restaurado")
                    }
                    .disabled(isWorking || isCritiquing)
                }
            } else if let loadError {
                Label(loadError, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(useRAW ? "Revelando o RAW…" : "Preparando sugestões…")
                        .foregroundStyle(.secondary)
                }
            }

            if hasEdits {
                Button {
                    isConfirmingRevert = true
                } label: {
                    Text("Desfazer edição do Curador…")
                        .frame(maxWidth: .infinity)
                }
                .disabled(isWorking)
            }

            if let status {
                Text(status)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// Estilos prontos e um controle deslizante por ajuste, para quem quer mexer na mão.
    @ViewBuilder
    private var adjustmentControls: some View {
        DisclosureGroup("Ajustar manualmente", isExpanded: $showSliders) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Estilos")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                    ForEach(PhotoStyle.all) { style in
                        Button {
                            apply(style.adjustments, note: style.summary, source: .manual)
                        } label: {
                            Text(style.name)
                                .frame(maxWidth: .infinity)
                        }
                        .help(style.summary)
                    }
                }
                .controlSize(.small)

                ForEach(Adjustments.parameters) { parameter in
                    AdjustmentSlider(parameter: parameter, value: Binding(
                        get: { options.adjustments[keyPath: parameter.keyPath] },
                        set: {
                            options.adjustments[keyPath: parameter.keyPath] = $0
                            showEnhanced = true
                        }
                    ))
                }

                Button("Zerar ajustes") {
                    options.adjustments = Adjustments()
                    if proposal != .automatic { adjustmentNote = nil }
                }
                .disabled(options.adjustments.isNeutral)
                .controlSize(.small)
            }
            .padding(.top, 6)
        }
    }

    /// Texto de andamento enquanto o Claude trabalha.
    private var claudeStatus: String? {
        switch claudeStep {
        case 1: String(localized: "O Claude está avaliando a foto…")
        case 2: String(localized: "O Claude está conferindo o resultado…")
        default: nil
        }
    }

    /// Proposta feita no Mac: luz e cor automáticas e o corte sugerido, se houver.
    private func proposeAutomatic(_ enhancer: PhotoEnhancer) {
        options = EnhancementOptions(light: true, level: false, crop: enhancer.cropRect != nil)
        proposal = .automatic
        adjustmentNote = String(localized: "Luz e cor ajustadas automaticamente pelo macOS.")
        showEnhanced = true
    }

    private func discardProposal() {
        options = EnhancementOptions(light: false, level: false, crop: false)
        proposal = nil
        adjustmentNote = nil
    }

    /// Troca os ajustes de luz e cor. O automático sai para os dois não se somarem.
    private func apply(_ adjustments: Adjustments, note: String?, source: ProposalSource) {
        options.adjustments = adjustments
        options.light = false
        proposal = source
        adjustmentNote = note
        showEnhanced = true
    }

    /// O Claude avalia a foto e sugere ajustes; depois vê o resultado desses ajustes e os corrige.
    private func askClaude() async {
        guard let enhancer else { return }
        isCritiquing = true
        claudeStep = 1
        defer {
            isCritiquing = false
            claudeStep = 0
        }
        let result: PhotoCritique
        do {
            result = try await ClaudeCritic.critique(asset)
        } catch {
            failure = PresentedError(error, title: String(localized: "O pedido ao Claude falhou"))
            return
        }
        indexer.store.saveCritique(result, for: asset.localIdentifier, model: ClaudeCritic.model)
        indexer.touch()
        critique = result

        var suggested = result.adjustments
        // Segunda chamada: ele compara o original com o resultado e corrige. Só luz e cor, sem corte,
        // para as duas imagens ficarem alinhadas.
        if let first = suggested, !first.adjustments.isNeutral {
            claudeStep = 2
            let plain = EnhancementOptions(light: false, level: false, crop: false)
            var adjusted = plain
            adjusted.adjustments = first.adjustments
            let images = await Task.detached {
                (enhancer.jpeg(plain, maxDimension: 1024), enhancer.jpeg(adjusted, maxDimension: 1024))
            }.value
            if let before = images.0, let after = images.1 {
                do {
                    suggested = try await ClaudeCritic.refine(original: before, adjusted: after, current: first.adjustments)
                } catch {
                    // A primeira sugestão continua valendo; só a conferência falhou.
                    Diagnostics.log("conferência do Claude falhou: \(error.localizedDescription)")
                }
            }
        }

        var next = EnhancementOptions(light: false, level: false, crop: false)
        next.adjustments = suggested?.adjustments ?? Adjustments()
        if let rect = result.crop.rect {
            next.customCrop = rect
            next.crop = true
        }
        // Ponto de partida contido: a direção costuma estar certa e a dose é que passa do ponto.
        next.intensity = 0.7
        options = next
        proposal = .claude
        showEnhanced = true
        if next.isEmpty {
            adjustmentNote = nil
            status = String(localized: "O Claude não sugeriu mudanças para esta foto.")
        } else {
            status = nil
            adjustmentNote = [suggested?.reason, result.crop.rect == nil ? nil : result.crop.reason]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
        }
    }

    private func cropLabel(_ enhancer: PhotoEnhancer) -> String {
        if options.customCrop != nil { return String(localized: "Corte do Claude") }
        return enhancer.cropRect == nil ? String(localized: "Corte (enquadramento já está bom)") : String(localized: "Corte sugerido")
    }

    /// A avaliação do Claude, só para leitura; quem aplica as sugestões é “Pedir ao Claude”.
    @ViewBuilder
    private var critiqueSection: some View {
        if let critique {
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                Text("Crítica do Claude")
                    .font(.headline)
                VStack(spacing: 10) {
                    ScoreBar(label: String(localized: "Geral"), value: Float(critique.overall))
                    ScoreBar(label: String(localized: "Composição"), value: Float(critique.composition))
                    ScoreBar(label: String(localized: "Luz e cor"), value: Float(critique.lighting))
                    ScoreBar(label: String(localized: "Momento"), value: Float(critique.moment))
                }
                Text(critique.summary)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                critiqueList(String(localized: "Pontos fortes"), items: critique.strengths, icon: "hand.thumbsup")
                critiqueList(String(localized: "Aplicado na proposta"), items: critique.improvements, icon: "wand.and.stars")
                critiqueList(String(localized: "Fora do alcance do Curador"), items: critique.beyond ?? [], icon: "hand.raised")
            }
        }
    }

    @ViewBuilder
    private func critiqueList(_ title: String, items: [String], icon: String) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ForEach(items, id: \.self) { item in
                    Label(item, systemImage: icon)
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func levelLabel(_ enhancer: PhotoEnhancer) -> String {
        guard let tilt = enhancer.tiltDegrees else { return String(localized: "Nivelar (já está reta)") }
        return String(localized: "Nivelar (\(abs(tilt).formatted(.number.precision(.fractionLength(1))))° detectado)")
    }

    private func load() async {
        score = indexer.store.score(for: asset.localIdentifier)
        metadata = PhotoMetadata(asset: asset)
        if let latitude = metadata?.latitude, let longitude = metadata?.longitude {
            let store = indexer.store
            Task { placeName = await PlaceResolver.shared.name(latitude: latitude, longitude: longitude, store: store) }
        }
        critique = indexer.store.critique(for: asset.localIdentifier)
        hasAPIKey = APIKeyStore.read() != nil
        hasEdits = await PhotoEnhancer.hasCuradorEdit(asset)
        hasRAW = PhotoEnhancer.rawResource(for: asset) != nil
        await loadEnhancer()
    }

    /// Carrega a foto para edição, a partir do JPEG ou do RAW conforme a escolha.
    private func loadEnhancer() async {
        enhancer = nil
        enhanced = nil
        loadError = nil
        do {
            let loaded = try await PhotoEnhancer.load(asset, useRAW: useRAW)
            // A foto abre como está; as melhorias só entram quando alguém as pede.
            options = EnhancementOptions(light: false, level: false, crop: false)
            proposal = nil
            adjustmentNote = nil
            if let initialAdjustments, !initialAdjustments.isNeutral {
                options.adjustments = initialAdjustments
                proposal = .manual
                adjustmentNote = String(localized: "Tratamento do álbum deste momento.")
            }
            original = await Task.detached { loaded.preview(EnhancementOptions(light: false, level: false, crop: false)) }.value
            enhancer = loaded
            // Os dados da câmera estão no arquivo, que só fica disponível depois de carregado.
            if let url = loaded.imageURL {
                var updated = metadata ?? PhotoMetadata(asset: asset)
                let filled = await Task.detached { () -> PhotoMetadata in
                    var copy = updated
                    copy.readFile(at: url)
                    return copy
                }.value
                updated = filled
                metadata = updated
            }
            await refreshPreview()
        } catch {
            loadError = error.localizedDescription
        }
    }

    private func refreshPreview() async {
        guard let enhancer else { return }
        let current = options
        guard !current.isEmpty else {
            enhanced = nil
            return
        }
        let image = await Task.detached { enhancer.preview(current) }.value
        if current == options { enhanced = image }
    }

    private func save(_ enhancer: PhotoEnhancer) async {
        isWorking = true
        defer { isWorking = false }
        do {
            try await enhancer.save(options)
            status = String(localized: "Salvo no Fotos. O original continua guardado.")
            hasEdits = true
            // A foto agora é a versão editada; recarrega para não aplicar tudo de novo por cima.
            self.enhancer = nil
            enhanced = nil
            if let reloaded = try? await PhotoEnhancer.load(asset) {
                options = EnhancementOptions(light: false, level: false, crop: false)
                proposal = nil
                adjustmentNote = nil
                original = await Task.detached { reloaded.preview(EnhancementOptions(light: false, level: false, crop: false)) }.value
                self.enhancer = reloaded
            }
        } catch {
failure = PresentedError(error, title: String(localized: "Não foi possível salvar no Fotos"))
        }
    }

    private func revert() async {
        isWorking = true
        defer { isWorking = false }
        do {
            try await PhotoEnhancer.revert(asset)
            status = String(localized: "Foto revertida ao original.")
            hasEdits = false
            enhancer = nil
            enhanced = nil
            await load()
        } catch {
failure = PresentedError(error, title: String(localized: "Não foi possível desfazer a edição"))
        }
    }
}

private struct ScoreBar: View {
    let label: String
    let value: Float

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(label)
                Spacer()
                Text(ScoreStyle.text(value))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .font(.callout)
            ProgressView(value: Double(value), total: 10)
                .tint(ScoreStyle.color(value))
        }
    }
}

private struct AdjustmentSlider: View {
    let parameter: Adjustments.Parameter
    @Binding var value: Double

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(parameter.label)
                Spacer()
                Text("\(Int((value * 100).rounded()))")
                    .monospacedDigit()
                    .foregroundStyle(value == 0 ? .secondary : .primary)
            }
            .font(.caption)
            Slider(value: $value, in: parameter.range)
                .controlSize(.small)
                .accessibilityLabel(parameter.label)
        }
    }
}

private struct MetadataRow: View {
    let icon: String
    let text: String
    var detail: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(.secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(text)
                    .font(.callout)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}
