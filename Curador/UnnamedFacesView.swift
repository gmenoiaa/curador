import SwiftUI

struct FaceCropView: View {
    let face: FaceRef
    @State private var image: NSImage?

    var body: some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    Circle().fill(.quaternary)
                }
            }
            .clipShape(Circle())
            .task(id: face) {
                image = await FaceCropLoader.crop(for: face)
            }
    }
}

/// Grupos de rostos ainda sem nome. Dar o mesmo nome a vários grupos junta todos na mesma pessoa.
struct UnnamedFacesView: View {
    @Environment(FaceIndexer.self) private var indexer
    let people: [Person]

    @State private var clusters: [ClusterSummary] = []

    private let columns = [GridItem(.adaptive(minimum: 150, maximum: 190), spacing: 16)]

    var body: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 20) {
                ForEach(clusters) { cluster in
                    ClusterCard(cluster: cluster, people: people) { name in
                        indexer.store.assign(clusterID: cluster.id, toPersonNamed: name)
                        indexer.touch()
                    }
                }
            }
            .padding(16)
        }
        .overlay {
            if clusters.isEmpty {
                ContentUnavailableView(
                    "Nenhum rosto para nomear",
                    systemImage: "person.crop.circle.badge.questionmark",
                    description: Text("Use “Analisar rostos” na barra lateral para encontrar as pessoas nas suas fotos.")
                )
            }
        }
        .navigationTitle("Rostos sem nome")
        .navigationSubtitle("\(clusters.count) grupos")
        .task(id: indexer.revision) {
            clusters = indexer.store.unnamedClusters()
        }
    }
}

private struct ClusterCard: View {
    let cluster: ClusterSummary
    let people: [Person]
    let onName: (String) -> Void

    @Environment(FaceIndexer.self) private var indexer
    @State private var name = ""
    @State private var isShowingFaces = false

    var body: some View {
        VStack(spacing: 8) {
            FaceCropView(face: cluster.face)
                .frame(width: 120, height: 120)
                .onTapGesture { isShowingFaces = true }
                .help("Ver os rostos deste grupo")
                .popover(isPresented: $isShowingFaces) {
                    ClusterFacesView(faces: indexer.store.faces(inCluster: cluster.id))
                }
            Text("\(cluster.count) fotos")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 4) {
                TextField("Nome", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(submit)
                Button("Salvar nome", systemImage: "checkmark", action: submit)
                    .labelStyle(.iconOnly)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                    .help("Salvar nome")
                if !people.isEmpty {
                    Menu {
                        ForEach(people) { person in
                            Button(person.name) { onName(person.name) }
                        }
                    } label: {
                        Image(systemName: "person.fill.checkmark")
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("Atribuir a uma pessoa já nomeada")
                }
            }
        }
    }

    private func submit() {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        onName(trimmed)
    }
}

/// Amostra dos rostos de um grupo, para conferir se são mesmo da mesma pessoa.
private struct ClusterFacesView: View {
    let faces: [FaceRef]

    private let columns = [GridItem(.adaptive(minimum: 64, maximum: 64), spacing: 6)]

    var body: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 6) {
                ForEach(faces, id: \.self) { face in
                    FaceCropView(face: face)
                }
            }
            .padding(12)
        }
        .frame(width: 600, height: 420)
    }
}
