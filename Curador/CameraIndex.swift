import Foundation
import Photos
import SQLite3

/// Filtro da grade pela câmera que tirou a foto.
enum CameraFilter: Hashable {
    case all
    /// Todas as câmeras de uma marca (a chave é a marca em minúsculas).
    case make(String)
    case model(make: String, model: String)
    /// Fotos sem informação de câmera (recebidas por mensagem, capturas de tela, digitalizações).
    case unknown

    var key: String {
        switch self {
        case .all: "all"
        case .make(let make): "make|\(make)"
        case .model(let make, let model): "model|\(make)|\(model)"
        case .unknown: "unknown"
        }
    }
}

/// A câmera de cada foto da biblioteca, lida do banco interno do Fotos (que guarda marca e modelo
/// de todas as fotos, mesmo as que só estão no iCloud). Como as pessoas do Fotos, isto não é uma
/// interface oficial: o banco é aberto só para leitura e o formato pode mudar entre versões do macOS.
struct CameraIndex {
    struct Model: Identifiable {
        let make: String
        let name: String
        let count: Int
        var id: String { "\(make)|\(name)" }
    }

    struct Make: Identifiable {
        /// Marca em minúsculas, usada para agrupar grafias diferentes ("SONY", "Sony").
        let id: String
        let name: String
        let count: Int
        let models: [Model]
    }

    /// Por identificador da foto: marca (em minúsculas) e modelo.
    private let byAsset: [String: (make: String, model: String)]
    /// Como cada marca aparece no menu (a grafia mais comum nas fotos).
    private let makeNames: [String: String]
    /// Marcas, da que tem mais fotos para a que tem menos.
    let makes: [Make]

    private init(byAsset: [String: (make: String, model: String)], makeNames: [String: String]) {
        self.byAsset = byAsset
        self.makeNames = makeNames
        var counts: [String: [String: Int]] = [:]
        for entry in byAsset.values { counts[entry.make, default: [:]][entry.model, default: 0] += 1 }
        makes = counts.map { key, models -> Make in
            let list = models.map { Model(make: key, name: $0.key, count: $0.value) }
                .sorted { ($0.count, $1.name) > ($1.count, $0.name) }
            return Make(id: key, name: makeNames[key] ?? key, count: list.reduce(0) { $0 + $1.count }, models: list)
        }.sorted { ($0.count, $1.name) > ($1.count, $0.name) }
    }

    /// O mesmo índice, só com as fotos dadas (por exemplo, as de um momento).
    func restricted(to ids: [String]) -> CameraIndex {
        var subset: [String: (make: String, model: String)] = [:]
        for id in ids { subset[id] = byAsset[id] }
        return CameraIndex(byAsset: subset, makeNames: makeNames)
    }

    func matches(_ id: String, _ filter: CameraFilter) -> Bool {
        switch filter {
        case .all: true
        case .make(let make): byAsset[id]?.make == make
        case .model(let make, let model): byAsset[id].map { $0.make == make && $0.model == model } ?? false
        case .unknown: byAsset[id] == nil
        }
    }

    func name(of filter: CameraFilter) -> String? {
        switch filter {
        case .all: nil
        case .make(let make): makes.first { $0.id == make }?.name
        case .model(_, let model): model
        case .unknown: String(localized: "Sem câmera")
        }
    }

    /// As fotos da câmera escolhida; `nil` quer dizer todas. Fora da thread principal.
    func identifiers(for filter: CameraFilter) -> Set<String>? {
        switch filter {
        case .all:
            return nil
        case .make(let make):
            return Set(byAsset.lazy.filter { $0.value.make == make }.map(\.key))
        case .model(let make, let model):
            return Set(byAsset.lazy.filter { $0.value.make == make && $0.value.model == model }.map(\.key))
        case .unknown:
            var ids: Set<String> = []
            PHAsset.fetchAssets(with: .image, options: nil).enumerateObjects { asset, _, _ in
                if byAsset[asset.localIdentifier] == nil { ids.insert(asset.localIdentifier) }
            }
            return ids
        }
    }

    static func load() throws -> CameraIndex {
        var db: OpaquePointer?
        let path = PhotosPeopleImporter.defaultDatabase.path
        let uri = "file:" + (path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path) + "?mode=ro&immutable=1"
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK, let db else {
            let detail = db.map { String(cString: sqlite3_errmsg($0)) } ?? String(localized: "sem acesso")
            sqlite3_close(db)
            throw PhotosImportError.unreadable(detail)
        }
        defer { sqlite3_close(db) }

        func rows(_ sql: String, _ body: (OpaquePointer) -> Void) throws {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
                throw PhotosImportError.unexpectedFormat(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(statement) }
            while sqlite3_step(statement) == SQLITE_ROW { body(statement) }
        }
        func text(_ statement: OpaquePointer, _ column: Int32) -> String {
            (sqlite3_column_text(statement, column).map { String(cString: $0) } ?? "").trimmingCharacters(in: .whitespaces)
        }
        func columns(of table: String) -> Set<String> {
            var names: Set<String> = []
            try? rows("SELECT name FROM pragma_table_info('\(table)')") { names.insert(text($0, 0)) }
            return names
        }

        guard columns(of: "ZEXTENDEDATTRIBUTES").isSuperset(of: ["ZASSET", "ZCAMERAMAKE", "ZCAMERAMODEL"]) else {
            throw PhotosImportError.unexpectedFormat(String(localized: "colunas de câmera ausentes"))
        }
        let trashed = columns(of: "ZASSET").contains("ZTRASHEDSTATE") ? "AND COALESCE(a.ZTRASHEDSTATE, 0) = 0" : ""

        var byAsset: [String: (make: String, model: String)] = [:]
        var spellings: [String: [String: Int]] = [:]
        try rows("""
        SELECT a.ZUUID, e.ZCAMERAMAKE, e.ZCAMERAMODEL
        FROM ZEXTENDEDATTRIBUTES e JOIN ZASSET a ON a.Z_PK = e.ZASSET
        WHERE (e.ZCAMERAMAKE IS NOT NULL OR e.ZCAMERAMODEL IS NOT NULL) \(trashed)
        """) { statement in
            let uuid = text(statement, 0)
            var make = text(statement, 1)
            var model = text(statement, 2)
            guard !uuid.isEmpty, !(make.isEmpty && model.isEmpty) else { return }
            if make.isEmpty { make = String(localized: "Outras") }
            if model.isEmpty { model = make }
            let key = make.lowercased()
            byAsset[uuid + "/L0/001"] = (key, model)
            spellings[key, default: [:]][make, default: 0] += 1
        }

        let index = CameraIndex(
            byAsset: byAsset,
            makeNames: spellings.mapValues { $0.max { $0.value < $1.value }?.key ?? "" }
        )
        let makes = index.makes

        Diagnostics.log("câmeras lidas do Fotos: \(byAsset.count) fotos, \(makes.count) marcas: "
            + makes.prefix(8).map { "\($0.name) \($0.count)" }.joined(separator: ", "))
        return index
    }
}

import SwiftUI

/// Menu de escolha da câmera, com as marcas e os modelos do índice dado.
struct CameraMenu: View {
    let cameras: CameraIndex
    @Binding var selection: CameraFilter

    var body: some View {
        Menu {
            Button("Todas as câmeras") { selection = .all }
                .disabled(selection == .all)
            Divider()
            ForEach(cameras.makes) { make in
                if make.models.count == 1 {
                    Button("\(make.models[0].name) (\(make.count.formatted()))") {
                        selection = .model(make: make.id, model: make.models[0].name)
                    }
                } else {
                    Menu("\(make.name) (\(make.count.formatted()))") {
                        Button("Todas da marca \(make.name)") { selection = .make(make.id) }
                        Divider()
                        ForEach(make.models) { model in
                            Button("\(model.name) (\(model.count.formatted()))") {
                                selection = .model(make: make.id, model: model.name)
                            }
                        }
                    }
                }
            }
            Divider()
            Button("Sem informação de câmera") { selection = .unknown }
        } label: {
            Label(cameras.name(of: selection) ?? String(localized: "Câmera"), systemImage: selection == .all ? "camera" : "camera.fill")
        }
        .fixedSize()
        .help("Mostrar só as fotos de uma câmera ou marca")
    }
}
