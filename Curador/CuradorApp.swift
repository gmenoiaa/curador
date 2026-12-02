import SwiftUI

@main
struct CuradorApp: App {
    @State private var library = PhotoLibrary()
    @State private var indexer = FaceIndexer(store: CuradorApp.openStore())

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(library)
                .environment(indexer)
                .frame(minWidth: 900, minHeight: 480)
        }

        Settings {
            SettingsView()
                .environment(indexer)
        }
    }

    private static func openStore() -> FaceStore {
        do {
            return try FaceStore()
        } catch {
            fatalError(error.localizedDescription)
        }
    }
}
