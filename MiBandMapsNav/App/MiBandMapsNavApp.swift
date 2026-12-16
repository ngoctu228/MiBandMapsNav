import SwiftUI

@main
struct MiBandMapsNavApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var bleManager: BLEManager
    @StateObject private var notificationDispatcher: NotificationDispatcher
    @StateObject private var navigationManager: NavigationManager

    init() {
        let dispatcher = NotificationDispatcher()
        _notificationDispatcher = StateObject(wrappedValue: dispatcher)
        _bleManager = StateObject(wrappedValue: BLEManager())
        _navigationManager = StateObject(wrappedValue: NavigationManager(notificationDispatcher: dispatcher))
    }

    var body: some Scene {
        WindowGroup {
            TabView {
                ContentView(
                    bleManager: bleManager,
                    notificationDispatcher: notificationDispatcher,
                    navigationManager: navigationManager
                )
                .tabItem {
                    Label("Dẫn đường", systemImage: "location.north.fill")
                }

                VelaLabView(bleManager: bleManager)
                    .tabItem {
                        Label("Vela Lab", systemImage: "waveform.path.ecg")
                    }
            }
            .onOpenURL { url in
                if let query = RouteLinkParser.parseCustomSchemeURL(url) {
                    navigationManager.handleIncomingDestinationText(query, autoStartIfPossible: false)
                } else {
                    navigationManager.handleIncomingDestinationText(url.absoluteString, autoStartIfPossible: false)
                }
            }
            .onChange(of: scenePhase) { newPhase in
                if newPhase == .active {
                    Task {
                        await notificationDispatcher.refreshAuthorizationStatus()
                        if let shared = SharedRoutePayload.consumeFromAppGroup() {
                            navigationManager.handleIncomingDestinationText(shared.rawText, autoStartIfPossible: false)
                        }
                    }
                }
            }
        }
    }
}
