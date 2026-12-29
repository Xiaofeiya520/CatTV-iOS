import SwiftUI

@main
struct CatTVApp: App {
    @StateObject private var store = SourceStore()
    @StateObject private var history = HistoryStore()
    @StateObject private var favorites = FavoriteStore()
    @StateObject private var localLibrary = LocalLibrary()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(store)
                .environmentObject(history)
                .environmentObject(favorites)
                .environmentObject(localLibrary)
                .accentColor(Color(red: 0.16, green: 0.85, blue: 0.55))
        }
    }
}
