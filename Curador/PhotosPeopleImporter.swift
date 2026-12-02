import Foundation
import SQLite3

/// De onde vêm as pessoas mostradas no app.
enum PeopleSource: String {
    /// Reconhecimento próprio do Curador (rostos agrupados e nomeados aqui).
    case curador
    /// Pessoas que o app Fotos já reconheceu e você nomeou lá.
    case photos

    static let defaultsKey = "peopleSource"

    static var current: PeopleSource {
        PeopleSource(rawValue: UserDefaults.standard.string(forKey: defaultsKey) ?? "") ?? .curador
    }
}

/// Um rosto de uma pessoa nomeada no Fotos. `rect` é normalizado, com origem no topo.
struct PhotosFace {
    let personID: Int64
    let assetID: String
    let rect: CGRect
    let quality: Double
}

enum PhotosImportError: LocalizedError {
    case unreadable(String)
    case unexpectedFormat(String)

    var errorDescription: String? {
        switch self {
        case .unreadable(let detail):
            String(localized: "Não foi possível ler a biblioteca do Fotos (\(detail)). Ela precisa estar na pasta Imagens.")
        case .unexpectedFormat(let detail):
            String(localized: "O banco do Fotos tem um formato que o Curador não reconhece (\(detail)). Pode ter mudado nesta versão do macOS.")
        }
    }
}

/// Lê as pessoas que o app Fotos já reconheceu, direto do banco interno da biblioteca.
/// Não há API oficial para isso: o formato do banco não é documentado e pode mudar entre versões do macOS.
/// O banco é aberto só para leitura e nunca é alterado.
enum PhotosPeopleImporter {
    /// A pasta pessoal de verdade (dentro do sandbox, `NSHomeDirectory()` aponta para o contêiner do app).
    private static var realHome: URL {
        if let entry = getpwuid(getuid()), let dir = entry.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: dir))
        }
        return URL(fileURLWithPath: NSHomeDirectory())
    }

    static var defaultDatabase: URL {
        realHome.appendingPathComponent("Pictures/Photos Library.photoslibrary/database/Photos.sqlite")
    }

    /// Lê as pessoas com nome e os rostos delas, e guarda uma cópia no índice do Curador.
    @discardableResult
    static func importPeople(into store: FaceStore) throws -> (people: Int, faces: Int) {
        var db: OpaquePointer?
        let path = defaultDatabase.path
        // `immutable` evita tocar nos arquivos de bloqueio que o Fotos usa enquanto está aberto.
        let uri = "file:" + (path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path) + "?mode=ro&immutable=1"
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK, let db else {
            let detail = db.map { String(cString: sqlite3_errmsg($0)) } ?? String(localized: "sem acesso")
            sqlite3_close(db)
            throw PhotosImportError.unreadable(detail)
        }
        defer { sqlite3_close(db) }

        func columns(of table: String) -> Set<String> {
            var names: Set<String> = []
            try? rows("SELECT name FROM pragma_table_info('\(table)')") { names.insert(text($0, 0)) }
            return names
        }
        func rows(_ sql: String, _ body: (OpaquePointer) -> Void) throws {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
                throw PhotosImportError.unexpectedFormat(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(statement) }
            while sqlite3_step(statement) == SQLITE_ROW { body(statement) }
        }
        func text(_ statement: OpaquePointer, _ column: Int32) -> String {
            sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
        }

        // Confere as colunas antes de consultar: os nomes já mudaram entre versões do macOS.
        let personColumns = columns(of: "ZPERSON")
        let faceColumns = columns(of: "ZDETECTEDFACE")
        let personLink = ["ZPERSONFORFACE", "ZPERSON"].first(where: faceColumns.contains)
        let assetLink = ["ZASSETFORFACE", "ZASSET"].first(where: faceColumns.contains)
        guard let personLink, let assetLink, personColumns.contains("ZFULLNAME"),
              faceColumns.isSuperset(of: ["ZCENTERX", "ZCENTERY", "ZSIZE"]) else {
            throw PhotosImportError.unexpectedFormat(String(localized: "colunas de pessoas ou rostos ausentes"))
        }

        // Pessoas com nome. Uma pessoa fundida em outra aponta para a que ficou.
        let displayName = personColumns.contains("ZDISPLAYNAME") ? "COALESCE(NULLIF(ZDISPLAYNAME, ''), ZFULLNAME)" : "ZFULLNAME"
        let mergeTarget = personColumns.contains("ZMERGETARGETPERSON") ? "ZMERGETARGETPERSON" : "NULL"
        var names: [Int64: String] = [:]
        var target: [Int64: Int64] = [:]
        try rows("SELECT Z_PK, \(displayName), \(mergeTarget) FROM ZPERSON") { statement in
            let id = sqlite3_column_int64(statement, 0)
            let name = text(statement, 1).trimmingCharacters(in: .whitespaces)
            if !name.isEmpty { names[id] = name }
            if sqlite3_column_type(statement, 2) != SQLITE_NULL { target[id] = sqlite3_column_int64(statement, 2) }
        }
        func resolved(_ id: Int64) -> Int64 {
            var current = id
            var hops = 0
            while let next = target[current], hops < 10 {
                current = next
                hops += 1
            }
            return current
        }

        // Rostos visíveis dessas pessoas, em fotos que não estão no lixo.
        var filters = ["f.\(personLink) IS NOT NULL"]
        if faceColumns.contains("ZHIDDEN") { filters.append("COALESCE(f.ZHIDDEN, 0) = 0") }
        if faceColumns.contains("ZISINTRASH") { filters.append("COALESCE(f.ZISINTRASH, 0) = 0") }
        if columns(of: "ZASSET").contains("ZTRASHEDSTATE") { filters.append("COALESCE(a.ZTRASHEDSTATE, 0) = 0") }
        let quality = faceColumns.contains("ZQUALITY") ? "COALESCE(f.ZQUALITY, 0)" : "0"
        let hasSourceSize = faceColumns.isSuperset(of: ["ZSOURCEWIDTH", "ZSOURCEHEIGHT"])
        let aspect = hasSourceSize ? "CAST(f.ZSOURCEWIDTH AS REAL) / NULLIF(f.ZSOURCEHEIGHT, 0)" : "1.0"

        var faces: [PhotosFace] = []
        try rows("""
        SELECT f.\(personLink), a.ZUUID, f.ZCENTERX, f.ZCENTERY, f.ZSIZE, \(quality), \(aspect)
        FROM ZDETECTEDFACE f JOIN ZASSET a ON a.Z_PK = f.\(assetLink)
        WHERE \(filters.joined(separator: " AND "))
        """) { statement in
            let person = resolved(sqlite3_column_int64(statement, 0))
            guard names[person] != nil else { return }
            let uuid = text(statement, 1)
            guard !uuid.isEmpty else { return }
            let centerX = sqlite3_column_double(statement, 2)
            let centerY = sqlite3_column_double(statement, 3)
            // O tamanho é uma fração da largura; a altura é ajustada para o recorte ficar quadrado.
            let width = sqlite3_column_double(statement, 4)
            let ratio = sqlite3_column_type(statement, 6) == SQLITE_NULL ? 1 : sqlite3_column_double(statement, 6)
            let height = width * ratio
            // O Fotos mede a partir de baixo; o Curador, a partir do topo.
            let rect = CGRect(x: centerX - width / 2, y: 1 - centerY - height / 2, width: width, height: height)
            faces.append(PhotosFace(
                personID: person, assetID: uuid + "/L0/001", rect: rect, quality: sqlite3_column_double(statement, 5)
            ))
        }

        let used = Set(faces.map(\.personID))
        let people = names.filter { used.contains($0.key) }.map { (id: $0.key, name: $0.value) }
        store.replacePhotosPeople(people, faces: faces)
        Diagnostics.log("pessoas do Fotos importadas: \(people.count) pessoas, \(faces.count) rostos")
        return (people.count, faces.count)
    }
}
