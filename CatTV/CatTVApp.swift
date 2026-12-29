import SwiftUI

@main
struct CatTVApp: App {
    @StateObject private var store = SourceStore()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(store)
                .accentColor(.orange)
        }
    }
}
