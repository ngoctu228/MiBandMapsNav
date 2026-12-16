import Foundation

enum AppConstants {
    static let appGroupID = "group.com.mibandmaps.nav"
    static let urlScheme = "mibandnav"
    static let sharedPayloadKey = "pending_shared_route_payload_v1"
    static let sharedDarwinNotificationName = "com.mibandmaps.nav.sharedRouteUpdated"

    enum UserDefaultsKeys {
        static let googleAPIKey = "google_directions_api_key"
        static let savedPeripheralID = "saved_ble_peripheral_uuid"
        static let savedPeripheralName = "saved_ble_peripheral_name"
        static let travelMode = "preferred_travel_mode"
        static let autoReconnectBLE = "auto_reconnect_ble"
        static let useAppleMapsFallback = "use_apple_maps_fallback"
        static let xiaomiAuthKeyHex = "xiaomi_vela_auth_key_hex"
    }
}
