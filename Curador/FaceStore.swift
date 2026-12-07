import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Um rosto dentro de uma foto. `rect` é normalizado (0–1) com origem no canto superior esquerdo.
struct FaceRef: Hashable {
    let assetID: String
    let rect: CGRect
}

struct ClusterSummary: Identifiable {
    let id: Int64
    let count: Int
    let face: FaceRef
}

struct Person: Identifiable, Hashable {
    let id: Int64
    let name: String
    let photoCount: Int
    let face: FaceRef?
}

struct ClusterRecord {
    let id: Int64
    var sum: [Float]
    var count: Int
}

struct DetectedFace {
    let rect: CGRect
    let quality: Float
    let embedding: [Float]
}

/// Índice local de rostos: fotos analisadas, rostos, grupos e pessoas.
final class FaceStore: @unchecked Sendable {
    private var db: OpaquePointer?
    private let lock = NSRecursiveLock()

    init() throws {
        let dir = try FileManager.default
            .url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("Curador", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("faces.sqlite").path
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK else {
            throw NSError(domain: "FaceStore", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Não foi possível abrir o índice de rostos em \(path)"
            ])
        }
        exec("""
        PRAGMA journal_mode = WAL;
        PRAGMA synchronous = NORMAL;
        CREATE TABLE IF NOT EXISTS assets (local_id TEXT PRIMARY KEY, face_count INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS people (id INTEGER PRIMARY KEY, name TEXT NOT NULL UNIQUE COLLATE NOCASE);
        CREATE TABLE IF NOT EXISTS clusters (
            id INTEGER PRIMARY KEY, person_id INTEGER, sum BLOB NOT NULL, count INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS faces (
            id INTEGER PRIMARY KEY, asset_id TEXT NOT NULL, x REAL, y REAL, w REAL, h REAL,
            quality REAL NOT NULL, embedding BLOB NOT NULL, cluster_id INTEGER NOT NULL);
        CREATE INDEX IF NOT EXISTS faces_cluster ON faces (cluster_id, quality);
        CREATE INDEX IF NOT EXISTS faces_asset ON faces (asset_id);
        CREATE INDEX IF NOT EXISTS clusters_person ON clusters (person_id);
        CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT);
        CREATE TABLE IF NOT EXISTS places (key TEXT PRIMARY KEY, name TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS prints (asset_id TEXT PRIMARY KEY, vector BLOB NOT NULL);
        CREATE TABLE IF NOT EXISTS curations (moment_id TEXT PRIMARY KEY, json BLOB NOT NULL, created REAL);
        CREATE TABLE IF NOT EXISTS photos_people (id INTEGER PRIMARY KEY, name TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS photos_faces (
            person_id INTEGER NOT NULL, asset_id TEXT NOT NULL, x REAL, y REAL, w REAL, h REAL, quality REAL);
        CREATE INDEX IF NOT EXISTS photos_faces_person ON photos_faces (person_id, quality);
        CREATE INDEX IF NOT EXISTS photos_faces_asset ON photos_faces (asset_id);
        CREATE TABLE IF NOT EXISTS moment_links (id INTEGER PRIMARY KEY, a TEXT NOT NULL, b TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS moment_titles (moment_id TEXT PRIMARY KEY, title TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS moment_notes (moment_id TEXT PRIMARY KEY, note TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS critiques (asset_id TEXT PRIMARY KEY, json BLOB NOT NULL, model TEXT, created REAL);
        CREATE TABLE IF NOT EXISTS photos_ratings (asset_id TEXT PRIMARY KEY, stars INTEGER NOT NULL);
        """)
        // Versões antigas da tabela de notas não guardavam as medidas brutas.
        let hasRaw = !query("SELECT 1 FROM pragma_table_info('scores') WHERE name = 'raw_aesthetics'") { _ in 1 }.isEmpty
        let measurement = query("SELECT value FROM meta WHERE key = 'measurement'") { Self.text($0, 0) }.first
        if !hasRaw || measurement != String(PhotoScorer.measurementVersion) {
            exec("DROP TABLE IF EXISTS scores")
            run("INSERT OR REPLACE INTO meta (key, value) VALUES ('measurement', ?)", [String(PhotoScorer.measurementVersion)])
        }
        exec("""
        CREATE TABLE IF NOT EXISTS scores (
            asset_id TEXT PRIMARY KEY, overall REAL, aesthetics REAL, framing REAL, sharpness REAL,
            face REAL, utility INTEGER, notes TEXT, raw_aesthetics REAL, raw_sharpness REAL);
        """)

        // Notas gravadas antes da nitidez por região ficam marcadas com a versão 1.
        if query("SELECT 1 FROM pragma_table_info('scores') WHERE name = 'sharpness_version'") { _ in 1 }.isEmpty {
            exec("ALTER TABLE scores ADD COLUMN sharpness_version INTEGER NOT NULL DEFAULT 1")
        }

        // Vetores de outro modelo não são comparáveis: o índice recomeça do zero.
        let version = query("PRAGMA user_version") { sqlite3_column_int($0, 0) }.first ?? 0
        if version != SFaceEmbedder.version {
            reset()
            exec("PRAGMA user_version = \(SFaceEmbedder.version)")
        }
        recalibrateScoresIfNeeded()
    }

    deinit { sqlite3_close(db) }

    // MARK: - Indexação

    /// Fotos cujos rostos já foram procurados. Sem `includingFailed`, as que não puderam ser lidas ficam de fora.
    func processedAssetIDs(includingFailed: Bool = true) -> Set<String> {
        Set(query("SELECT local_id FROM assets" + (includingFailed ? "" : " WHERE face_count >= 0")) { Self.text($0, 0) })
    }

    /// `assets` são as fotos com nota; `failed`, as que foram tentadas mas não puderam ser lidas.
    /// `outdated` são as fotos com nota cuja nitidez ainda é a da medida antiga.
    func counts() -> (assets: Int, failed: Int, faces: Int, outdated: Int) {
        let outdated = query("SELECT COUNT(*) FROM scores WHERE overall IS NOT NULL AND sharpness_version < ?",
                             [PhotoScorer.sharpnessVersion]) { Int(sqlite3_column_int64($0, 0)) }.first ?? 0
        let assets = query("SELECT COUNT(*) FROM scores WHERE overall IS NOT NULL") { Int(sqlite3_column_int64($0, 0)) }.first ?? 0
        let failed = query("SELECT COUNT(*) FROM scores WHERE overall IS NULL") { Int(sqlite3_column_int64($0, 0)) }.first ?? 0
        let faces = query("SELECT COUNT(*) FROM faces") { Int(sqlite3_column_int64($0, 0)) }.first ?? 0
        return (assets, failed, faces, outdated)
    }

    func transaction(_ body: () -> Void) {
        lock.lock(); defer { lock.unlock() }
        exec("BEGIN")
        body()
        exec("COMMIT")
    }

    /// `faceCount` -1 indica foto que não pôde ser lida (ex.: original só no iCloud).
    func markAsset(_ id: String, faceCount: Int) {
        run("INSERT OR REPLACE INTO assets (local_id, face_count) VALUES (?, ?)", [id, faceCount])
    }

    func insertFace(assetID: String, face: DetectedFace, clusterID: Int64) {
        run("INSERT INTO faces (asset_id, x, y, w, h, quality, embedding, cluster_id) VALUES (?,?,?,?,?,?,?,?)", [
            assetID, Double(face.rect.minX), Double(face.rect.minY), Double(face.rect.width), Double(face.rect.height),
            Double(face.quality), Self.data(face.embedding), clusterID,
        ])
    }

    func insertCluster(sum: [Float], count: Int) -> Int64 {
        lock.lock(); defer { lock.unlock() }
        run("INSERT INTO clusters (sum, count) VALUES (?, ?)", [Self.data(sum), count])
        return sqlite3_last_insert_rowid(db)
    }

    func updateCluster(_ cluster: ClusterRecord) {
        run("UPDATE clusters SET sum = ?, count = ? WHERE id = ?", [Self.data(cluster.sum), cluster.count, cluster.id])
    }

    func loadClusters() -> [ClusterRecord] {
        query("SELECT id, sum, count FROM clusters ORDER BY id") {
            ClusterRecord(id: sqlite3_column_int64($0, 0), sum: Self.floats($0, 1), count: Int(sqlite3_column_int64($0, 2)))
        }
    }

    func reset() {
        exec("DELETE FROM faces; DELETE FROM clusters; DELETE FROM people; DELETE FROM assets;")
    }

    // MARK: - Notas

    func scoredAssetIDs(includingFailed: Bool = true) -> Set<String> {
        Set(query("SELECT asset_id FROM scores" + (includingFailed ? "" : " WHERE overall IS NOT NULL")) { Self.text($0, 0) })
    }

    /// Fotos com nota cuja nitidez foi medida com uma versão antiga.
    func outdatedSharpnessAssetIDs() -> Set<String> {
        Set(query("SELECT asset_id FROM scores WHERE overall IS NOT NULL AND sharpness_version < ?",
                  [PhotoScorer.sharpnessVersion]) { Self.text($0, 0) })
    }

    /// `score` nulo registra que a foto foi tentada mas não pôde ser lida.
    func insertScore(assetID: String, score: PhotoScore?) {
        run("""
        INSERT OR REPLACE INTO scores
            (asset_id, overall, aesthetics, framing, sharpness, face, utility, notes, raw_aesthetics, raw_sharpness,
             sharpness_version)
        VALUES (?,?,?,?,?,?,?,?,?,?,?)
        """, [
            assetID, score.map { Double($0.overall) }, score.map { Double($0.aesthetics) },
            score.map { Double($0.framing) }, score.map { Double($0.sharpness) },
            score?.face.map { Double($0) }, score.map { $0.isUtility ? 1 : 0 },
            score.map { $0.notes.joined(separator: "\n") },
            score.map { Double($0.rawAesthetics) }, score.map { Double($0.rawSharpness) },
            PhotoScorer.sharpnessVersion,
        ])
    }

    /// Recalcula as notas salvas a partir das medidas brutas quando a calibração muda.
    private func recalibrateScoresIfNeeded() {
        let current = query("SELECT value FROM meta WHERE key = 'calibration'") { Self.text($0, 0) }.first
        guard current != String(PhotoScorer.calibration) else { return }
        let rows = query("""
        SELECT asset_id, raw_aesthetics, raw_sharpness, framing, face, utility, sharpness_version
        FROM scores WHERE overall IS NOT NULL
        """) {
            (Self.text($0, 0), Float(sqlite3_column_double($0, 1)), Float(sqlite3_column_double($0, 2)),
             Float(sqlite3_column_double($0, 3)),
             sqlite3_column_type($0, 4) == SQLITE_NULL ? nil : Float(sqlite3_column_double($0, 4)),
             sqlite3_column_int($0, 5) != 0, Int(sqlite3_column_int($0, 6)))
        }
        transaction {
            for (id, rawAesthetics, rawSharpness, framing, face, utility, version) in rows {
                let aesthetics = PhotoScorer.aestheticsScore(raw: rawAesthetics)
                let sharpness = PhotoScorer.sharpnessScore(raw: rawSharpness, version: version)
                let overall = PhotoScorer.overallScore(
                    aesthetics: aesthetics, framing: framing, sharpness: sharpness, face: face,
                    isUtility: utility, rawAesthetics: rawAesthetics
                )
                run("UPDATE scores SET overall = ?, aesthetics = ?, sharpness = ? WHERE asset_id = ?",
                    [Double(overall), Double(aesthetics), Double(sharpness), id])
            }
            run("UPDATE scores SET notes = REPLACE(notes, 'Imagem utilitária (captura de tela, documento…)', ?) WHERE utility = 1",
                [PhotoScorer.utilityNote])
            run("INSERT OR REPLACE INTO meta (key, value) VALUES ('calibration', ?)", [String(PhotoScorer.calibration)])
        }
    }

    /// Registra no log a distribuição das medidas, para calibrar a nota.
    func logScoreStatistics() {
        func percentiles(_ column: String) -> String {
            // A nitidez só é comparável entre fotos medidas com a versão atual.
            let current = column.contains("raw_sharpness") ? " AND sharpness_version = \(PhotoScorer.sharpnessVersion)" : ""
            let values = query("SELECT \(column) FROM scores WHERE overall IS NOT NULL AND utility = 0 AND \(column) IS NOT NULL\(current) ORDER BY 1") {
                sqlite3_column_double($0, 0)
            }
            guard !values.isEmpty else { return "\(column): vazio" }
            let marks = [0.05, 0.25, 0.5, 0.75, 0.95].map { values[min(values.count - 1, Int(Double(values.count) * $0))] }
            return "\(column) n=\(values.count) " + marks.map { String(format: "%.2f", $0) }.joined(separator: " ")
        }
        let utility = query("SELECT COUNT(*) FROM scores WHERE utility = 1") { Int(sqlite3_column_int64($0, 0)) }.first ?? 0
        let lines = ["raw_aesthetics", "log10(raw_sharpness + 1)", "framing", "face", "overall"].map(percentiles)
        Diagnostics.log("estatisticas utilitarias=\(utility) | \(lines.joined(separator: " | "))")
    }

    /// Nota geral de todas as fotos já avaliadas.
    func allScores() -> [String: Float] {
        var scores: [String: Float] = [:]
        _ = query("SELECT asset_id, overall FROM scores WHERE overall IS NOT NULL") {
            scores[Self.text($0, 0)] = Float(sqlite3_column_double($0, 1))
        }
        return scores
    }

    func score(for assetID: String) -> PhotoScore? {
        query("""
        SELECT overall, aesthetics, framing, sharpness, face, utility, notes
        FROM scores WHERE asset_id = ? AND overall IS NOT NULL
        """, [assetID]) {
            PhotoScore(
                overall: Float(sqlite3_column_double($0, 0)),
                aesthetics: Float(sqlite3_column_double($0, 1)),
                framing: Float(sqlite3_column_double($0, 2)),
                sharpness: Float(sqlite3_column_double($0, 3)),
                face: sqlite3_column_type($0, 4) == SQLITE_NULL ? nil : Float(sqlite3_column_double($0, 4)),
                isUtility: sqlite3_column_int($0, 5) != 0,
                notes: Self.text($0, 6).split(separator: "\n").map(String.init)
            )
        }.first
    }

    // MARK: - Momentos

    /// Fotos marcadas como de registro (capturas de tela, documentos…).
    func utilityAssetIDs() -> Set<String> {
        Set(query("SELECT asset_id FROM scores WHERE utility = 1") { Self.text($0, 0) })
    }

    /// Pessoas nomeadas que aparecem em cada foto.
    func peopleByAsset() -> [String: Set<Int64>] {
        var map: [String: Set<Int64>] = [:]
        if PeopleSource.current == .photos {
            _ = query("SELECT DISTINCT asset_id, person_id FROM photos_faces") {
                map[Self.text($0, 0), default: []].insert(sqlite3_column_int64($0, 1))
            }
            return map
        }
        _ = query("""
        SELECT DISTINCT f.asset_id, c.person_id FROM faces f
        JOIN clusters c ON c.id = f.cluster_id WHERE c.person_id IS NOT NULL
        """) {
            map[Self.text($0, 0), default: []].insert(sqlite3_column_int64($0, 1))
        }
        return map
    }

    /// Quantos rostos cada foto tem.
    func faceCounts() -> [String: Int] {
        var map: [String: Int] = [:]
        _ = query("SELECT local_id, face_count FROM assets WHERE face_count > 0") {
            map[Self.text($0, 0)] = Int(sqlite3_column_int64($0, 1))
        }
        return map
    }

    func placeName(forKey key: String) -> String? {
        query("SELECT name FROM places WHERE key = ?", [key]) { Self.text($0, 0) }.first
    }

    func savePlaceName(_ name: String, forKey key: String) {
        run("INSERT OR REPLACE INTO places (key, name) VALUES (?, ?)", [key, name])
    }

    /// Vetores de aparência já calculados para estas fotos.
    func featurePrints(for assetIDs: [String]) -> [String: [Float]] {
        var map: [String: [Float]] = [:]
        for chunk in stride(from: 0, to: assetIDs.count, by: 500).map({ Array(assetIDs[$0..<min($0 + 500, assetIDs.count)]) }) {
            let marks = chunk.map { _ in "?" }.joined(separator: ",")
            _ = query("SELECT asset_id, vector FROM prints WHERE asset_id IN (\(marks))", chunk) {
                map[Self.text($0, 0)] = Self.floats($0, 1)
            }
        }
        return map
    }

    func saveFeaturePrints(_ prints: [String: [Float]]) {
        transaction {
            for (id, vector) in prints {
                run("INSERT OR REPLACE INTO prints (asset_id, vector) VALUES (?, ?)", [id, Self.data(vector)])
            }
        }
    }

    // MARK: - Críticas do Claude

    /// Nota geral que o Claude deu a cada foto já criticada.
    // MARK: - Estrelas gravadas no Fotos

    /// Registra as estrelas que o Curador gravou no Fotos, para poder removê-las depois.
    func saveWrittenRatings(_ stars: [String: Int]) {
        transaction {
            for (id, value) in stars {
                run("INSERT OR REPLACE INTO photos_ratings (asset_id, stars) VALUES (?, ?)", [id, value])
            }
        }
    }

    /// As estrelas que o Curador gravou, entre as fotos dadas.
    func writtenRatings(among ids: Set<String>) -> [String: Int] {
        var result: [String: Int] = [:]
        _ = query("SELECT asset_id, stars FROM photos_ratings") {
            let id = Self.text($0, 0)
            if ids.contains(id) { result[id] = Int(sqlite3_column_int($0, 1)) }
        }
        return result
    }

    func forgetWrittenRatings(_ ids: Set<String>) {
        transaction {
            for id in ids { run("DELETE FROM photos_ratings WHERE asset_id = ?", [id]) }
        }
    }

    func critiqueScores() -> [String: Float] {
        var scores: [String: Float] = [:]
        _ = query("SELECT asset_id, json FROM critiques") { statement in
            let bytes = Int(sqlite3_column_bytes(statement, 1))
            guard bytes > 0, let pointer = sqlite3_column_blob(statement, 1),
                  let critique = try? JSONDecoder().decode(PhotoCritique.self, from: Data(bytes: pointer, count: bytes)) else { return }
            scores[Self.text(statement, 0)] = Float(critique.overall)
        }
        return scores
    }

    /// Junções manuais: cada par liga os momentos que contêm essas duas fotos.
    func momentLinks() -> [(id: Int64, a: String, b: String)] {
        query("SELECT id, a, b FROM moment_links") {
            (sqlite3_column_int64($0, 0), Self.text($0, 1), Self.text($0, 2))
        }
    }

    func addMomentLinks(_ pairs: [(String, String)]) {
        transaction {
            for (a, b) in pairs { run("INSERT INTO moment_links (a, b) VALUES (?, ?)", [a, b]) }
        }
    }

    func deleteMomentLinks(_ ids: [Int64]) {
        transaction {
            for id in ids { run("DELETE FROM moment_links WHERE id = ?", [id]) }
        }
    }

    /// Títulos dados aos momentos (digitados ou sugeridos pelo Claude).
    func momentTitles() -> [String: String] {
        var titles: [String: String] = [:]
        _ = query("SELECT moment_id, title FROM moment_titles") { titles[Self.text($0, 0)] = Self.text($0, 1) }
        return titles
    }

    func saveMomentTitle(_ title: String, for id: String) {
        if title.isEmpty {
            run("DELETE FROM moment_titles WHERE moment_id = ?", [id])
        } else {
            run("INSERT OR REPLACE INTO moment_titles (moment_id, title) VALUES (?, ?)", [id, title])
        }
    }

    /// O que o dono escreveu sobre a ocasião de um momento.
    func momentNote(for id: String) -> String {
        query("SELECT note FROM moment_notes WHERE moment_id = ?", [id]) { Self.text($0, 0) }.first ?? ""
    }

    func saveMomentNote(_ note: String, for id: String) {
        if note.isEmpty {
            run("DELETE FROM moment_notes WHERE moment_id = ?", [id])
        } else {
            run("INSERT OR REPLACE INTO moment_notes (moment_id, note) VALUES (?, ?)", [id, note])
        }
    }

    func saveCuration(_ curation: MomentCuration, forMoment id: String) {
        guard let data = try? JSONEncoder().encode(curation) else { return }
        run("INSERT OR REPLACE INTO curations (moment_id, json, created) VALUES (?,?,?)",
            [id, data, Date().timeIntervalSince1970])
    }

    func curation(forMoment id: String) -> MomentCuration? {
        query("SELECT json FROM curations WHERE moment_id = ?", [id]) { statement -> MomentCuration? in
            let bytes = Int(sqlite3_column_bytes(statement, 0))
            guard bytes > 0, let pointer = sqlite3_column_blob(statement, 0) else { return nil }
            return try? JSONDecoder().decode(MomentCuration.self, from: Data(bytes: pointer, count: bytes))
        }.first ?? nil
    }

    func saveCritique(_ critique: PhotoCritique, for assetID: String, model: String) {
        guard let data = try? JSONEncoder().encode(critique) else { return }
        run("INSERT OR REPLACE INTO critiques (asset_id, json, model, created) VALUES (?,?,?,?)",
            [assetID, data, model, Date().timeIntervalSince1970])
    }

    func critique(for assetID: String) -> PhotoCritique? {
        query("SELECT json FROM critiques WHERE asset_id = ?", [assetID]) { statement -> PhotoCritique? in
            let bytes = Int(sqlite3_column_bytes(statement, 0))
            guard bytes > 0, let pointer = sqlite3_column_blob(statement, 0) else { return nil }
            return try? JSONDecoder().decode(PhotoCritique.self, from: Data(bytes: pointer, count: bytes))
        }.first ?? nil
    }

    // MARK: - Pessoas

    func unnamedClusters(minCount: Int = 2, limit: Int = 300) -> [ClusterSummary] {
        query("""
        SELECT c.id, c.count, f.asset_id, f.x, f.y, f.w, f.h
        FROM clusters c
        JOIN faces f ON f.id = (SELECT id FROM faces WHERE cluster_id = c.id ORDER BY quality DESC LIMIT 1)
        WHERE c.person_id IS NULL AND c.count >= ?
        ORDER BY c.count DESC LIMIT ?
        """, [minCount, limit]) {
            ClusterSummary(
                id: sqlite3_column_int64($0, 0),
                count: Int(sqlite3_column_int64($0, 1)),
                face: Self.faceRef($0, from: 2)
            )
        }
    }

    /// Amostra dos rostos de um grupo, espalhada por todo o grupo (não só os primeiros).
    func faces(inCluster id: Int64, limit: Int = 80) -> [FaceRef] {
        query("""
        SELECT asset_id, x, y, w, h FROM faces WHERE cluster_id = ?
        ORDER BY (id * 2654435761) % 1000003 LIMIT ?
        """, [id, limit]) { Self.faceRef($0, from: 0) }
    }

    func people() -> [Person] {
        if PeopleSource.current == .photos { return photosPeople() }
        let rows = query("""
        SELECT p.id, p.name,
               (SELECT COUNT(DISTINCT f.asset_id) FROM faces f
                JOIN clusters c ON c.id = f.cluster_id WHERE c.person_id = p.id)
        FROM people p ORDER BY p.name COLLATE NOCASE
        """) { (sqlite3_column_int64($0, 0), Self.text($0, 1), Int(sqlite3_column_int64($0, 2))) }

        return rows.map { id, name, count in
            let face = query("""
            SELECT f.asset_id, f.x, f.y, f.w, f.h FROM faces f
            JOIN clusters c ON c.id = f.cluster_id
            WHERE c.person_id = ? ORDER BY f.quality DESC LIMIT 1
            """, [id]) { Self.faceRef($0, from: 0) }.first
            return Person(id: id, name: name, photoCount: count, face: face)
        }
    }

    /// Dá nome a um grupo de rostos. Grupos com o mesmo nome viram a mesma pessoa.
    func assign(clusterID: Int64, toPersonNamed name: String) {
        transaction {
            run("INSERT OR IGNORE INTO people (name) VALUES (?)", [name])
            run("UPDATE clusters SET person_id = (SELECT id FROM people WHERE name = ?) WHERE id = ?", [name, clusterID])
        }
    }

    /// Renomeia uma pessoa. Se o nome já existir, as duas viram uma só.
    func renamePerson(_ id: Int64, to name: String) {
        transaction {
            let existing = query("SELECT id FROM people WHERE name = ? AND id != ?", [name, id]) {
                sqlite3_column_int64($0, 0)
            }.first
            if let existing {
                run("UPDATE clusters SET person_id = ? WHERE person_id = ?", [existing, id])
                run("DELETE FROM people WHERE id = ?", [id])
            } else {
                run("UPDATE people SET name = ? WHERE id = ?", [name, id])
            }
        }
    }

    /// Tira o nome de uma pessoa; os grupos dela voltam para "Rostos sem nome".
    func removePerson(_ id: Int64) {
        transaction {
            run("UPDATE clusters SET person_id = NULL WHERE person_id = ?", [id])
            run("DELETE FROM people WHERE id = ?", [id])
        }
    }

    /// Fotos em que aparece qualquer uma das pessoas, ou todas elas juntas.
    func assetIDs(forPeople ids: [Int64], matchAll: Bool) -> [String] {
        guard !ids.isEmpty else { return [] }
        let marks = ids.map { _ in "?" }.joined(separator: ",")
        if PeopleSource.current == .photos {
            return query("""
            SELECT asset_id FROM photos_faces WHERE person_id IN (\(marks))
            GROUP BY asset_id HAVING COUNT(DISTINCT person_id) >= ?
            """, ids + [Int64(matchAll ? ids.count : 1)]) { Self.text($0, 0) }
        }
        return query("""
        SELECT f.asset_id FROM faces f JOIN clusters c ON c.id = f.cluster_id
        WHERE c.person_id IN (\(marks))
        GROUP BY f.asset_id HAVING COUNT(DISTINCT c.person_id) >= ?
        """, ids + [Int64(matchAll ? ids.count : 1)]) { Self.text($0, 0) }
    }

    // MARK: - Pessoas do app Fotos

    /// Substitui a cópia local das pessoas do Fotos pelo que acabou de ser lido.
    func replacePhotosPeople(_ people: [(id: Int64, name: String)], faces: [PhotosFace]) {
        transaction {
            run("DELETE FROM photos_faces")
            run("DELETE FROM photos_people")
            for person in people {
                run("INSERT INTO photos_people (id, name) VALUES (?, ?)", [person.id, person.name])
            }
            for face in faces {
                run("INSERT INTO photos_faces (person_id, asset_id, x, y, w, h, quality) VALUES (?,?,?,?,?,?,?)", [
                    face.personID, face.assetID, Double(face.rect.minX), Double(face.rect.minY),
                    Double(face.rect.width), Double(face.rect.height), face.quality,
                ])
            }
        }
    }

    func photosPeopleCounts() -> (people: Int, faces: Int) {
        let people = query("SELECT COUNT(*) FROM photos_people") { Int(sqlite3_column_int64($0, 0)) }.first ?? 0
        let faces = query("SELECT COUNT(*) FROM photos_faces") { Int(sqlite3_column_int64($0, 0)) }.first ?? 0
        return (people, faces)
    }

    private func photosPeople() -> [Person] {
        let rows = query("""
        SELECT p.id, p.name, COUNT(DISTINCT f.asset_id)
        FROM photos_people p JOIN photos_faces f ON f.person_id = p.id
        GROUP BY p.id ORDER BY p.name COLLATE NOCASE
        """) { (sqlite3_column_int64($0, 0), Self.text($0, 1), Int(sqlite3_column_int64($0, 2))) }
        return rows.map { id, name, count in
            let face = query("""
            SELECT asset_id, x, y, w, h FROM photos_faces
            WHERE person_id = ? ORDER BY quality DESC LIMIT 1
            """, [id]) { Self.faceRef($0, from: 0) }.first
            return Person(id: id, name: name, photoCount: count, face: face)
        }
    }

    // MARK: - SQLite

    private func exec(_ sql: String) {
        lock.lock(); defer { lock.unlock() }
        if sqlite3_exec(db, sql, nil, nil, nil) != SQLITE_OK { logError(sql) }
    }

    private func run(_ sql: String, _ args: [Any?] = []) {
        _ = query(sql, args) { _ in () }
    }

    private func query<T>(_ sql: String, _ args: [Any?] = [], map: (OpaquePointer) -> T) -> [T] {
        lock.lock(); defer { lock.unlock() }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            logError(sql)
            return []
        }
        defer { sqlite3_finalize(statement) }

        for (offset, arg) in args.enumerated() {
            let index = Int32(offset + 1)
            switch arg {
            case let value as Int64: sqlite3_bind_int64(statement, index, value)
            case let value as Int: sqlite3_bind_int64(statement, index, Int64(value))
            case let value as Double: sqlite3_bind_double(statement, index, value)
            case let value as String: sqlite3_bind_text(statement, index, value, -1, SQLITE_TRANSIENT)
            case let value as Data:
                _ = value.withUnsafeBytes {
                    sqlite3_bind_blob(statement, index, $0.baseAddress, Int32($0.count), SQLITE_TRANSIENT)
                }
            default: sqlite3_bind_null(statement, index)
            }
        }

        var rows: [T] = []
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_ROW {
                rows.append(map(statement))
            } else {
                if code != SQLITE_DONE { logError(sql) }
                break
            }
        }
        return rows
    }

    private func logError(_ sql: String) {
        NSLog("FaceStore: %@ — %@", String(cString: sqlite3_errmsg(db)), sql)
    }

    private static func text(_ statement: OpaquePointer, _ column: Int32) -> String {
        sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
    }

    private static func faceRef(_ statement: OpaquePointer, from column: Int32) -> FaceRef {
        FaceRef(
            assetID: text(statement, column),
            rect: CGRect(
                x: sqlite3_column_double(statement, column + 1),
                y: sqlite3_column_double(statement, column + 2),
                width: sqlite3_column_double(statement, column + 3),
                height: sqlite3_column_double(statement, column + 4)
            )
        )
    }

    private static func data(_ floats: [Float]) -> Data {
        floats.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    private static func floats(_ statement: OpaquePointer, _ column: Int32) -> [Float] {
        let bytes = Int(sqlite3_column_bytes(statement, column))
        guard bytes > 0, let pointer = sqlite3_column_blob(statement, column) else { return [] }
        let count = bytes / MemoryLayout<Float>.size
        return Array(UnsafeBufferPointer(start: pointer.assumingMemoryBound(to: Float.self), count: count))
    }
}
