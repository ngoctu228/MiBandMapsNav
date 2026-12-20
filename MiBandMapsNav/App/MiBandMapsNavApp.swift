import SwiftUI

@main
struct MiBandMapsNavApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var bleManager: BLEManager
    @StateObject private var rpkManager: XiaomiRpkManager
    @StateObject private var notificationDispatcher: NotificationDispatcher
    @StateObject private var navigationManager: NavigationManager

    init() {
        let dispatcher = NotificationDispatcher()
        let ble = BLEManager()
        let rpk = XiaomiRpkManager(bleManager: ble)
        _notificationDispatcher = StateObject(wrappedValue: dispatcher)
        _bleManager = StateObject(wrappedValue: ble)
        _rpkManager = StateObject(wrappedValue: rpk)
        _navigationManager = StateObject(wrappedValue: NavigationManager(notificationDispatcher: dispatcher, rpkManager: rpk))
    }

    var body: some Scene {
        WindowGroup {
            TabView {
                ContentView(
                    bleManager: bleManager,
                    rpkManager: rpkManager,
                    notificationDispatcher: notificationDispatcher,
                    navigationManager: navigationManager
                )
                .tabItem {
                    Label("Dẫn đường", systemImage: "location.north.fill")
                }

                VelaLabView(bleManager: bleManager, rpkManager: rpkManager)
                    .tabItem {
                        Label("Vela & RPK", systemImage: "applewatch.radiowaves.left.and.right")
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
