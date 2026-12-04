import Photos
import SwiftUI

enum SidebarItem: Hashable {
    case all
    case moments
    case unnamed
    case person(Int64)
}

/// Conjunto de fotos mostrado na grade, com uma ordem opcional (por nota).
struct PhotoSource {
    var fetch: PHFetchResult<PHAsset>?
    /// Índices de `fetch` na ordem de exibição; `nil` mantém a ordem por data.
    var order: [Int]?

    var count: Int { order?.count ?? fetch?.count ?? 0 }

    /// Muda quando o conjunto de fotos é outro (não quando só as notas mudam).
    var identity: String {
        "\(fetch.map { String(describing: ObjectIdentifier($0)) } ?? "-")|\(order != nil)"
    }

    /// Identificadores de todas as fotos do conjunto.
    func allIdentifiers() -> Set<String> {
        var ids = Set<String>()
        fetch?.enumerateObjects { asset, _, _ in ids.insert(asset.localIdentifier) }
        return ids
    }

    func asset(at index: Int) -> PHAsset? {
        guard let fetch else { return nil }
        let position = order?[index] ?? index
        return position < fetch.count ? fetch.object(at: position) : nil
    }
}

struct MainView: View {
    @Environment(PhotoLibrary.self) private var library
    @Environment(FaceIndexer.self) private var indexer

    @State private var selection: Set<SidebarItem> = [.all]
    @State private var matchAll = false
    @State private var sortByScore = false
    @State private var minimumScore = 0
    @State private var kind = PhotoKind.all
    /// As fotos do tipo escolhido, guardadas para não percorrer a biblioteca a cada lote da análise.
    @State private var kindCache: (key: String, ids: Set<String>?) = ("", nil)
    /// A câmera de cada foto; `nil` enquanto não foi lida (ou se o banco do Fotos não pôde ser lido).
    @State private var cameras: CameraIndex?
    @State private var camera = CameraFilter.all
    @State private var cameraCache: (key: String, ids: Set<String>?) = ("", nil)
    @State private var people: [Person] = []
    @State private var scores: [String: Float] = [:]
    @AppStorage(PeopleSource.defaultsKey) private var peopleSource = PeopleSource.curador.rawValue
    @State private var critiqueScores: [String: Float] = [:]
    @State private var source = PhotoSource()
    @State private var renaming: Person?
    @State private var newName = ""

    private var selectedPeople: [Int64] {
        selection.compactMap { item in
            if case .person(let id) = item { return id }
            return nil
        }.sorted()
    }

    /// Em Momentos, clicar numa pessoa não sai da tela: filtra os momentos por ela.
    /// Clicar em “Momentos” de novo limpa as pessoas; “Todas as fotos” volta à grade.
    private var sidebarSelection: Binding<Set<SidebarItem>> {
        Binding(
            get: { selection },
            set: { new in
                let onlyPeople = !new.isEmpty && new.allSatisfy { item in
                    if case .person = item { return true }
                    return false
                }
                selection = selection.contains(.moments) && onlyPeople ? new.union([.moments]) : new
            }
        )
    }

    private var filterKey: String {
        "\(selectedPeople)|\(matchAll)|\(sortByScore)|\(minimumScore)|\(indexer.revision)|\(library.photos?.count ?? 0)|\(peopleSource)|\(kind.rawValue)|\(kind == .favorites ? library.favoriteChanges.count : 0)|\(camera.key)"
    }

    var body: some View {
        NavigationSplitView {
            List(selection: sidebarSelection) {
                Label("Todas as fotos", systemImage: "photo.on.rectangle")
                    .tag(SidebarItem.all)

                Label("Momentos", systemImage: "calendar.day.timeline.left")
                    .tag(SidebarItem.moments)

                Section(peopleSource == PeopleSource.photos.rawValue ? "Pessoas do Fotos" : "Pessoas") {
                    ForEach(people) { person in
                        PersonRow(person: person)
                            .tag(SidebarItem.person(person.id))
                            .contextMenu {
                                // As pessoas do Fotos são nomeadas lá, não aqui.
                                if peopleSource == PeopleSource.curador.rawValue {
                                    Button("Renomear…") {
                                        newName = person.name
                                        renaming = person
                                    }
                                    Button("Remover nome", role: .destructive) {
                                        selection.remove(.person(person.id))
                                        indexer.store.removePerson(person.id)
                                        indexer.touch()
                                    }
                                }
                            }
                    }
                    if peopleSource == PeopleSource.curador.rawValue {
                        Label("Rostos sem nome", systemImage: "person.crop.circle.badge.questionmark")
                            .tag(SidebarItem.unnamed)
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 220, ideal: 250)
            .safeAreaInset(edge: .bottom) {
                IndexingStatusView()
            }
        } detail: {
            if selection.contains(.unnamed) {
                UnnamedFacesView(people: people)
            } else if selection.contains(.moments) {
                MomentsView(scores: scores, people: people, focus: Set(selectedPeople))
            } else {
                PhotoGridView(source: source, scores: scores, critiqueScores: critiqueScores)
                    .safeAreaInset(edge: .top, spacing: 0) { filterBar }
            }
        }
        // Fotos novas (poucas) são analisadas sozinhas; um volume grande espera o botão.
        .task(id: library.photos?.count ?? 0) {
            guard let photos = library.photos, !indexer.isRunning else { return }
            let pending = photos.count - indexer.processed - indexer.failed
            if pending > 0, pending <= 2000 { indexer.start(photos: photos) }
        }
        // Ao abrir, atualiza a cópia das pessoas do Fotos (nomes e rostos podem ter mudado lá).
        .task {
            guard peopleSource == PeopleSource.photos.rawValue else { return }
            let store = indexer.store
            _ = await Task.detached(priority: .utility) { try? PhotosPeopleImporter.importPeople(into: store) }.value
            indexer.touch()
        }
        // Os identificadores das pessoas mudam com a origem: a seleção antiga deixa de valer.
        .onChange(of: peopleSource) {
            selection = [.all]
        }
        .task(id: filterKey) {
            people = indexer.store.people()
            scores = indexer.store.allScores()
            critiqueScores = indexer.store.critiqueScores()
            let kind = kind
            let kindKey = "\(kind.rawValue)|\(library.photos?.count ?? 0)|\(kind == .favorites ? library.favoriteChanges.count : 0)"
            if kindCache.key != kindKey {
                let ids = await Task.detached(priority: .userInitiated) { kind.identifiers() }.value
                guard !Task.isCancelled else { return }
                kindCache = (kindKey, ids)
            }
            let camera = camera
            if cameraCache.key != camera.key, let cameras {
                let ids = await Task.detached(priority: .userInitiated) { cameras.identifiers(for: camera) }.value
                guard !Task.isCancelled else { return }
                cameraCache = (camera.key, ids)
            }
            let allowed: Set<String>? = switch (kindCache.ids, cameraCache.ids) {
            case (let a?, let b?): a.intersection(b)
            case (let a?, nil): a
            case (nil, let b): b
            }
            source = makeSource(allowed: allowed)
        }
        // Lê as câmeras uma vez; fotos novas entram na próxima abertura do app.
        .task {
            cameras = await Task.detached(priority: .utility) {
                do {
                    return try CameraIndex.load()
                } catch {
                    Diagnostics.log("câmeras: \(error.localizedDescription)")
                    return nil
                }
            }.value
        }
        .alert("Renomear pessoa", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Nome", text: $newName)
            Button("Cancelar", role: .cancel) {}
            Button("Renomear") {
                let trimmed = newName.trimmingCharacters(in: .whitespaces)
                if let person = renaming, !trimmed.isEmpty {
                    indexer.store.renamePerson(person.id, to: trimmed)
                    indexer.touch()
                }
            }
        } message: {
            Text("Se já existir alguém com esse nome, as duas pessoas serão unidas.")
        }
    }

    /// Barra de filtros acima da grade: combinação de pessoas, nota mínima e ordem.
    private var filterBar: some View {
        HStack(spacing: 16) {
            if selectedPeople.count > 1 {
                Picker("Pessoas", selection: $matchAll) {
                    Text("Qualquer um").tag(false)
                    Text("Todos juntos").tag(true)
                }
                .help("Fotos com qualquer uma das pessoas, ou só as que têm todas juntas")
            }
            Picker("Mostrar", selection: $kind) {
                ForEach(PhotoKind.allCases) { kind in
                    Label(kind.label, systemImage: kind.systemImage).tag(kind)
                }
            }
            .pickerStyle(.menu)
            .fixedSize()
            .help("Mostrar só favoritas, editadas, capturas de tela ou fotos fora de álbuns")
            if let cameras, !cameras.makes.isEmpty {
                Menu {
                    Button("Todas as câmeras") { camera = .all }
                        .disabled(camera == .all)
                    Divider()
                    ForEach(cameras.makes) { make in
                        if make.models.count == 1 {
                            Button("\(make.models[0].name) (\(make.count.formatted()))") {
                                camera = .model(make: make.id, model: make.models[0].name)
                            }
                        } else {
                            Menu("\(make.name) (\(make.count.formatted()))") {
                                Button("Todas da marca \(make.name)") { camera = .make(make.id) }
                                Divider()
                                ForEach(make.models) { model in
                                    Button("\(model.name) (\(model.count.formatted()))") {
                                        camera = .model(make: make.id, model: model.name)
                                    }
                                }
                            }
                        }
                    }
                    Divider()
                    Button("Sem informação de câmera") { camera = .unknown }
                } label: {
                    Label(cameras.name(of: camera) ?? String(localized: "Câmera"), systemImage: camera == .all ? "camera" : "camera.fill")
                }
                .fixedSize()
                .help("Mostrar só as fotos de uma câmera ou marca")
            }
            Picker("Nota mínima", selection: $minimumScore) {
                Text("Todas").tag(0)
                ForEach([5, 6, 7, 8], id: \.self) { value in
                    Text("\(value)+").tag(value)
                }
            }
            .help("Mostrar só fotos com nota a partir deste valor")
            Spacer()
            Picker("Ordem", selection: $sortByScore) {
                Text("Recentes").tag(false)
                Text("Melhor nota").tag(true)
            }
            .help("Ordenar por data ou pela nota")
        }
        .pickerStyle(.segmented)
        .fixedSize(horizontal: false, vertical: true)
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.bar)
    }

    /// `allowed` são as fotos do tipo escolhido; `nil` quer dizer todas.
    private func makeSource(allowed: Set<String>?) -> PhotoSource {
        let peopleIDs = selectedPeople
        let fetch: PHFetchResult<PHAsset>?
        if peopleIDs.isEmpty, minimumScore == 0, allowed == nil {
            fetch = library.photos
        } else {
            var ids: [String]
            if !peopleIDs.isEmpty {
                ids = indexer.store.assetIDs(forPeople: peopleIDs, matchAll: matchAll)
                if let allowed { ids = ids.filter(allowed.contains) }
            } else if minimumScore > 0 {
                ids = Array(scores.keys)
                if let allowed { ids = ids.filter(allowed.contains) }
            } else {
                ids = Array(allowed ?? [])
            }
            if minimumScore > 0 {
                ids = ids.filter { (scores[$0] ?? -1) >= Float(minimumScore) }
            }
            fetch = library.fetch(identifiers: ids)
        }

        guard sortByScore, let fetch else { return PhotoSource(fetch: fetch, order: nil) }
        // Fotos ainda sem nota vão para o fim.
        var ranked: [(index: Int, score: Float)] = []
        ranked.reserveCapacity(fetch.count)
        fetch.enumerateObjects { asset, index, _ in
            ranked.append((index, scores[asset.localIdentifier] ?? -1))
        }
        ranked.sort { $0.score > $1.score }
        return PhotoSource(fetch: fetch, order: ranked.map(\.index))
    }
}

private struct PersonRow: View {
    let person: Person

    var body: some View {
        HStack(spacing: 8) {
            if let face = person.face {
                FaceCropView(face: face)
                    .frame(width: 26, height: 26)
            } else {
                Image(systemName: "person.crop.circle")
                    .font(.title2)
                    .frame(width: 26, height: 26)
            }
            Text(person.name)
            Spacer()
            Text("\(person.photoCount)")
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }
}

private struct IndexingStatusView: View {
    @Environment(PhotoLibrary.self) private var library
    @Environment(FaceIndexer.self) private var indexer
    @AppStorage(PeopleSource.defaultsKey) private var peopleSource = PeopleSource.curador.rawValue
    @State private var isConfirmingReset = false

    /// Os rostos contados aqui são os do reconhecimento do Curador; com as pessoas do Fotos eles não se aplicam.
    private var usesOwnFaces: Bool { peopleSource == PeopleSource.curador.rawValue }

    var body: some View {
        let total = library.photos?.count ?? 0
        let remaining = max(0, total - indexer.processed - indexer.failed)
        let isDone = remaining == 0 && !indexer.isRunning

        VStack(alignment: .leading, spacing: 6) {
            Divider()
            if isDone {
                // Tudo analisado: uma linha basta.
                HStack {
                    Label(summary(total: total, done: true), systemImage: "checkmark.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if usesOwnFaces { resetMenu }
                }
                if indexer.failed > 0 {
                    Button("Analisar as fotos sem nota") {
                        if let photos = library.photos { indexer.start(photos: photos, retryFailed: true) }
                    }
                    .controlSize(.small)
                    .help("Tenta de novo as fotos que não puderam ser lidas. As que só estão no iCloud são baixadas, se isso estiver permitido nos Ajustes. Pode levar horas.")
                }
            } else {
                ProgressView(value: Double(min(indexer.processed, total)), total: Double(max(total, 1)))
                Text(summary(total: total, done: false))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    if indexer.isRunning {
                        Button("Pausar análise") { indexer.pause() }
                    } else {
                        Button(indexer.processed == 0 ? "Analisar fotos" : "Continuar análise") {
                            if let photos = library.photos { indexer.start(photos: photos) }
                        }
                    }
                    Spacer()
                    if usesOwnFaces { resetMenu }
                }
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
        .background(.bar)
        .confirmationDialog("Apagar o índice de rostos?", isPresented: $isConfirmingReset) {
            Button("Apagar", role: .destructive) { indexer.reset() }
        } message: {
            Text("Os grupos e os nomes das pessoas serão perdidos. Suas fotos e as notas não são alteradas.")
        }
    }

    private func summary(total: Int, done: Bool) -> String {
        var text = done
            ? String(localized: "\(indexer.processed.formatted()) fotos analisadas")
            : String(localized: "\(indexer.processed.formatted()) de \(total.formatted()) fotos analisadas")
        if indexer.failed > 0 { text += String(localized: " · \(indexer.failed.formatted()) sem nota") }
        if usesOwnFaces { text += String(localized: " · \(indexer.faceCount.formatted()) rostos") }
        return text
    }

    private var resetMenu: some View {
        Menu {
            Button("Apagar índice de rostos…", role: .destructive) { isConfirmingReset = true }
                .disabled(indexer.isRunning)
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .controlSize(.small)
    }
}
