import Foundation

enum RouteLinkParser {
    static func extractDestinationQuery(from rawInput: String) async -> String {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        // Check if input contains a URL inside shared text (Google Maps shares often include title + URL)
        if let extractedURL = extractFirstURL(from: trimmed) {
            if extractedURL.scheme?.lowercased() == AppConstants.urlScheme {
                return parseCustomSchemeURL(extractedURL) ?? trimmed
            }

            let resolvedURL: URL
            if isShortGoogleMapsURL(extractedURL) {
                resolvedURL = await resolveRedirect(for: extractedURL) ?? extractedURL
            } else {
                resolvedURL = extractedURL
            }

            if let parsed = parseGoogleMapsURL(resolvedURL) {
                return parsed
            }
        }

        // Plain coordinates check e.g. "10.7725, 106.6980"
        if let coords = extractCoordinates(from: trimmed) {
            return coords
        }

        return cleanSharedQueryString(trimmed)
    }

    /// Replaces `+` separators from Google Maps queries with spaces while preserving Plus Codes like `4C29+7PR`.
    static func cleanSharedQueryString(_ input: String) -> String {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        let decoded = trimmed.removingPercentEncoding ?? trimmed
        let sentinel = "__PLUS_CODE_SEP__"

        // Open Location Code (Plus Code) alphabet: 23456789CFGHJMPQRVWX
        let plusCodePattern = #"(?<![A-Za-z0-9])[23456789CFGHJMPQRVWXcfghjmpqrvwx]{4,8}\+[23456789CFGHJMPQRVWXcfghjmpqrvwx]{2,4}(?=[+,\s]|$)"#
        var protected = decoded
        if let regex = try? NSRegularExpression(pattern: plusCodePattern) {
            let fullRange = NSRange(protected.startIndex..<protected.endIndex, in: protected)
            let matches = regex.matches(in: protected, options: [], range: fullRange).reversed()
            for match in matches {
                if let range = Range(match.range, in: protected) {
                    let token = String(protected[range]).replacingOccurrences(of: "+", with: sentinel)
                    protected.replaceSubrange(range, with: token)
                }
            }
        }

        let cleaned = protected
            .replacingOccurrences(of: "+", with: " ")
            .replacingOccurrences(of: sentinel, with: "+")
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "\\s+,", with: ",", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return cleaned
    }

    static func parseCustomSchemeURL(_ url: URL) -> String? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let keys = ["q", "dest", "destination", "url", "daddr"]
        for key in keys {
            if let value = components.queryItems?.first(where: { $0.name.lowercased() == key })?.value,
               !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return value
            }
        }
        return nil
    }

    private static func extractFirstURL(from text: String) -> URL? {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else {
            return URL(string: text)
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        let match = detector.firstMatch(in: text, options: [], range: range)
        return match?.url ?? URL(string: text)
    }

    private static func isShortGoogleMapsURL(_ url: URL) -> Bool {
        let host = url.host?.lowercased() ?? ""
        return host.contains("maps.app.goo.gl") || host == "goo.gl"
    }

    private static func resolveRedirect(for url: URL) async -> URL? {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 8
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            return response.url
        } catch {
            return nil
        }
    }

    private static func parseGoogleMapsURL(_ url: URL) -> String? {
        let fullString = url.absoluteString

        // 1. Check !3dLAT!4dLNG pattern (exact destination pin in Google Maps URLs)
        if let pinCoords = extractFirstMatch(
            pattern: #"!3d(-?\d+\.\d+)!4d(-?\d+\.\d+)"#,
            in: fullString
        ) {
            return pinCoords
        }

        // 2. Check query items: q=, destination=, daddr=, query=
        if let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let queryItems = components.queryItems {
            for key in ["destination", "daddr", "q", "query"] {
                if let value = queryItems.first(where: { $0.name.lowercased() == key })?.value,
                   !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    if let coords = extractCoordinates(from: value) {
                        return coords
                    }
                    return cleanSharedQueryString(value)
                }
            }
        }

        // 3. Check /@LAT,LNG pattern
        if let atCoords = extractFirstMatch(
            pattern: #"/@(-?\d+\.\d+),(-?\d+\.\d+)"#,
            in: fullString
        ) {
            return atCoords
        }

        // 4. Check /maps/place/<Name>/ or /maps/dir/.../<Destination>
        let pathParts = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
        if let placeIdx = pathParts.firstIndex(of: "place"), placeIdx + 1 < pathParts.count {
            let place = pathParts[placeIdx + 1]
                .replacingOccurrences(of: "+", with: " ")
                .removingPercentEncoding ?? pathParts[placeIdx + 1]
            if !place.isEmpty {
                return cleanSharedQueryString(place)
            }
        }
        if let dirIdx = pathParts.firstIndex(of: "dir"), let last = pathParts.last, dirIdx < pathParts.count - 1 {
            let dest = last
                .replacingOccurrences(of: "+", with: " ")
                .removingPercentEncoding ?? last
            if !dest.hasPrefix("@") && !dest.isEmpty {
                return cleanSharedQueryString(dest)
            }
        }

        return nil
    }

    private static func extractCoordinates(from text: String) -> String? {
        extractFirstMatch(pattern: #"(-?\d{1,2}\.\d{3,}),\s*(-?\d{1,3}\.\d{3,})"#, in: text)
    }

    private static func extractFirstMatch(pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              match.numberOfRanges >= 3,
              let latRange = Range(match.range(at: 1), in: text),
              let lngRange = Range(match.range(at: 2), in: text) else {
            return nil
        }
        return "\(text[latRange]),\(text[lngRange])"
    }
}
