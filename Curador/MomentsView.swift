import Photos
import SwiftUI

/// Imagem de uma foto da biblioteca, carregada pelo identificador.
struct AssetImage: View {
    let assetID: String
    @State private var image: NSImage?

    var body: some View {
        Color.clear
            .overlay {
                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    Rectangle().fill(.quaternary)
                }
            }
            .clipped()
            .task(id: assetID) {
                guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil).firstObject else { return }
                let options = PHImageRequestOptions()
                options.deliveryMode = .opportunistic
                options.isNetworkAccessAllowed = true
                PHImageManager.default().requestImage(
                    for: asset, targetSize: CGSize(width: 640, height: 640), contentMode: .aspectFill, options: options
                ) { result, _ in
                    guard let result else { return }
                    DispatchQueue.main.async { image = result }
                }
            }
    }
}

/// Lista de momentos da biblioteca, cada um candidato a álbum.
struct MomentsView: View {
    @Environment(PhotoLibrary.self) private var library
    @Environment(FaceIndexer.self) private var indexer

    let scores: [String: Float]
    let people: [Person]
    /// Pessoas escolhidas na barra lateral: só aparecem os momentos em que todas estão.
    var focus: Set<Int64> = []
    /// A câmera de cada foto, para o filtro dentro de um momento.
    var cameras: CameraIndex?

    /// Quem aparece em cada momento (pelo identificador do momento).
    @State private var peopleInMoment: [String: Set<Int64>] = [:]

    private var visibleMoments: [Moment]? {
        guard !focus.isEmpty, let moments else { return moments }
        return moments.filter { focus.isSubset(of: peopleInMoment[$0.id] ?? []) }
    }

    private var focusText: String {
        people.filter { focus.contains($0.id) }.map(\.name).joined(separator: ", ")
    }

    // Começa com a última lista montada, para a aba abrir na hora; a atualização roda por trás.
    @State private var moments: [Moment]? = MomentsCache.shared.moments
    /// Modo de juntar: os cartões viram selecionáveis em vez de abrir o momento.
    @State private var isMerging = false
    @State private var picked: Set<String> = []
    @State private var titles: [String: String] = [:]
    @State private var isConfirmingTitles = false
    @State private var titleProgress: String?
    @State private var titleError: PresentedError?
    @AppStorage("confirmBeforeSending") private var confirmBeforeSending = true

    /// Quantos momentos recebem título por vez na sugestão em lote.
    private static let titleBatch = 20

    private let columns = [GridItem(.adaptive(minimum: 230, maximum: 320), spacing: 16, alignment: .top)]

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: columns, spacing: 20) {
                    ForEach(visibleMoments ?? []) { moment in
                        if isMerging {
                            Button {
                                if picked.contains(moment.id) { picked.remove(moment.id) } else { picked.insert(moment.id) }
                            } label: {
                                MomentCard(moment: moment, people: people, title: titles[moment.id], isPicked: picked.contains(moment.id))
                            }
                            .buttonStyle(.plain)
                        } else {
                            NavigationLink(value: moment) {
                                MomentCard(moment: moment, people: people, title: titles[moment.id])
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(16)
            }
            .overlay {
                if moments == nil {
                    ProgressView("Agrupando fotos em momentos…")
                } else if !focus.isEmpty, visibleMoments?.isEmpty == true {
                    ContentUnavailableView(
                        "Nenhum momento com \(focusText)",
                        systemImage: "person.2",
                        description: Text("Clique em “Momentos” na barra lateral para ver todos.")
                    )
                } else if moments?.isEmpty == true {
                    ContentUnavailableView(
                        "Nenhum momento encontrado",
                        systemImage: "calendar",
                        description: Text("Momentos são grupos de 10 ou mais fotos próximas no tempo e no lugar.")
                    )
                }
            }
            .navigationTitle("Momentos")
            .navigationSubtitle(titleProgress ?? (isMerging ? String(localized: "\(picked.count) selecionados") : (visibleMoments.map { focus.isEmpty ? String(localized: "\($0.count) momentos") : String(localized: "\($0.count) momentos com \(focusText)") } ?? "")))
            .toolbar {
                ToolbarItemGroup {
                    if isMerging {
                        Button("Separar") { splitPicked() }
                            .disabled(!canSplit)
                            .help("Desfaz a junção do momento selecionado")
                        Button("Juntar selecionados") { mergePicked() }
                            .disabled(picked.count < 2)
                            .help("Transforma os momentos selecionados em um só")
                        Button("Cancelar") {
                            isMerging = false
                            picked.removeAll()
                        }
                    } else {
                        Button("Sugerir títulos…") {
                            if confirmBeforeSending {
                                isConfirmingTitles = true
                            } else {
                                Task { await suggestTitles() }
                            }
                        }
                        .disabled(untitled.isEmpty || titleProgress != nil || APIKeyStore.read() == nil)
                        .help("O Claude sugere um título para os \(min(Self.titleBatch, untitled.count)) momentos mais recentes que ainda não têm")
                        Button("Juntar momentos…") { isMerging = true }
                            .help("Escolha dois ou mais momentos para virar um só, ou separe um que você juntou")
                    }
                }
            }
            .navigationDestination(for: Moment.self) { moment in
                MomentDetailView(moment: moment, scores: scores, people: people, initialFocus: focus, cameras: cameras)
            }
            .confirmationDialog("Sugerir títulos com o Claude?", isPresented: $isConfirmingTitles) {
                Button("Enviar") {
                    Task { await suggestTitles() }
                }
                Button("Cancelar", role: .cancel) {}
            } message: {
                Text("Para cada um dos \(min(Self.titleBatch, untitled.count)) momentos mais recentes sem título, até \(MomentTitling.photosPerMoment) fotos reduzidas serão enviadas à API da Anthropic, com o lugar, a data e os nomes que você deu às pessoas. O uso é cobrado na sua conta da Anthropic.")
            }
            .errorAlert($titleError)
        }
        .task(id: cacheKey) {
            guard let photos = library.photos else { return }
            let store = indexer.store
            let scores = scores
            let key = cacheKey
            titles = store.momentTitles()
            // Nada mudou desde a última montagem: a lista guardada já está certa.
            if MomentsCache.shared.key == key, let cached = MomentsCache.shared.moments {
                if peopleInMoment.isEmpty { peopleInMoment = await Self.peopleByMoment(cached, store: store) }
                return
            }
            let built = await Task.detached(priority: .userInitiated) {
                MomentBuilder.build(
                    photos: photos, scores: scores,
                    excluded: store.utilityAssetIDs(), peopleByAsset: store.peopleByAsset(),
                    links: store.momentLinks().map { ($0.a, $0.b) }
                )
            }.value
            guard !Task.isCancelled else { return }
            peopleInMoment = await Self.peopleByMoment(built, store: store)
            MomentsCache.shared.moments = built
            MomentsCache.shared.key = key
            moments = built
        }
    }
}

extension MomentsView {
    /// Tudo de que a lista de momentos depende; se mudar, ela é remontada.
    fileprivate var cacheKey: String {
        "\(indexer.revision)|\(library.photos?.count ?? 0)|\(scores.count)|\(PeopleSource.current.rawValue)"
    }

    /// Todas as pessoas com nome de cada momento (o momento só guarda as mais frequentes).
    fileprivate static func peopleByMoment(_ moments: [Moment], store: FaceStore) async -> [String: Set<Int64>] {
        await Task.detached(priority: .userInitiated) {
            let peopleByAsset = store.peopleByAsset()
            var result: [String: Set<Int64>] = [:]
            for moment in moments {
                var present: Set<Int64> = []
                for id in moment.assetIDs { present.formUnion(peopleByAsset[id] ?? []) }
                result[moment.id] = present
            }
            return result
        }.value
    }

    /// Momentos ainda sem título, do mais recente para o mais antigo.
    fileprivate var untitled: [Moment] {
        (moments ?? []).filter { titles[$0.id] == nil }
    }

    /// Pede títulos para um lote de momentos, um por vez; para no primeiro erro.
    fileprivate func suggestTitles() async {
        let batch = Array(untitled.prefix(Self.titleBatch))
        defer { titleProgress = nil }
        for (index, moment) in batch.enumerated() {
            titleProgress = String(localized: "Sugerindo títulos: \(index + 1) de \(batch.count)…")
            do {
                let title = try await MomentTitling.suggest(
                    for: moment, scores: scores, people: people, library: library, store: indexer.store
                )
                indexer.store.saveMomentTitle(title, for: moment.id)
                titles[moment.id] = title
            } catch {
                titleError = PresentedError(error, title: String(localized: "Não foi possível sugerir os títulos"))
                return
            }
        }
    }

    /// Só dá para separar um momento que foi juntado à mão.
    fileprivate var canSplit: Bool {
        guard picked.count == 1, let moment = moments?.first(where: { picked.contains($0.id) }) else { return false }
        return moment.mergedParts > 1
    }

    /// Liga os momentos escolhidos ao mais antigo deles. O momento é identificado pela sua primeira foto.
    fileprivate func mergePicked() {
        let chosen = (moments ?? []).filter { picked.contains($0.id) }.sorted { $0.start < $1.start }
        guard let first = chosen.first, chosen.count > 1 else { return }
        indexer.store.addMomentLinks(chosen.dropFirst().map { (first.id, $0.id) })
        finishMerging()
    }

    fileprivate func splitPicked() {
        guard let moment = moments?.first(where: { picked.contains($0.id) }) else { return }
        let members = Set(moment.assetIDs)
        let links = indexer.store.momentLinks().filter { members.contains($0.a) || members.contains($0.b) }
        indexer.store.deleteMomentLinks(links.map(\.id))
        finishMerging()
    }

    private func finishMerging() {
        isMerging = false
        picked.removeAll()
        indexer.touch()
    }
}

/// Guarda a última lista de momentos enquanto o app está aberto.
@MainActor
final class MomentsCache {
    static let shared = MomentsCache()
    var moments: [Moment]?
    var key: String?
}

/// Escolhe as fotos que representam o momento e pede o título ao Claude.
@MainActor
enum MomentTitling {
    static let photosPerMoment = 5

    /// A foto de maior nota de cada trecho do momento, para cobrir do começo ao fim.
    static func representatives(of moment: Moment, scores: [String: Float]) -> [String] {
        let ids = moment.assetIDs
        let parts = min(photosPerMoment, ids.count)
        guard parts > 0 else { return [] }
        return (0..<parts).compactMap { part in
            let slice = ids[(part * ids.count / parts)..<((part + 1) * ids.count / parts)]
            return slice.max { (scores[$0] ?? -1) < (scores[$1] ?? -1) }
        }
    }

    static func suggest(
        for moment: Moment, scores: [String: Float], people: [Person],
        library: PhotoLibrary, store: FaceStore
    ) async throws -> String {
        let chosen = representatives(of: moment, scores: scores)
        let assets = Dictionary(uniqueKeysWithValues: library.assets(withIdentifiers: Set(chosen)).map { ($0.localIdentifier, $0) })
        var images: [Data] = []
        for id in chosen {
            if let asset = assets[id], let jpeg = await ClaudeCritic.jpegData(for: asset, maxDimension: 512) {
                images.append(jpeg)
            }
        }
        let names = Dictionary(uniqueKeysWithValues: people.map { ($0.id, $0.name) })
        let context = ClaudeMomentTitler.Context(
            place: await MomentTitle.place(for: moment, store: store),
            dateText: moment.dateText, isTrip: moment.isTrip,
            people: moment.peopleIDs.compactMap { names[$0] },
            occasion: store.momentNote(for: moment.id), totalPhotos: moment.assetIDs.count
        )
        return try await ClaudeMomentTitler.suggest(images: images, context: context)
    }
}

/// Título de um momento: o lugar quando há localização, senão a data.
struct MomentTitle {
    static func place(for moment: Moment, store: FaceStore) async -> String? {
        guard let latitude = moment.latitude, let longitude = moment.longitude else { return nil }
        return await PlaceResolver.shared.name(latitude: latitude, longitude: longitude, store: store)
    }

    static func albumName(place: String?, moment: Moment) -> String {
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate(moment.isTrip ? "MMMM yyyy" : "d MMM yyyy")
        let date = formatter.string(from: moment.start)
        return place.map { "\($0) – \(date)" } ?? date
    }
}

private struct MomentCard: View {
    @Environment(FaceIndexer.self) private var indexer

    let moment: Moment
    let people: [Person]
    var title: String?
    var isPicked = false

    @State private var place: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            AssetImage(assetID: moment.coverID)
                .aspectRatio(1.5, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay {
                    if isPicked {
                        RoundedRectangle(cornerRadius: 10)
                            .strokeBorder(Color.accentColor, lineWidth: 4)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if isPicked {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.title)
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, Color.accentColor)
                            .padding(8)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if moment.mergedParts > 1 {
                        Label("\(moment.mergedParts) juntados", systemImage: "arrow.triangle.merge")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(.black.opacity(0.65), in: Capsule())
                            .foregroundStyle(.white)
                            .padding(8)
                    }
                }
                .overlay(alignment: .topLeading) {
                    if moment.isTrip {
                        Label("Viagem", systemImage: "airplane")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(.black.opacity(0.65), in: Capsule())
                            .foregroundStyle(.white)
                            .padding(8)
                    }
                }

            Text(title ?? place ?? moment.dateText)
                .font(.headline)
                .lineLimit(1)
            // A contagem vem primeiro: um intervalo de datas longo não a empurra para fora do cartão.
            Text(subtitle)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            if !names.isEmpty {
                Label(names, systemImage: "person.2")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .contentShape(Rectangle())
        .task(id: moment.id) {
            place = await MomentTitle.place(for: moment, store: indexer.store)
        }
    }

    /// Com título, o lugar desce para a segunda linha; a data só aparece se não for ela o título.
    private var subtitle: String {
        var parts = [String(localized: "\(moment.assetIDs.count) fotos")]
        if title != nil, let place { parts.append(place) }
        if title != nil || place != nil { parts.append(moment.dateText) }
        return parts.joined(separator: " · ")
    }

    private var names: String {
        let lookup = Dictionary(uniqueKeysWithValues: people.map { ($0.id, $0.name) })
        return moment.peopleIDs.compactMap { lookup[$0] }.joined(separator: ", ")
    }
}

/// Fotos de um momento, com a seleção sugerida para o álbum.
struct MomentDetailView: View {
    @Environment(PhotoLibrary.self) private var library
    @Environment(FaceIndexer.self) private var indexer
    @AppStorage("confirmBeforeSending") private var confirmBeforeSending = true

    let moment: Moment
    let scores: [String: Float]
    let people: [Person]
    /// Pessoas escolhidas na barra lateral; a seleção já começa concentrada nelas.
    var initialFocus: Set<Int64> = []
    var cameras: CameraIndex?

    @State private var place: String?
    @State private var suggestion: [String]?
    @State private var curation: MomentCuration?
    @State private var showOnlySuggestion = false
    @State private var isWorking = false
    @State private var status: String?
    @State private var isConfirmingSend = false
    @State private var isShowingReasons = false
    @State private var hasAPIKey = false
    @State private var isConfirmingTreatment = false
    @State private var failure: PresentedError?
    @State private var occasion = ""
    @State private var title = ""
    @State private var isSuggestingTitle = false
    @State private var isConfirmingTitle = false
    @State private var showScenes = false
    @State private var scenes: [MomentCurator.Scene]?
    /// A foto escolhida de cada cena, quando o usuário troca a sugerida.
    @State private var sceneChoices: [Int: String] = [:]
    /// Andamento de uma exportação feita a partir das cenas.
    @State private var sceneStatus: String?
    @State private var isEditingTitle = false
    @State private var titleFailure: PresentedError?
    /// Filtros do momento: valem para a grade, as cenas e as sugestões.
    @State private var kind = PhotoKind.all
    @State private var camera = CameraFilter.all
    @State private var minimumScore = 0
    /// As fotos do momento que passam nos filtros; `nil` enquanto não há filtro.
    @State private var visibleIDs: [String]?
    /// Só as câmeras que aparecem neste momento.
    @State private var momentCameras: CameraIndex?
    /// Com que pessoas e filtros as cenas foram montadas.
    @State private var scenesKey: String?
    @State private var scenePhotoCount = 0
    /// Pessoas com nome que aparecem neste momento, da mais para a menos frequente.
    @State private var momentPeople: [PersonCount] = []
    /// Pessoas em que a seleção deve se concentrar (vazio = todas).
    @State private var focus: Set<Int64> = []

    private struct PersonCount: Identifiable {
        let person: Person
        let count: Int
        var id: Int64 { person.id }
    }

    private var focusNames: [String] {
        momentPeople.filter { focus.contains($0.id) }.map(\.person.name)
    }

    private var focusLabel: String {
        let names = focusNames
        switch names.count {
        case 0: return String(localized: "Todas as pessoas")
        case 1, 2: return names.joined(separator: String(localized: " e "))
        default: return String(localized: "\(names.count) pessoas")
        }
    }

    /// Com pessoas escolhidas, só entram as fotos em que pelo menos uma delas aparece.
    private func focused(_ candidates: [MomentCurator.Candidate]) -> [MomentCurator.Candidate] {
        focus.isEmpty ? candidates : candidates.filter { !$0.people.isDisjoint(with: focus) }
    }

    /// Quantas candidatas, no máximo, vão para o Claude.
    private static let shortlistLimit = 30

    /// Guardada no estado: a grade é refeita quando a fonte muda, e isso só deve acontecer
    /// quando as fotos mostradas mudam, não a cada redesenho da tela.
    @State private var source = PhotoSource()

    private var shownIDs: [String] {
        showOnlySuggestion ? (suggestion ?? filteredIDs) : filteredIDs
    }

    private var filteredIDs: [String] { visibleIDs ?? moment.assetIDs }

    private var filterKey: String { "\(kind.rawValue)|\(camera.key)|\(minimumScore)" }

    private var currentScenesKey: String { "\(focus.sorted())|\(filterKey)|\(visibleIDs?.count ?? -1)" }

    /// Aplica os filtros às fotos do momento.
    private func applyFilters() async {
        guard kind != .all || camera != .all || minimumScore > 0 else {
            visibleIDs = nil
            return
        }
        var ids = moment.assetIDs
        if minimumScore > 0 { ids = ids.filter { (scores[$0] ?? -1) >= Float(minimumScore) } }
        if camera != .all, let cameras { ids = ids.filter { cameras.matches($0, camera) } }
        if kind != .all {
            let kind = kind
            let candidates = ids
            let allowed = await Task.detached(priority: .userInitiated) { kind.identifiers(among: candidates) }.value
            guard !Task.isCancelled else { return }
            if let allowed { ids = ids.filter(allowed.contains) }
        }
        visibleIDs = ids
    }

    private func makeSource() -> PhotoSource {
        let fetch = library.fetch(identifiers: shownIDs)
        // A busca vem da mais recente para a mais antiga; um momento se lê do começo ao fim.
        return PhotoSource(fetch: fetch, order: Array((0..<fetch.count).reversed()))
    }

    /// O título do momento, se houver um salvo.
    private var savedTitle: String? {
        let trimmed = title.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : trimmed
    }

    private var displayTitle: String {
        savedTitle ?? curation?.title ?? place ?? moment.dateText
    }

    private func saveTitle() {
        indexer.store.saveMomentTitle(title.trimmingCharacters(in: .whitespaces), for: moment.id)
        indexer.touch()
    }

    private func suggestTitle() async {
        isSuggestingTitle = true
        defer { isSuggestingTitle = false }
        indexer.store.saveMomentNote(occasion.trimmingCharacters(in: .whitespaces), for: moment.id)
        do {
            title = try await MomentTitling.suggest(
                for: moment, scores: scores, people: people, library: library, store: indexer.store
            )
            saveTitle()
        } catch {
            titleFailure = PresentedError(error, title: String(localized: "Não foi possível sugerir o título"))
        }
    }

    private var albumName: String {
        if let name = savedTitle ?? curation?.title {
            let formatter = DateFormatter()
            formatter.setLocalizedDateFormatFromTemplate(moment.isTrip ? "MMMM yyyy" : "d MMM yyyy")
            return "\(name) – \(formatter.string(from: moment.start))"
        }
        return MomentTitle.albumName(place: place, moment: moment)
    }

    var body: some View {
        Group {
            if showScenes {
                MomentScenesView(scenes: scenes, scores: scores, choices: $sceneChoices)
                    .navigationTitle(displayTitle)
                    .navigationSubtitle(sceneStatus ?? scenes.map { String(localized: "\($0.count) cenas em \(scenePhotoCount) fotos") } ?? "")
                    // As ações valem para a foto destacada de cada cena.
                    .photoActions(
                        selection: Set((scenes ?? []).map { sceneChoices[$0.id] ?? $0.bestID }),
                        suggestedAlbumName: albumName, status: $sceneStatus
                    )
            } else {
                PhotoGridView(
                    source: source,
                    scores: scores,
                    title: displayTitle,
                    suggestedAlbumName: albumName,
                    preselection: suggestion.map(Set.init),
                    adjustmentsFor: { curation?.treatment(for: $0) }
                )
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 6) {
            HStack(spacing: 12) {
                Picker("Visão", selection: $showScenes) {
                    Text("Fotos").tag(false)
                    Text("Cenas").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .help("Cenas agrupam as fotos parecidas tiradas em sequência e destacam a melhor de cada grupo")

                if !momentPeople.isEmpty {
                    Menu {
                        Button("Todas as pessoas") { focus.removeAll() }
                            .disabled(focus.isEmpty)
                        Divider()
                        ForEach(momentPeople) { entry in
                            Toggle("\(entry.person.name) (\(entry.count))", isOn: Binding(
                                get: { focus.contains(entry.id) },
                                set: { isOn in
                                    if isOn { focus.insert(entry.id) } else { focus.remove(entry.id) }
                                }
                            ))
                        }
                    } label: {
                        Label(focusLabel, systemImage: focus.isEmpty ? "person.2" : "person.2.fill")
                    }
                    .fixedSize()
                    .help("Escolha as pessoas em que a seleção deve se concentrar. Com pessoas escolhidas, “Sugerir seleção” e a curadoria do Claude só usam as fotos em que elas aparecem.")
                }

                if showScenes {
                    Button("Usar a melhor de cada cena") { useSceneChoices() }
                        .disabled(scenes == nil)
                        .help("Seleciona a foto destacada de cada cena, pronta para virar álbum")
                } else {

                Button(suggestion == nil ? "Sugerir seleção" : "Sugerir de novo") {
                    Task { await curateLocally() }
                }
                .help("Escolhe as melhores fotos deste momento, sem repetir cenas e cobrindo as pessoas e o decorrer do evento")

                Button("Curadoria do Claude…") {
                    if confirmBeforeSending {
                        isConfirmingSend = true
                    } else {
                        Task { await curateWithClaude() }
                    }
                }
                .disabled(!hasAPIKey)
                .fixedSize()
                .help(hasAPIKey
                    ? "O Claude vê as candidatas e escolhe o conjunto que conta a história do momento"
                    : "Adicione sua chave da API da Anthropic nos Ajustes para usar")

                if curation != nil {
                    Button("Por quê?") { isShowingReasons = true }
                        .popover(isPresented: $isShowingReasons, arrowEdge: .bottom) {
                            if let curation {
                                CurationReasonsView(curation: curation) {
                                    isShowingReasons = false
                                    isConfirmingTreatment = true
                                }
                            }
                        }
                }
                if suggestion != nil {
                    Toggle("Ver só a seleção", isOn: $showOnlySuggestion)
                        .toggleStyle(.checkbox)
                        .fixedSize()
                }
                }
                if isWorking { ProgressView().controlSize(.small) }
                Text(status ?? moment.dateText)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
            }
            HStack(spacing: 12) {
                Picker("Mostrar", selection: $kind) {
                    ForEach(PhotoKind.allCases) { kind in
                        Label(kind.label, systemImage: kind.systemImage).tag(kind)
                    }
                }
                .pickerStyle(.menu)
                .fixedSize()
                .help("Mostrar só favoritas, editadas, capturas de tela ou fotos fora de álbuns")
                if let momentCameras, !momentCameras.makes.isEmpty {
                    CameraMenu(cameras: momentCameras, selection: $camera)
                }
                Picker("Nota mínima", selection: $minimumScore) {
                    Text("Todas").tag(0)
                    ForEach([5, 6, 7, 8], id: \.self) { value in
                        Text("\(value)+").tag(value)
                    }
                }
                .pickerStyle(.segmented)
                .fixedSize()
                .help("Mostrar só fotos com nota a partir deste valor")
                Spacer(minLength: 0)
                Button("Título…", systemImage: "pencil") { isEditingTitle = true }
                    .help("Editar o título e a ocasião deste momento, ou pedir uma sugestão ao Claude")
            }
            }
            .disabled(isWorking)
            .controlSize(.small)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.bar)
        }
        .confirmationDialog("Enviar fotos deste momento para a Anthropic?", isPresented: $isConfirmingSend) {
            Button("Enviar") {
                Task { await curateWithClaude() }
            }
            Button("Cancelar", role: .cancel) {}
        } message: {
            Text("Até \(Self.shortlistLimit) fotos deste momento serão enviadas em tamanho reduzido à API da Anthropic, junto com o lugar, a data e os nomes que você deu às pessoas. O uso é cobrado na sua conta da Anthropic.")
        }
        .sheet(isPresented: $isEditingTitle, onDismiss: {
            saveTitle()
            saveOccasion()
        }) {
            titleEditor
        }
        .confirmationDialog("Aplicar o tratamento às fotos escolhidas?", isPresented: $isConfirmingTreatment) {
            Button("Aplicar a \(curation?.picks.count ?? 0) fotos") {
                Task { await applyTreatment() }
            }
            Button("Cancelar", role: .cancel) {}
        } message: {
            Text("As fotos escolhidas serão editadas na sua biblioteca do Fotos com o estilo “\(curation?.style?.name ?? "")”. O original de cada uma fica guardado e pode ser restaurado. Fotos que já têm edição de outro app são puladas.")
        }
        .task(id: moment.id) {
            hasAPIKey = APIKeyStore.read() != nil
            occasion = indexer.store.momentNote(for: moment.id)
            title = indexer.store.momentTitles()[moment.id] ?? ""
            if let saved = indexer.store.curation(forMoment: moment.id) {
                apply(saved)
            }
            focus = initialFocus
            loadMomentPeople()
            momentCameras = cameras?.restricted(to: moment.assetIDs)
            place = await MomentTitle.place(for: moment, store: indexer.store)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            hasAPIKey = APIKeyStore.read() != nil
        }
        .errorAlert($failure)
        .onChange(of: shownIDs, initial: true) { source = makeSource() }
        .task(id: filterKey) { await applyFilters() }
        // As câmeras podem terminar de ser lidas com o momento já aberto.
        .onChange(of: cameras?.makes.count) {
            momentCameras = cameras?.restricted(to: moment.assetIDs)
        }
        .onChange(of: initialFocus) { _, new in
            focus = new.intersection(momentPeople.map(\.id))
        }
        // As cenas são refeitas quando as pessoas escolhidas mudam.
        .task(id: "\(showScenes)|\(currentScenesKey)") {
            if showScenes { await loadScenes() }
        }
    }

    /// Janela para editar o título e a ocasião do momento.
    private var titleEditor: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Título do momento")
                .font(.headline)
            VStack(alignment: .leading, spacing: 4) {
                TextField("Título do momento", text: $title)
                    .textFieldStyle(.roundedBorder)
                Text("Aparece na lista de momentos e no nome sugerido do álbum")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 4) {
                TextField("Ocasião (opcional): ex. aniversário de 10 anos da Ana", text: $occasion)
                    .textFieldStyle(.roundedBorder)
                Text("Uma linha sobre o que foi este momento. O Claude usa como contexto na curadoria e no título.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button {
                    if confirmBeforeSending {
                        isConfirmingTitle = true
                    } else {
                        Task { await suggestTitle() }
                    }
                } label: {
                    HStack(spacing: 4) {
                        if isSuggestingTitle { ProgressView().controlSize(.mini) }
                        Label("Sugerir título", systemImage: "sparkles")
                    }
                }
                .disabled(!hasAPIKey || isSuggestingTitle)
                .help(hasAPIKey
                    ? "O Claude sugere um título a partir de algumas fotos do momento"
                    : "Adicione sua chave da API da Anthropic nos Ajustes para usar")
                Spacer()
                Button("Concluir") { isEditingTitle = false }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 440)
        .confirmationDialog("Enviar fotos deste momento para a Anthropic?", isPresented: $isConfirmingTitle) {
            Button("Enviar") {
                Task { await suggestTitle() }
            }
            Button("Cancelar", role: .cancel) {}
        } message: {
            Text("Até \(MomentTitling.photosPerMoment) fotos reduzidas deste momento serão enviadas à API da Anthropic para o Claude sugerir um título, com o lugar, a data e os nomes que você deu às pessoas. O uso é cobrado na sua conta da Anthropic.")
        }
        .errorAlert($titleFailure)
    }

    private func saveOccasion() {
        indexer.store.saveMomentNote(occasion.trimmingCharacters(in: .whitespaces), for: moment.id)
    }

    /// Conta em quantas fotos do momento cada pessoa com nome aparece.
    private func loadMomentPeople() {
        let peopleByAsset = indexer.store.peopleByAsset()
        var counts: [Int64: Int] = [:]
        for id in moment.assetIDs {
            for person in peopleByAsset[id] ?? [] { counts[person, default: 0] += 1 }
        }
        momentPeople = people
            .compactMap { person in counts[person.id].map { PersonCount(person: person, count: $0) } }
            .sorted { ($0.count, $1.person.name) > ($1.count, $0.person.name) }
        focus.formIntersection(counts.keys)
    }

    /// Avisa quando nenhuma foto do momento tem as pessoas escolhidas.
    private func reportEmptyFocus() {
        status = String(localized: "Nenhuma foto analisada com \(focusNames.joined(separator: ", "))")
    }

    /// Agrupa o momento em cenas ao abrir a visão, e de novo quando as pessoas escolhidas mudam.
    /// Com pessoas escolhidas, só entram as fotos em que elas aparecem.
    private func loadScenes() async {
        guard scenes == nil || scenesKey != currentScenesKey else { return }
        let wanted = currentScenesKey
        isWorking = true
        defer { isWorking = false }
        scenes = nil
        // As cenas são numeradas de novo: as escolhas antigas não valem mais.
        sceneChoices = [:]
        let candidates = focused(await candidates())
        guard !Task.isCancelled else { return }
        scenesKey = wanted
        scenePhotoCount = candidates.count
        let result = await Task.detached(priority: .userInitiated) {
            MomentCurator.scenes(candidates)
        }.value
        scenes = result
        status = String(localized: "\(result.count) cenas em \(candidates.count) fotos")
    }

    /// Transforma a escolha de cada cena na seleção do momento.
    private func useSceneChoices() {
        guard let scenes else { return }
        let chosen = scenes.map { sceneChoices[$0.id] ?? $0.bestID }
        curation = nil
        suggestion = chosen
        showOnlySuggestion = true
        showScenes = false
        status = String(localized: "\(chosen.count) fotos, uma de cada cena")
    }

    private func apply(_ curation: MomentCuration) {
        self.curation = curation
        suggestion = curation.picks.map(\.assetID)
        status = String(localized: "O Claude escolheu \(curation.picks.count) de \(moment.assetIDs.count) fotos")
    }

    /// Grava o tratamento do álbum em cada foto escolhida, como edição reversível no Fotos.
    private func applyTreatment() async {
        guard let curation else { return }
        isWorking = true
        defer { isWorking = false }
        let assets = Dictionary(uniqueKeysWithValues: library.assets(withIdentifiers: Set(curation.picks.map(\.assetID))).map {
            ($0.localIdentifier, $0)
        })
        var done = 0, skipped = 0, failed = 0
        for (index, pick) in curation.picks.enumerated() {
            status = String(localized: "Aplicando o tratamento: \(index + 1) de \(curation.picks.count)…")
            guard let asset = assets[pick.assetID], let treatment = curation.treatment(for: pick.assetID) else {
                failed += 1
                continue
            }
            do {
                let enhancer = try await PhotoEnhancer.load(asset)
                // Não incorpora por cima a edição que outro app fez: o usuário perderia como desfazê-la.
                if enhancer.hasForeignEdits {
                    skipped += 1
                    continue
                }
                var options = EnhancementOptions(light: false, level: false, crop: false)
                options.adjustments = treatment
                try await enhancer.save(options)
                done += 1
            } catch {
                failed += 1
            }
        }
        var parts = [String(localized: "\(done) fotos tratadas")]
        if skipped > 0 { parts.append(String(localized: "\(skipped) puladas (já editadas em outro app)")) }
        if failed > 0 { parts.append(String(localized: "\(failed) com erro")) }
        status = parts.joined(separator: " · ")
    }

    /// Monta as candidatas com tudo o que o app sabe sobre cada foto.
    private func candidates() async -> [MomentCurator.Candidate] {
        let store = indexer.store
        let ids = filteredIDs.filter { scores[$0] != nil }

        // Vetores de aparência: calcula só os que faltam e guarda para a próxima vez.
        var prints = store.featurePrints(for: ids)
        let missing = library.assets(withIdentifiers: Set(ids.filter { prints[$0] == nil }))
        if !missing.isEmpty {
            status = String(localized: "Comparando \(missing.count) fotos…")
            let computed = await MomentCurator.featurePrints(for: missing)
            store.saveFeaturePrints(computed)
            prints.merge(computed) { current, _ in current }
        }

        let dates = Dictionary(uniqueKeysWithValues: library.assets(withIdentifiers: Set(ids)).map {
            ($0.localIdentifier, $0.creationDate ?? .distantPast)
        })
        let peopleByAsset = store.peopleByAsset()
        let faceCounts = store.faceCounts()
        return ids.compactMap { id -> MomentCurator.Candidate? in
            guard let print = prints[id], let score = scores[id], let date = dates[id] else { return nil }
            return MomentCurator.Candidate(
                id: id, date: date, score: score,
                faceCount: faceCounts[id] ?? 0, people: peopleByAsset[id] ?? [], print: print
            )
        }
    }

    private func curateLocally() async {
        isWorking = true
        defer { isWorking = false }
        let candidates = focused(await candidates())
        guard !candidates.isEmpty else { return reportEmptyFocus() }
        let target = MomentCurator.targetSize(for: focus.isEmpty ? moment.assetIDs.count : candidates.count)
        let chosen = await Task.detached(priority: .userInitiated) {
            MomentCurator.select(candidates, target: target)
        }.value
        curation = nil
        suggestion = chosen
        status = focus.isEmpty
            ? String(localized: "\(chosen.count) de \(moment.assetIDs.count) fotos sugeridas")
            : String(localized: "\(chosen.count) de \(candidates.count) fotos com \(focusNames.joined(separator: ", "))")
    }

    private func curateWithClaude() async {
        isWorking = true
        defer { isWorking = false }

        indexer.store.saveMomentNote(occasion.trimmingCharacters(in: .whitespaces), for: moment.id)

        // A seleção local, mais larga, serve de pré-filtro: tira repetições e fotos fracas antes do envio.
        let candidates = focused(await candidates())
        guard !candidates.isEmpty else { return reportEmptyFocus() }
        let target = MomentCurator.targetSize(for: focus.isEmpty ? moment.assetIDs.count : candidates.count)
        let limit = min(Self.shortlistLimit, max(12, target * 2))
        let shortlist = await Task.detached(priority: .userInitiated) {
            MomentCurator.select(candidates, target: limit)
        }.value
        let byID = Dictionary(uniqueKeysWithValues: candidates.map { ($0.id, $0) })
        let assets = Dictionary(uniqueKeysWithValues: library.assets(withIdentifiers: Set(shortlist)).map { ($0.localIdentifier, $0) })
        let names = Dictionary(uniqueKeysWithValues: people.map { ($0.id, $0.name) })

        status = String(localized: "Preparando \(shortlist.count) fotos…")
        var entries: [ClaudeMomentCurator.Entry] = []
        for id in shortlist {
            guard let asset = assets[id], let candidate = byID[id],
                  let jpeg = await ClaudeCritic.jpegData(for: asset, maxDimension: 768) else { continue }
            entries.append(ClaudeMomentCurator.Entry(
                assetID: id, jpeg: jpeg, time: candidate.date,
                people: candidate.people.compactMap { names[$0] }.sorted(), localScore: candidate.score
            ))
        }

        status = String(localized: "O Claude está escolhendo entre \(entries.count) fotos…")
        do {
            let context = ClaudeMomentCurator.Context(
                place: place, dateText: moment.dateText, isTrip: moment.isTrip,
                occasion: occasion.trimmingCharacters(in: .whitespaces),
                focus: focusNames,
                totalPhotos: moment.assetIDs.count,
                minimum: min(entries.count, max(4, target - 3)), maximum: min(entries.count, target + 3)
            )
            let result = try await ClaudeMomentCurator.curate(entries, context: context)
            indexer.store.saveCuration(result, forMoment: moment.id)
            apply(result)
            if !focus.isEmpty {
                status = String(localized: "O Claude escolheu \(result.picks.count) fotos com \(focusNames.joined(separator: ", "))")
            }
            showOnlySuggestion = true
        } catch {
            status = nil
            failure = PresentedError(error, title: String(localized: "A curadoria do Claude falhou"))
        }
    }
}

/// Explica a curadoria do Claude: o resumo do momento e o papel de cada foto.
private struct CurationReasonsView: View {
    let curation: MomentCuration
    var onApplyTreatment: () -> Void = {}

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(curation.title)
                    .font(.title3.weight(.semibold))
                Text(curation.summary)
                    .fixedSize(horizontal: false, vertical: true)
                if let style = curation.style {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("Tratamento do álbum: \(style.name)", systemImage: "camera.filters")
                            .font(.callout.weight(.medium))
                        if let reason = curation.styleReason {
                            Text(reason)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Text("Abra os detalhes de uma foto escolhida para ver a prévia com o tratamento.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Aplicar tratamento às fotos escolhidas…", action: onApplyTreatment)
                            .controlSize(.small)
                    }
                }
                Divider()
                ForEach(Array(curation.picks.enumerated()), id: \.offset) { index, pick in
                    HStack(alignment: .top, spacing: 10) {
                        AssetImage(assetID: pick.assetID)
                            .frame(width: 72, height: 72)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            .overlay(alignment: .topLeading) {
                                if pick.assetID == curation.coverID {
                                    Image(systemName: "star.fill")
                                        .font(.caption)
                                        .foregroundStyle(.yellow)
                                        .padding(4)
                                        .help("Capa sugerida")
                                }
                            }
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(index + 1)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(pick.reason)
                                .font(.callout)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            .padding(16)
        }
        .frame(width: 420, height: 460)
    }
}

/// As cenas de um momento, uma por linha. A foto destacada é a escolhida da cena; clicar em outra troca.
private struct MomentScenesView: View {
    @Environment(PhotoLibrary.self) private var library

    let scenes: [MomentCurator.Scene]?
    let scores: [String: Float]
    @Binding var choices: [Int: String]

    @State private var assets: [String: PHAsset] = [:]

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                ForEach(scenes ?? []) { scene in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(header(scene))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(spacing: 6) {
                                ForEach(scene.assetIDs, id: \.self) { id in
                                    if let asset = assets[id] {
                                        ThumbnailView(
                                            asset: asset,
                                            isSelected: (choices[scene.id] ?? scene.bestID) == id,
                                            score: scores[id],
                                            onToggleFavorite: {
                                                let value = !library.isFavorite(asset)
                                                Task { try? await library.setFavorite(value, for: [id]) }
                                            }
                                        )
                                        .frame(width: 130, height: 130)
                                        .onTapGesture { choices[scene.id] = id }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .padding(12)
        }
        .overlay {
            if scenes == nil {
                ProgressView("Separando as cenas…")
            }
        }
        // Com outro filtro de pessoas, as cenas podem ser outras mesmo com a mesma quantidade.
        .task(id: scenes?.map(\.assetIDs)) {
            guard let scenes else { return }
            let ids = Set(scenes.flatMap(\.assetIDs))
            assets = Dictionary(uniqueKeysWithValues: library.assets(withIdentifiers: ids).map { ($0.localIdentifier, $0) })
        }
    }

    private func header(_ scene: MomentCurator.Scene) -> String {
        let time = scene.start.formatted(date: .omitted, time: .shortened)
        let count = scene.assetIDs.count
        let photos = count == 1 ? String(localized: "1 foto") : String(localized: "\(count) fotos")
        return String(localized: "Cena \(scene.id + 1) · \(time) · \(photos)")
    }
}
