import Foundation

struct SharedRoutePayload: Codable, Equatable {
    let rawText: String
    let createdAt: Date

    static func saveToAppGroup(_ payload: SharedRoutePayload) -> Bool {
        guard let defaults = UserDefaults(suiteName: AppConstants.appGroupID),
              let data = try? JSONEncoder().encode(payload) else {
            return false
        }
        defaults.set(data, forKey: AppConstants.sharedPayloadKey)
        defaults.synchronize()
        return true
    }

    static func consumeFromAppGroup() -> SharedRoutePayload? {
        guard let defaults = UserDefaults(suiteName: AppConstants.appGroupID),
              let data = defaults.data(forKey: AppConstants.sharedPayloadKey),
              let payload = try? JSONDecoder().decode(SharedRoutePayload.self, from: data) else {
            return nil
        }
        defaults.removeObject(forKey: AppConstants.sharedPayloadKey)
        defaults.synchronize()
        return payload
    }

    func toDeepLinkURL() -> URL? {
        var components = URLComponents()
        components.scheme = AppConstants.urlScheme
        components.host = "route"
        components.queryItems = [
            URLQueryItem(name: "q", value: rawText)
        ]
        return components.url
    }
}
