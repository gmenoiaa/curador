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
    @State private var failure: PresentedError?
    @State private var isConfirmingSend = false
    @State private var hasAPIKey = false
    @State private var showSliders = false
    @State private var isRefining = false
    @State private var isConfirmingRefine = false
    @State private var adjustmentNote: String?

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
                        Divider()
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
        .confirmationDialog("Enviar esta foto para a Anthropic?", isPresented: $isConfirmingRefine) {
            Button("Enviar") {
                Task { await refineWithClaude() }
            }
            Button("Cancelar", role: .cancel) {}
        } message: {
            Text("Duas cópias reduzidas desta foto (original e resultado) serão enviadas à API da Anthropic para o Claude corrigir os ajustes. O uso é cobrado na sua conta da Anthropic.")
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
                .disabled(isWorking)
                .help("Esta foto tem uma versão RAW da câmera. Escolha de qual versão as melhorias partem.")
                .onChange(of: useRAW) {
                    Task { await loadEnhancer() }
                }
            }

            if let enhancer {
                Toggle("Luz e cor", isOn: $options.light)
                Toggle("Clarear áreas escuras", isOn: Binding(
                    get: { options.adjustments.fill > 0 },
                    set: { isOn in
                        options.adjustments.fill = isOn ? 0.7 : 0
                        showEnhanced = true
                    }
                ))
                .help("Para fotos contra a luz ou de palco: clareia as pessoas e as regiões escuras sem estourar o fundo. A intensidade fica em “Clarear escuros”, nos ajustes abaixo.")
                Toggle(levelLabel(enhancer), isOn: $options.level)
                    .disabled(enhancer.tiltDegrees == nil)
                    .help("Confira no antes e depois: a detecção de inclinação pode errar, principalmente em ambientes internos")
                Toggle(cropLabel(enhancer), isOn: $options.crop)
                    .disabled(enhancer.cropRect == nil && options.customCrop == nil)

                adjustmentControls

                if enhancer.usesRAW {
                    Text("Editando a partir do RAW: a exposição é aplicada na revelação, com mais margem nas áreas claras e escuras. O resultado é salvo como edição da foto.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if enhancer.hasForeignEdits {
                    Label("Esta foto já foi editada em outro app. Salvar mantém o resultado, mas aquela edição deixa de poder ser desfeita separadamente.",
                          systemImage: "info.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Picker("Comparar", selection: $showEnhanced) {
                    Text("Original").tag(false)
                    Text("Melhorada").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .disabled(options.isEmpty)

                Button {
                    isConfirmingSave = true
                } label: {
                    Text("Salvar no Fotos…")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(options.isEmpty || isWorking)
                .help("Grava como edição da foto; o original fica guardado e pode ser restaurado")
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

    /// Estilos prontos e um controle deslizante por ajuste.
    @ViewBuilder
    private var adjustmentControls: some View {
        DisclosureGroup("Ajustes finos", isExpanded: $showSliders) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Estilos")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                    ForEach(PhotoStyle.all) { style in
                        Button {
                            apply(style.adjustments, note: style.summary)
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

                HStack {
                    Button("Zerar ajustes") {
                        options.adjustments = Adjustments()
                        adjustmentNote = nil
                    }
                    .disabled(options.adjustments.isNeutral)
                    Spacer()
                    if hasAPIKey {
                        Button {
                            if confirmBeforeSending {
                                isConfirmingRefine = true
                            } else {
                                Task { await refineWithClaude() }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                if isRefining { ProgressView().controlSize(.mini) }
                                Text("Refinar com o Claude…")
                            }
                        }
                        .disabled(options.adjustments.isNeutral || isRefining)
                        .help("O Claude compara o original com o resultado e corrige os valores")
                    }
                }
                .controlSize(.small)
            }
            .padding(.top, 6)
        }
        if let adjustmentNote {
            Text(adjustmentNote)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Troca os ajustes manuais. O automático sai para os dois não se somarem.
    private func apply(_ adjustments: Adjustments, note: String?) {
        options.adjustments = adjustments
        options.light = false
        adjustmentNote = note
        showEnhanced = true
        showSliders = true
    }

    private func refineWithClaude() async {
        guard let enhancer else { return }
        isRefining = true
        defer { isRefining = false }
        // Compara só luz e cor: sem corte nem nivelamento, as duas imagens ficam alinhadas.
        let plain = EnhancementOptions(light: false, level: false, crop: false)
        var adjusted = plain
        adjusted.adjustments = options.adjustments
        let images = await Task.detached {
            (enhancer.jpeg(plain, maxDimension: 1024), enhancer.jpeg(adjusted, maxDimension: 1024))
        }.value
        guard let before = images.0, let after = images.1 else {
            failure = PresentedError(ClaudeError.imageUnavailable, title: String(localized: "Não foi possível refinar os ajustes"))
            return
        }
        do {
            let refined = try await ClaudeCritic.refine(original: before, adjusted: after, current: options.adjustments)
            apply(refined.adjustments, note: refined.reason)
        } catch {
            failure = PresentedError(error, title: String(localized: "Não foi possível refinar os ajustes"))
        }
    }

    private func cropLabel(_ enhancer: PhotoEnhancer) -> String {
        if options.customCrop != nil { return String(localized: "Corte do Claude") }
        return enhancer.cropRect == nil ? String(localized: "Corte (enquadramento já está bom)") : String(localized: "Corte sugerido")
    }

    @ViewBuilder
    private var critiqueSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Crítica do Claude")
                .font(.headline)

            if let critique {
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
                critiqueList(String(localized: "Para melhorar"), items: critique.improvements, icon: "wand.and.stars")

                if let rect = critique.crop.rect {
                    Toggle("Usar o corte do Claude", isOn: Binding(
                        get: { options.customCrop != nil },
                        set: { useIt in
                            options.customCrop = useIt ? rect : nil
                            if useIt {
                                options.crop = true
                                showEnhanced = true
                            } else if enhancer?.cropRect == nil {
                                options.crop = false
                            }
                        }
                    ))
                    .disabled(enhancer == nil)
                }
                Text(critique.crop.reason)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let suggested = critique.adjustments {
                    Button {
                        apply(suggested.adjustments, note: suggested.reason)
                    } label: {
                        Text("Aplicar ajustes do Claude")
                            .frame(maxWidth: .infinity)
                    }
                    .disabled(enhancer == nil || suggested.adjustments.isNeutral)
                    Text(suggested.adjustments.isNeutral ? String(localized: "O Claude não sugeriu ajustes de luz e cor.") : suggested.reason)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if hasAPIKey {
                Button {
                    if confirmBeforeSending {
                        isConfirmingSend = true
                    } else {
                        Task { await requestCritique() }
                    }
                } label: {
                    HStack {
                        if isCritiquing { ProgressView().controlSize(.small) }
                        Text(critique == nil ? "Pedir crítica ao Claude…" : "Pedir de novo…")
                    }
                    .frame(maxWidth: .infinity)
                }
                .disabled(isCritiquing)
            } else {
                Text("Para usar, adicione sua chave da API da Anthropic nos Ajustes.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                SettingsLink {
                    Text("Abrir Ajustes…")
                }
            }

        }
        .confirmationDialog("Enviar esta foto para a Anthropic?", isPresented: $isConfirmingSend) {
            Button("Enviar") {
                Task { await requestCritique() }
            }
            Button("Cancelar", role: .cancel) {}
        } message: {
            Text("Uma cópia reduzida desta foto será enviada à API da Anthropic para o Claude avaliar. O uso é cobrado na sua conta da Anthropic.")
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

    private func requestCritique() async {
        isCritiquing = true
        defer { isCritiquing = false }
        do {
            let result = try await ClaudeCritic.critique(asset)
            indexer.store.saveCritique(result, for: asset.localIdentifier, model: ClaudeCritic.model)
            indexer.touch()
            critique = result
        } catch {
            failure = PresentedError(error, title: String(localized: "A crítica do Claude falhou"))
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
            // Nivelar fica desligado por padrão: a detecção de horizonte erra em ambientes internos.
            options = EnhancementOptions(light: initialAdjustments == nil, level: false, crop: loaded.cropRect != nil)
            if let initialAdjustments {
                options.adjustments = initialAdjustments
                showSliders = true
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
