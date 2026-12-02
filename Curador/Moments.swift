import CoreLocation
import Photos

/// Um momento: fotos próximas no tempo e no espaço (uma festa, um passeio, uma viagem).
struct Moment: Identifiable, Hashable {
    let id: String
    /// Em ordem cronológica.
    let assetIDs: [String]
    let start: Date
    let end: Date
    let latitude: Double?
    let longitude: Double?
    /// Vários dias longe de casa.
    let isTrip: Bool
    /// A foto de maior nota.
    let coverID: String
    /// Pessoas nomeadas, da mais para a menos frequente.
    let peopleIDs: [Int64]
    /// Quantos momentos foram juntados à mão para formar este (1 = nenhum).
    var mergedParts = 1

    static func == (lhs: Moment, rhs: Moment) -> Bool { lhs.id == rhs.id && lhs.assetIDs.count == rhs.assetIDs.count }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }

    var dateText: String {
        let formatter = DateIntervalFormatter()
        formatter.dateStyle = .long
        formatter.timeStyle = .none
        return formatter.string(from: start, to: end)
    }
}

enum MomentBuilder {
    private struct Stub {
        let id: String
        let date: Date
        let latitude: Double?
        let longitude: Double?
    }

    private static let maximumGap: TimeInterval = 3 * 3600
    private static let minimumPhotos = 10

    /// Divide a biblioteca em momentos. `excluded` são fotos que não contam (capturas de tela, documentos).
    static func build(
        photos: PHFetchResult<PHAsset>,
        scores: [String: Float],
        excluded: Set<String>,
        peopleByAsset: [String: Set<Int64>],
        links: [(String, String)] = []
    ) -> [Moment] {
        var stubs: [Stub] = []
        stubs.reserveCapacity(photos.count)
        photos.enumerateObjects { asset, _, _ in
            guard let date = asset.creationDate,
                  !asset.mediaSubtypes.contains(.photoScreenshot),
                  !excluded.contains(asset.localIdentifier) else { return }
            let coordinate = asset.location?.coordinate
            stubs.append(Stub(id: asset.localIdentifier, date: date, latitude: coordinate?.latitude, longitude: coordinate?.longitude))
        }
        stubs.sort { $0.date < $1.date }
        guard !stubs.isEmpty else { return [] }

        // 1. Eventos: quebra quando passa muito tempo ou o lugar muda.
        var events: [[Stub]] = [[stubs[0]]]
        for stub in stubs.dropFirst() {
            let previous = events[events.count - 1].last!
            let gap = stub.date.timeIntervalSince(previous.date)
            let moved = distance(previous, stub)
            let split = gap > maximumGap
                || (gap > 20 * 60 && (moved ?? 0) > 5_000)
                || (moved ?? 0) > 50_000
            if split { events.append([stub]) } else { events[events.count - 1].append(stub) }
        }

        // 2. Casa: a região (~5 km) com mais fotos. Eventos seguidos longe de casa viram uma viagem.
        let home = homeLocation(stubs)
        struct Group {
            var stubs: [Stub]
            var center: (Double, Double)?
            var away: Bool
            var parts = 1
            /// Momentos juntados à mão.
            var merged = 1
        }
        var groups: [Group] = []
        for event in events {
            let center = centroid(event)
            let away = center.flatMap { c in home.map { haversine(c, $0) > 80_000 } } ?? false
            if away, let last = groups.last, last.away,
               let previousEnd = last.stubs.last?.date, let firstDate = event.first?.date,
               firstDate.timeIntervalSince(previousEnd) < 36 * 3600,
               let a = last.center, let b = center, haversine(a, b) < 400_000 {
                groups[groups.count - 1].stubs.append(contentsOf: event)
                groups[groups.count - 1].center = centroid(groups[groups.count - 1].stubs)
                groups[groups.count - 1].parts += 1
            } else {
                groups.append(Group(stubs: event, center: center, away: away))
            }
        }

        // 3. Junções manuais: cada par liga os grupos que contêm as duas fotos.
        if !links.isEmpty {
            var groupOf: [String: Int] = [:]
            for (index, group) in groups.enumerated() {
                for stub in group.stubs { groupOf[stub.id] = index }
            }
            var parent = Array(groups.indices)
            func root(_ index: Int) -> Int {
                var current = index
                while parent[current] != current { current = parent[current] }
                return current
            }
            for (a, b) in links {
                guard let first = groupOf[a], let second = groupOf[b] else { continue }
                let (rootA, rootB) = (root(first), root(second))
                if rootA != rootB { parent[max(rootA, rootB)] = min(rootA, rootB) }
            }
            var united: [Int: Group] = [:]
            var order: [Int] = []
            for (index, group) in groups.enumerated() {
                let key = root(index)
                if var existing = united[key] {
                    existing.stubs.append(contentsOf: group.stubs)
                    existing.away = existing.away || group.away
                    existing.merged += 1
                    united[key] = existing
                } else {
                    united[key] = group
                    order.append(key)
                }
            }
            groups = order.compactMap { key in
                guard var group = united[key] else { return nil }
                if group.merged > 1 {
                    group.stubs.sort { $0.date < $1.date }
                    group.center = centroid(group.stubs)
                }
                return group
            }
        }

        // 4. Só momentos com fotos suficientes para render um álbum.
        var moments: [Moment] = []
        for group in groups where group.stubs.count >= minimumPhotos {
            guard let first = group.stubs.first, let last = group.stubs.last else { continue }
            let ids = group.stubs.map(\.id)
            let cover = ids.max { (scores[$0] ?? -1) < (scores[$1] ?? -1) } ?? first.id
            var frequency: [Int64: Int] = [:]
            for id in ids {
                for person in peopleByAsset[id] ?? [] { frequency[person, default: 0] += 1 }
            }
            let people = frequency.sorted { $0.value > $1.value }.prefix(6).map(\.key)
            moments.append(Moment(
                id: first.id, assetIDs: ids, start: first.date, end: last.date,
                latitude: group.center?.0, longitude: group.center?.1,
                isTrip: group.away && last.date.timeIntervalSince(first.date) > 20 * 3600,
                coverID: cover, peopleIDs: Array(people), mergedParts: group.merged
            ))
        }
        return moments.sorted { $0.start > $1.start }
    }

    private static func distance(_ a: Stub, _ b: Stub) -> Double? {
        guard let lat1 = a.latitude, let lon1 = a.longitude, let lat2 = b.latitude, let lon2 = b.longitude else { return nil }
        return haversine((lat1, lon1), (lat2, lon2))
    }

    private static func centroid(_ stubs: [Stub]) -> (Double, Double)? {
        let located = stubs.compactMap { stub -> (Double, Double)? in
            guard let lat = stub.latitude, let lon = stub.longitude else { return nil }
            return (lat, lon)
        }
        guard !located.isEmpty else { return nil }
        let count = Double(located.count)
        return (located.reduce(0) { $0 + $1.0 } / count, located.reduce(0) { $0 + $1.1 } / count)
    }

    private static func homeLocation(_ stubs: [Stub]) -> (Double, Double)? {
        var cells: [String: (count: Int, lat: Double, lon: Double)] = [:]
        for stub in stubs {
            guard let lat = stub.latitude, let lon = stub.longitude else { continue }
            let key = "\(Int((lat * 20).rounded()))|\(Int((lon * 20).rounded()))"
            let current = cells[key] ?? (0, 0, 0)
            cells[key] = (current.count + 1, current.lat + lat, current.lon + lon)
        }
        guard let best = cells.values.max(by: { $0.count < $1.count }) else { return nil }
        return (best.lat / Double(best.count), best.lon / Double(best.count))
    }

    /// Distância em metros entre dois pontos (latitude, longitude).
    static func haversine(_ a: (Double, Double), _ b: (Double, Double)) -> Double {
        let radius = 6_371_000.0
        let lat1 = a.0 * .pi / 180, lat2 = b.0 * .pi / 180
        let dLat = lat2 - lat1, dLon = (b.1 - a.1) * .pi / 180
        let h = sin(dLat / 2) * sin(dLat / 2) + cos(lat1) * cos(lat2) * sin(dLon / 2) * sin(dLon / 2)
        return 2 * radius * asin(min(1, h.squareRoot()))
    }
}

/// Converte coordenadas em nome de lugar, uma consulta por vez e com cache.
/// A consulta usa o serviço de mapas da Apple (envia só a coordenada aproximada).
actor PlaceResolver {
    static let shared = PlaceResolver()

    private let geocoder = CLGeocoder()
    private var memory: [String: String] = [:]
    private var failed: Set<String> = []
    private var tail: Task<Void, Never>?

    func name(latitude: Double, longitude: Double, store: FaceStore) async -> String? {
        // ~1 km de precisão: momentos vizinhos reaproveitam a mesma consulta.
        let key = String(format: "%.2f,%.2f", latitude, longitude)
        if let cached = memory[key] ?? store.placeName(forKey: key) {
            memory[key] = cached
            return cached
        }
        if failed.contains(key) { return nil }

        let previous = tail
        let task = Task { [geocoder] () -> String? in
            await previous?.value
            let placemark = try? await geocoder.reverseGeocodeLocation(
                CLLocation(latitude: latitude, longitude: longitude)
            ).first
            // O serviço limita a frequência de consultas.
            try? await Task.sleep(for: .milliseconds(350))
            guard let placemark else { return nil }
            let place = placemark.locality ?? placemark.subAdministrativeArea ?? placemark.administrativeArea ?? placemark.name
            guard let place else { return nil }
            if let country = placemark.country, placemark.isoCountryCode != Locale.current.region?.identifier {
                return "\(place), \(country)"
            }
            return place
        }
        tail = Task { _ = await task.value }

        let result = await task.value
        if let result {
            memory[key] = result
            store.savePlaceName(result, forKey: key)
        } else {
            failed.insert(key)
        }
        return result
    }
}
