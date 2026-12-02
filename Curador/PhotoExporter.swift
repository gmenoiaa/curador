import AppKit
import ImageIO
import Photos
import UniformTypeIdentifiers

enum ExportError: LocalizedError {
    case nothingExported
    case whatsAppMissing

    var errorDescription: String? {
        switch self {
        case .nothingExported: String(localized: "Nenhuma foto pôde ser exportada.")
        case .whatsAppMissing: String(localized: "O WhatsApp não está instalado neste Mac.")
        }
    }
}

/// Exporta fotos da biblioteca como arquivos JPEG, na versão atual (com as edições).
enum PhotoExporter {
    static let whatsAppBundleID = "net.whatsapp.WhatsApp"

    static var whatsAppURL: URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: whatsAppBundleID)
    }

    /// Grava as fotos em `directory`, em ordem cronológica. Devolve os arquivos criados;
    /// fotos que não puderam ser lidas ficam de fora.
    static func export(
        _ assets: [PHAsset], to directory: URL, progress: @MainActor (Int) -> Void = { _ in }
    ) async throws -> [URL] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let ordered = assets.sorted { ($0.creationDate ?? .distantPast) < ($1.creationDate ?? .distantPast) }
        var used: Set<String> = []
        var urls: [URL] = []
        for (index, asset) in ordered.enumerated() {
            await progress(index + 1)
            guard let data = await imageData(for: asset), let jpeg = jpegData(from: data) else { continue }
            let url = directory.appendingPathComponent(fileName(for: asset, used: &used))
            do {
                try jpeg.write(to: url, options: .atomic)
                urls.append(url)
            } catch {
                Diagnostics.log("exportação: não gravou \(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        guard !urls.isEmpty else { throw ExportError.nothingExported }
        return urls
    }

    /// Exporta para uma pasta temporária e entrega ao WhatsApp.
    /// Uma foto é aberta direto nele, que pergunta para quem enviar. Com várias isso não serve
    /// (o WhatsApp só aceita uma por vez): elas vão para a área de transferência, e o resultado
    /// devolvido é `true` para avisar que falta colar na conversa.
    @MainActor
    static func sendToWhatsApp(_ assets: [PHAsset], progress: @MainActor (Int) -> Void = { _ in }) async throws -> (count: Int, needsPaste: Bool) {
        guard let app = whatsAppURL else { throw ExportError.whatsAppMissing }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("curador-export", isDirectory: true)
        // Envios anteriores já foram lidos pelo WhatsApp; não precisam ficar ocupando espaço.
        try? FileManager.default.removeItem(at: root)
        let urls = try await export(assets, to: root.appendingPathComponent(UUID().uuidString, isDirectory: true), progress: progress)
        if urls.count == 1 {
            try await NSWorkspace.shared.open(urls, withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
            return (1, false)
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects(urls as [NSURL])
        return (urls.count, true)
    }

    @MainActor
    static func openWhatsApp() {
        guard let app = whatsAppURL else { return }
        NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
    }

    private static func imageData(for asset: PHAsset) async -> Data? {
        await withCheckedContinuation { continuation in
            let options = PHImageRequestOptions()
            options.version = .current
            options.deliveryMode = .highQualityFormat
            options.isNetworkAccessAllowed = true
            PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, _, _, _ in
                continuation.resume(returning: data)
            }
        }
    }

    /// JPEG passa direto; outros formatos (HEIC, RAW, PNG) são convertidos, mantendo orientação e metadados.
    private static func jpegData(from data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        if let type = CGImageSourceGetType(source) as String?, UTType(type) == .jpeg { return data }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImageFromSource(destination, source, 0, [
            kCGImageDestinationLossyCompressionQuality: 0.9,
        ] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }

    private static func fileName(for asset: PHAsset, used: inout Set<String>) -> String {
        let original = PHAssetResource.assetResources(for: asset).first?.originalFilename
        let base = original.map { ($0 as NSString).deletingPathExtension } ?? "foto"
        var name = base
        var copy = 2
        while !used.insert(name.lowercased()).inserted {
            name = "\(base)-\(copy)"
            copy += 1
        }
        return name + ".jpg"
    }
}
