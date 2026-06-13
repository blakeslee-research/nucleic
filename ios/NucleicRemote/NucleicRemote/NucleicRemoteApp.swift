import SwiftUI

@main
struct NucleicRemoteApp: App {
    @StateObject private var store = RemoteStore()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
                .onAppear { store.onAppear() }
        }
    }
}

struct RootView: View {
    @EnvironmentObject var store: RemoteStore

    var body: some View {
        if store.isPaired {
            TabView {
                SessionsView()
                    .tabItem { Label("Sessions", systemImage: "square.stack.3d.up") }
                    .badge(store.needsYouCount)
                SettingsView()
                    .tabItem { Label("Settings", systemImage: "gearshape") }
            }
        } else {
            PairingIntroView()
        }
    }
}
