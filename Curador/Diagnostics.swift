import os

/// Mensagens de diagnóstico visíveis no Console (o NSLog sai censurado em apps com sandbox).
enum Diagnostics {
    private static let logger = Logger(subsystem: "app.curador.Curador", category: "diagnostico")

    static func log(_ message: String) {
        logger.notice("\(message, privacy: .public)")
    }
}
