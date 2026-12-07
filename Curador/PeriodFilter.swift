import Photos

/// Filtro por ano e mês da foto. Só o mês (sem ano) pega aquele mês em todos os anos.
struct PeriodFilter: Equatable {
    var year: Int?
    var month: Int?

    var isActive: Bool { year != nil || month != nil }
    var key: String { "\(year ?? 0)-\(month ?? 0)" }

    /// Nomes dos meses, de janeiro a dezembro, no idioma do sistema.
    static var monthNames: [String] {
        Calendar.current.standaloneMonthSymbols.map { $0.prefix(1).uppercased() + $0.dropFirst() }
    }

    /// Os identificadores das fotos do período; `nil` quer dizer todas. Chame fora da thread principal.
    func identifiers() -> Set<String>? {
        guard isActive else { return nil }
        let calendar = Calendar.current
        let options = PHFetchOptions()
        if let year {
            // Com o ano definido, o próprio Fotos filtra pelo intervalo de datas.
            let start = calendar.date(from: DateComponents(year: year, month: month ?? 1, day: 1)) ?? .distantPast
            let end = calendar.date(byAdding: month == nil ? .year : .month, value: 1, to: start) ?? .distantFuture
            options.predicate = NSPredicate(format: "creationDate >= %@ AND creationDate < %@", start as NSDate, end as NSDate)
        }
        var ids: Set<String> = []
        PHAsset.fetchAssets(with: .image, options: options).enumerateObjects { asset, _, _ in
            if year == nil, let month {
                guard let date = asset.creationDate, calendar.component(.month, from: date) == month else { return }
            }
            ids.insert(asset.localIdentifier)
        }
        return ids
    }
}
