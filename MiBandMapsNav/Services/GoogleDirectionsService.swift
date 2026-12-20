import Foundation
import CoreLocation
import MapKit

enum DirectionsError: LocalizedError {
    case missingAPIKey
    case invalidURL
    case networkFailure(String)
    case apiError(String)
    case emptyRoute
    case geocodeFailed(String)

    var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            return "Chưa nhập Google Directions API Key."
        case .invalidURL:
            return "Không tạo được URL yêu cầu chỉ đường."
        case .networkFailure(let detail):
            return "Lỗi mạng: \(detail)"
        case .apiError(let message):
            return "API chỉ đường báo lỗi: \(message)"
        case .emptyRoute:
            return "Không tìm thấy lộ trình phù hợp tới điểm đến."
        case .geocodeFailed(let query):
            return "Không tìm thấy tọa độ cho điểm đến: \(query)"
        }
    }
}

struct RouteResult {
    let destinationName: String
    let totalDistanceMeters: Int
    let totalDurationText: String
    let steps: [NavigationStep]
    let polyline: [CLLocationCoordinate2D]
    let source: RouteSource
}

enum GoogleDirectionsService {
    // MARK: - Unified Multi-Provider Router
    static func fetchRoute(
        origin: CLLocationCoordinate2D,
        destinationQuery: String,
        travelMode: TravelMode,
        provider: RouteProvider,
        googleAPIKey: String,
        useAppleMapsFallback: Bool
    ) async throws -> RouteResult {
        let trimmedKey = googleAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)

        switch provider {
        case .auto:
            do {
                return try await fetchOSRMRoute(
                    origin: origin,
                    destinationQuery: destinationQuery,
                    travelMode: travelMode
                )
            } catch {
                if !trimmedKey.isEmpty {
                    if let gRoute = try? await fetchGoogleRoute(
                        origin: origin,
                        destination: destinationQuery,
                        travelMode: travelMode,
                        apiKey: trimmedKey
                    ) {
                        return gRoute
                    }
                }
                return try await fetchAppleMapsFallbackRoute(
                    origin: origin,
                    destinationQuery: destinationQuery,
                    travelMode: travelMode
                )
            }

        case .osrm:
            do {
                return try await fetchOSRMRoute(
                    origin: origin,
                    destinationQuery: destinationQuery,
                    travelMode: travelMode
                )
            } catch {
                if useAppleMapsFallback {
                    return try await fetchAppleMapsFallbackRoute(
                        origin: origin,
                        destinationQuery: destinationQuery,
                        travelMode: travelMode
                    )
                }
                throw error
            }

        case .appleMaps:
            return try await fetchAppleMapsFallbackRoute(
                origin: origin,
                destinationQuery: destinationQuery,
                travelMode: travelMode
            )

        case .googleMaps:
            if !trimmedKey.isEmpty {
                return try await fetchGoogleRoute(
                    origin: origin,
                    destination: destinationQuery,
                    travelMode: travelMode,
                    apiKey: trimmedKey
                )
            }
            // Keyless Google Maps link mode: resolve query via OSM/Apple and route with OSRM -> Apple Maps
            do {
                return try await fetchOSRMRoute(
                    origin: origin,
                    destinationQuery: destinationQuery,
                    travelMode: travelMode
                )
            } catch {
                return try await fetchAppleMapsFallbackRoute(
                    origin: origin,
                    destinationQuery: destinationQuery,
                    travelMode: travelMode
                )
            }
        }
    }

    // MARK: - OpenStreetMap OSRM Public Free Routing (No API Key Required)
    static func fetchOSRMRoute(
        origin: CLLocationCoordinate2D,
        destinationQuery: String,
        travelMode: TravelMode
    ) async throws -> RouteResult {
        guard let resolved = await PlaceSearchService.geocodeDestination(destinationQuery, near: origin) else {
            throw DirectionsError.geocodeFailed(destinationQuery)
        }

        let destCoord = resolved.coordinate
        let profile = travelMode.osrmProfile
        let coordPair = "\(origin.longitude),\(origin.latitude);\(destCoord.longitude),\(destCoord.latitude)"

        var components = URLComponents(string: "https://router.project-osrm.org/route/v1/\(profile)/\(coordPair)")
        components?.queryItems = [
            URLQueryItem(name: "steps", value: "true"),
            URLQueryItem(name: "overview", value: "full"),
            URLQueryItem(name: "geometries", value: "geojson")
        ]

        guard let url = components?.url else {
            throw DirectionsError.invalidURL
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.setValue("MiBandMapsNav/0.9-beta", forHTTPHeaderField: "User-Agent")

        let data: Data
        do {
            let (respData, _) = try await URLSession.shared.data(for: request)
            data = respData
        } catch {
            throw DirectionsError.networkFailure(error.localizedDescription)
        }

        let decoded = try JSONDecoder().decode(OSRMResponse.self, from: data)
        guard decoded.code == "Ok", let route = decoded.routes.first, let leg = route.legs.first, !leg.steps.isEmpty else {
            throw DirectionsError.apiError(decoded.message ?? decoded.code)
        }

        let polylineCoords: [CLLocationCoordinate2D] = route.geometry?.coordinates.compactMap { pair in
            guard pair.count >= 2 else { return nil }
            return CLLocationCoordinate2D(latitude: pair[1], longitude: pair[0])
        } ?? []

        var mappedSteps: [NavigationStep] = []
        for (idx, step) in leg.steps.enumerated() {
            let maneuver = mapOSRMManeuver(type: step.maneuver.type, modifier: step.maneuver.modifier)
            let roadRaw = step.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanedRoad = StreetNameCleaner.clean(roadRaw)
            let instructionText = buildVietnameseOSRMInstruction(
                maneuver: maneuver,
                road: cleanedRoad.isEmpty ? roadRaw : cleanedRoad
            )
            let loc = step.maneuver.location
            let startCoord = loc.count >= 2
                ? CLLocationCoordinate2D(latitude: loc[1], longitude: loc[0])
                : origin

            let nextStepLoc = (idx + 1 < leg.steps.count) ? leg.steps[idx + 1].maneuver.location : nil
            let endCoord: CLLocationCoordinate2D
            if let nextLoc = nextStepLoc, nextLoc.count >= 2 {
                endCoord = CLLocationCoordinate2D(latitude: nextLoc[1], longitude: nextLoc[0])
            } else {
                endCoord = destCoord
            }

            if maneuver == .arrive && mappedSteps.last?.maneuver == .arrive {
                continue
            }

            mappedSteps.append(
                NavigationStep(
                    index: mappedSteps.count,
                    instruction: instructionText,
                    streetName: cleanedRoad.isEmpty ? resolved.displayName : cleanedRoad,
                    maneuver: maneuver,
                    distanceMeters: max(0, Int(step.distance)),
                    startCoordinate: startCoord,
                    endCoordinate: endCoord
                )
            )
        }

        if mappedSteps.last?.maneuver != .arrive {
            mappedSteps.append(
                NavigationStep(
                    index: mappedSteps.count,
                    instruction: "Đã đến \(resolved.displayName)",
                    streetName: StreetNameCleaner.clean(resolved.displayName),
                    maneuver: .arrive,
                    distanceMeters: 0,
                    startCoordinate: destCoord,
                    endCoordinate: destCoord
                )
            )
        }

        let minutes = max(1, Int((route.duration / 60.0).rounded()))
        return RouteResult(
            destinationName: resolved.displayName,
            totalDistanceMeters: Int(route.distance),
            totalDurationText: formatDuration(minutes: minutes),
            steps: mappedSteps,
            polyline: polylineCoords,
            source: .osrm
        )
    }

    // MARK: - Google Directions API (Optional Key)
    static func fetchGoogleRoute(
        origin: CLLocationCoordinate2D,
        destination: String,
        travelMode: TravelMode,
        apiKey: String
    ) async throws -> RouteResult {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw DirectionsError.missingAPIKey
        }

        var components = URLComponents(string: "https://maps.googleapis.com/maps/api/directions/json")
        components?.queryItems = [
            URLQueryItem(name: "origin", value: "\(origin.latitude),\(origin.longitude)"),
            URLQueryItem(name: "destination", value: destination),
            URLQueryItem(name: "mode", value: travelMode.googleAPIMode),
            URLQueryItem(name: "language", value: "vi"),
            URLQueryItem(name: "units", value: "metric"),
            URLQueryItem(name: "key", value: trimmedKey)
        ]

        guard let url = components?.url else {
            throw DirectionsError.invalidURL
        }

        let data: Data
        do {
            let (responseData, _) = try await URLSession.shared.data(from: url)
            data = responseData
        } catch {
            throw DirectionsError.networkFailure(error.localizedDescription)
        }

        let decoded = try JSONDecoder().decode(GoogleDirectionsResponse.self, from: data)
        guard decoded.status == "OK" else {
            let msg = decoded.errorMessage ?? decoded.status
            throw DirectionsError.apiError(msg)
        }

        guard let route = decoded.routes.first, let leg = route.legs.first, !leg.steps.isEmpty else {
            throw DirectionsError.emptyRoute
        }

        var mappedSteps: [NavigationStep] = leg.steps.enumerated().map { index, step in
            let cleanInstruction = stripHTML(step.htmlInstructions)
            let maneuver = ManeuverType.from(googleManeuver: step.maneuver, instruction: cleanInstruction)
            let street = extractStreetName(fromHTML: step.htmlInstructions, fallbackInstruction: cleanInstruction)
            return NavigationStep(
                index: index,
                instruction: cleanInstruction,
                streetName: street,
                maneuver: maneuver,
                distanceMeters: step.distance.value,
                startCoordinate: CLLocationCoordinate2D(
                    latitude: step.startLocation.lat,
                    longitude: step.startLocation.lng
                ),
                endCoordinate: CLLocationCoordinate2D(
                    latitude: step.endLocation.lat,
                    longitude: step.endLocation.lng
                )
            )
        }

        let lastCoord = CLLocationCoordinate2D(
            latitude: leg.endLocation.lat,
            longitude: leg.endLocation.lng
        )
        mappedSteps.append(
            NavigationStep(
                index: mappedSteps.count,
                instruction: "Đã đến \(leg.endAddress)",
                streetName: leg.endAddress,
                maneuver: .arrive,
                distanceMeters: 0,
                startCoordinate: lastCoord,
                endCoordinate: lastCoord
            )
        )

        let polyline = decodeGooglePolyline(route.overviewPolyline?.points ?? "")
        return RouteResult(
            destinationName: leg.endAddress,
            totalDistanceMeters: leg.distance.value,
            totalDurationText: leg.duration.text,
            steps: mappedSteps,
            polyline: polyline.isEmpty ? mappedSteps.map(\.startCoordinate) : polyline,
            source: .googleMaps
        )
    }

    // MARK: - Apple Maps Native Routing (MKDirections - No API Key Required)
    static func fetchAppleMapsFallbackRoute(
        origin: CLLocationCoordinate2D,
        destinationQuery: String,
        travelMode: TravelMode
    ) async throws -> RouteResult {
        guard let resolved = await PlaceSearchService.geocodeDestination(destinationQuery, near: origin) else {
            throw DirectionsError.emptyRoute
        }
        let destCoord = resolved.coordinate

        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: origin))
        request.destination = MKMapItem(placemark: MKPlacemark(coordinate: destCoord))
        request.transportType = (travelMode == .walking) ? .walking : .automobile

        let directions = MKDirections(request: request)
        let response = try await directions.calculate()
        guard let route = response.routes.first else {
            throw DirectionsError.emptyRoute
        }

        let nonEmptySteps = route.steps.filter { !$0.instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !nonEmptySteps.isEmpty else {
            throw DirectionsError.emptyRoute
        }

        var mappedSteps: [NavigationStep] = nonEmptySteps.enumerated().map { index, step in
            let coord = step.polyline.pointCount > 0
                ? step.polyline.points()[step.polyline.pointCount - 1].coordinate
                : destCoord
            let startCoord = step.polyline.pointCount > 0
                ? step.polyline.points()[0].coordinate
                : origin
            let maneuver = ManeuverType.from(googleManeuver: nil, instruction: step.instructions)
            let cleanedStreet = StreetNameCleaner.clean(step.instructions)
            return NavigationStep(
                index: index,
                instruction: step.instructions,
                streetName: cleanedStreet,
                maneuver: maneuver,
                distanceMeters: max(10, Int(step.distance)),
                startCoordinate: startCoord,
                endCoordinate: coord
            )
        }

        mappedSteps.append(
            NavigationStep(
                index: mappedSteps.count,
                instruction: "Đã đến điểm đến",
                streetName: resolved.displayName,
                maneuver: .arrive,
                distanceMeters: 0,
                startCoordinate: destCoord,
                endCoordinate: destCoord
            )
        )

        var polyCoords: [CLLocationCoordinate2D] = []
        let pointCount = route.polyline.pointCount
        if pointCount > 0 {
            let pts = route.polyline.points()
            for i in 0..<pointCount {
                polyCoords.append(pts[i].coordinate)
            }
        }

        let minutes = max(1, Int((route.expectedTravelTime / 60).rounded()))
        return RouteResult(
            destinationName: resolved.displayName,
            totalDistanceMeters: Int(route.distance),
            totalDurationText: formatDuration(minutes: minutes),
            steps: mappedSteps,
            polyline: polyCoords,
            source: .appleMapsFallback
        )
    }

    // MARK: - Mock Simulation Route
    static func mockSimulationRoute() -> RouteResult {
        let baseSteps: [(String, String, ManeuverType, Int, Double, Double)] = [
            ("Đi thẳng theo Đường Nguyễn Thị Minh Khai", "Nguyễn Thị Minh Khai", .straight, 450, 10.7769, 106.6951),
            ("Rẽ trái vào Đường Lê Văn Lương", "Lê Văn Lương", .turnLeft, 350, 10.7731, 106.6980),
            ("Chếch phải lên Cầu Kênh Tẻ", "Cầu Kênh Tẻ", .slightRight, 500, 10.7580, 106.7010),
            ("Vào vòng xuyến, đi theo lối ra thứ 2 vào Nguyễn Hữu Thọ", "Vòng xuyến Nguyễn Hữu Thọ", .roundabout, 320, 10.7420, 106.7022),
            ("Rẽ phải vào Đường Nguyễn Văn Linh", "Nguyễn Văn Linh", .turnRight, 280, 10.7315, 106.7048),
            ("Điểm đến nằm bên phải: Lotte Mart Quận 7", "Lotte Mart Q7", .arrive, 0, 10.7398, 106.7018)
        ]

        let steps = baseSteps.enumerated().map { idx, item in
            let nextCoord = idx + 1 < baseSteps.count
                ? CLLocationCoordinate2D(latitude: baseSteps[idx + 1].4, longitude: baseSteps[idx + 1].5)
                : CLLocationCoordinate2D(latitude: item.4, longitude: item.5)
            return NavigationStep(
                index: idx,
                instruction: item.0,
                streetName: item.1,
                maneuver: item.2,
                distanceMeters: item.3,
                startCoordinate: CLLocationCoordinate2D(latitude: item.4, longitude: item.5),
                endCoordinate: nextCoord
            )
        }

        return RouteResult(
            destinationName: "Lotte Mart Quận 7 (Giả lập)",
            totalDistanceMeters: 1900,
            totalDurationText: "7 phút (Mock)",
            steps: steps,
            polyline: steps.map(\.startCoordinate),
            source: .simulation
        )
    }

    // MARK: - Helpers
    private static func mapOSRMManeuver(type: String, modifier: String?) -> ManeuverType {
        let t = type.lowercased()
        let m = modifier?.lowercased() ?? ""

        if t == "arrive" { return .arrive }
        if t == "roundabout" || t == "rotary" || t == "exit roundabout" { return .roundabout }
        if t == "merge" { return .merge }
        if t == "on ramp" || t == "off ramp" { return .ramp }
        if m == "uturn" { return .uTurn }
        if m == "slight left" { return .slightLeft }
        if m == "slight right" { return .slightRight }
        if m == "sharp left" { return .sharpLeft }
        if m == "sharp right" { return .sharpRight }
        if m == "left" { return .turnLeft }
        if m == "right" { return .turnRight }
        return .straight
    }

    private static func buildVietnameseOSRMInstruction(maneuver: ManeuverType, road: String) -> String {
        if maneuver == .arrive {
            return road.isEmpty ? "Đã đến điểm đến" : "Đã đến \(road)"
        }
        if road.isEmpty {
            return maneuver.shortActionLabel
        }
        return "\(maneuver.shortActionLabel) vào \(road)"
    }

    private static func formatDuration(minutes: Int) -> String {
        if minutes >= 60 {
            let h = minutes / 60
            let m = minutes % 60
            return m == 0 ? "\(h) giờ" : "\(h)g \(m)p"
        }
        return "\(minutes) phút"
    }

    private static func stripHTML(_ html: String) -> String {
        var text = html
            .replacingOccurrences(of: "<div[^>]*>", with: " • ", options: .regularExpression)
            .replacingOccurrences(of: "</div>", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        text = text
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func extractStreetName(fromHTML html: String, fallbackInstruction: String) -> String {
        if let regex = try? NSRegularExpression(pattern: #"<b>([^<]+)</b>"#, options: .caseInsensitive) {
            let range = NSRange(html.startIndex..<html.endIndex, in: html)
            let matches = regex.matches(in: html, options: [], range: range)
            let candidates = matches.compactMap { match -> String? in
                guard match.numberOfRanges >= 2,
                      let r = Range(match.range(at: 1), in: html) else { return nil }
                return String(html[r]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let last = candidates.last, !last.isEmpty {
                return last
            }
        }
        return fallbackInstruction
    }

    private static func decodeGooglePolyline(_ encoded: String) -> [CLLocationCoordinate2D] {
        guard !encoded.isEmpty else { return [] }
        let bytes = Array(encoded.utf8)
        var coords: [CLLocationCoordinate2D] = []
        var idx = 0
        var lat = 0
        var lng = 0

        while idx < bytes.count {
            var result = 0
            var shift = 0
            var byte = 0
            repeat {
                guard idx < bytes.count else { return coords }
                byte = Int(bytes[idx]) - 63
                idx += 1
                result |= (byte & 0x1F) << shift
                shift += 5
            } while byte >= 0x20
            lat += ((result & 1) != 0) ? ~(result >> 1) : (result >> 1)

            result = 0
            shift = 0
            repeat {
                guard idx < bytes.count else { return coords }
                byte = Int(bytes[idx]) - 63
                idx += 1
                result |= (byte & 0x1F) << shift
                shift += 5
            } while byte >= 0x20
            lng += ((result & 1) != 0) ? ~(result >> 1) : (result >> 1)

            coords.append(CLLocationCoordinate2D(latitude: Double(lat) / 1e5, longitude: Double(lng) / 1e5))
        }
        return coords
    }
}

private struct OSRMResponse: Decodable {
    let code: String
    let message: String?
    let routes: [OSRMRoute]
}

private struct OSRMRoute: Decodable {
    let distance: Double
    let duration: Double
    let geometry: OSRMGeometry?
    let legs: [OSRMLeg]
}

private struct OSRMGeometry: Decodable {
    let coordinates: [[Double]]
}

private struct OSRMLeg: Decodable {
    let steps: [OSRMStep]
}

private struct OSRMStep: Decodable {
    let distance: Double
    let duration: Double
    let name: String
    let maneuver: OSRMManeuver
}

private struct OSRMManeuver: Decodable {
    let type: String
    let modifier: String?
    let location: [Double]
}

private struct GoogleDirectionsResponse: Decodable {
    let status: String
    let errorMessage: String?
    let routes: [GoogleRoute]

    enum CodingKeys: String, CodingKey {
        case status
        case errorMessage = "error_message"
        case routes
    }
}

private struct GoogleRoute: Decodable {
    let legs: [GoogleLeg]
    let overviewPolyline: GooglePolyline?

    enum CodingKeys: String, CodingKey {
        case legs
        case overviewPolyline = "overview_polyline"
    }
}

private struct GooglePolyline: Decodable {
    let points: String
}

private struct GoogleLeg: Decodable {
    let distance: GoogleTextValue
    let duration: GoogleTextValue
    let endAddress: String
    let endLocation: GoogleLatLng
    let steps: [GoogleStep]

    enum CodingKeys: String, CodingKey {
        case distance
        case duration
        case endAddress = "end_address"
        case endLocation = "end_location"
        case steps
    }
}

private struct GoogleStep: Decodable {
    let distance: GoogleTextValue
    let htmlInstructions: String
    let maneuver: String?
    let startLocation: GoogleLatLng
    let endLocation: GoogleLatLng

    enum CodingKeys: String, CodingKey {
        case distance
        case htmlInstructions = "html_instructions"
        case maneuver
        case startLocation = "start_location"
        case endLocation = "end_location"
    }
}

private struct GoogleTextValue: Decodable {
    let text: String
    let value: Int
}

private struct GoogleLatLng: Decodable {
    let lat: Double
    let lng: Double
}
