import SwiftUI

/// Botão da barra de ferramentas que abre os filtros em um balão.
/// `sortByScore` e `matchAll` só aparecem onde fazem sentido (a grade geral).
struct FilterButton: View {
    @Binding var kind: PhotoKind
    @Binding var camera: CameraFilter
    @Binding var minimumScore: Int
    var cameras: CameraIndex?
    var sortByScore: Binding<Bool>?
    var matchAll: Binding<Bool>?

    @State private var isShowing = false

    private var activeCount: Int {
        (kind != .all ? 1 : 0) + (camera != .all ? 1 : 0) + (minimumScore > 0 ? 1 : 0)
    }

    var body: some View {
        Button {
            isShowing.toggle()
        } label: {
            Label(
                activeCount == 0 ? String(localized: "Filtros") : String(localized: "Filtros (\(activeCount))"),
                systemImage: activeCount == 0
                    ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill"
            )
            .labelStyle(.titleAndIcon)
        }
        .help("Filtrar por tipo, câmera e nota")
        .popover(isPresented: $isShowing, arrowEdge: .bottom) { content }
    }

    private var content: some View {
        Form {
            if let matchAll {
                Picker("Pessoas", selection: matchAll) {
                    Text("Qualquer um").tag(false)
                    Text("Todos juntos").tag(true)
                }
                .pickerStyle(.segmented)
                .help("Fotos com qualquer uma das pessoas, ou só as que têm todas juntas")
            }
            Picker("Mostrar", selection: $kind) {
                ForEach(PhotoKind.allCases) { kind in
                    Label(kind.label, systemImage: kind.systemImage).tag(kind)
                }
            }
            .pickerStyle(.menu)
            .help("Mostrar só favoritas, editadas, capturas de tela ou fotos fora de álbuns")
            if let cameras, !cameras.makes.isEmpty {
                LabeledContent("Câmera") {
                    CameraMenu(cameras: cameras, selection: $camera)
                }
            }
            Picker("Nota mínima", selection: $minimumScore) {
                Text("Todas").tag(0)
                ForEach([5, 6, 7, 8], id: \.self) { value in
                    Text("\(value)+").tag(value)
                }
            }
            .pickerStyle(.segmented)
            .help("Mostrar só fotos com nota a partir deste valor")
            if let sortByScore {
                Picker("Ordem", selection: sortByScore) {
                    Text("Recentes").tag(false)
                    Text("Melhor nota").tag(true)
                }
                .pickerStyle(.segmented)
                .help("Ordenar por data ou pela nota")
            }
            HStack {
                Spacer()
                Button("Limpar filtros") {
                    kind = .all
                    camera = .all
                    minimumScore = 0
                }
                .disabled(activeCount == 0)
            }
        }
        .padding(16)
        .frame(width: 360)
    }
}
