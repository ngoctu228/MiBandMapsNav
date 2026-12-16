import Foundation
import CoreLocation
import MapKit

enum DirectionsError: LocalizedError {
    case missingAPIKey
    case invalidURL
    case networkFailure(String)
    case apiError(String)
    case emptyRoute

    var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            return "Chưa nhập Google Directions API Key."
        case .invalidURL:
            return "Không tạo được URL yêu cầu chỉ đường."
        case .networkFailure(let detail):
            return "Lỗi mạng: \(detail)"
        case .apiError(let message):
            return "Google Maps API báo lỗi: \(message)"
        case .emptyRoute:
            return "Không tìm thấy lộ trình phù hợp tới điểm đến."
        }
    }
}

struct RouteResult {
    let destinationName: String
    let totalDistanceMeters: Int
    let totalDurationText: String
    let steps: [NavigationStep]
    let source: RouteSource
}

enum GoogleDirectionsService {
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

        // Append explicit arrival step using destination coordinate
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

        return RouteResult(
            destinationName: leg.endAddress,
            totalDistanceMeters: leg.distance.value,
            totalDurationText: leg.duration.text,
            steps: mappedSteps,
            source: .googleMaps
        )
    }

    static func fetchAppleMapsFallbackRoute(
        origin: CLLocationCoordinate2D,
        destinationQuery: String,
        travelMode: TravelMode
    ) async throws -> RouteResult {
        let destPlacemark: CLPlacemark
        if let coord = parseCoordinateString(destinationQuery) {
            destPlacemark = MKPlacemark(coordinate: coord)
        } else {
            let geocoder = CLGeocoder()
            let placemarks = try await geocoder.geocodeAddressString(destinationQuery)
            guard let first = placemarks.first else {
                throw DirectionsError.emptyRoute
            }
            destPlacemark = first
        }

        guard let destCoord = destPlacemark.location?.coordinate else {
            throw DirectionsError.emptyRoute
        }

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
                streetName: destPlacemark.name ?? destinationQuery,
                maneuver: .arrive,
                distanceMeters: 0,
                startCoordinate: destCoord,
                endCoordinate: destCoord
            )
        )

        let minutes = max(1, Int(route.expectedTravelTime / 60))
        return RouteResult(
            destinationName: destPlacemark.name ?? destinationQuery,
            totalDistanceMeters: Int(route.distance),
            totalDurationText: "\(minutes) phút",
            steps: mappedSteps,
            source: .appleMapsFallback
        )
    }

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
            NavigationStep(
                index: idx,
                instruction: item.0,
                streetName: item.1,
                maneuver: item.2,
                distanceMeters: item.3,
                startCoordinate: CLLocationCoordinate2D(latitude: item.4, longitude: item.5),
                endCoordinate: CLLocationCoordinate2D(latitude: item.4 + 0.001, longitude: item.5 + 0.001)
            )
        }

        return RouteResult(
            destinationName: "Lotte Mart Quận 7 (Giả lập)",
            totalDistanceMeters: 1900,
            totalDurationText: "7 phút (Mock)",
            steps: steps,
            source: .simulation
        )
    }

    private static func parseCoordinateString(_ text: String) -> CLLocationCoordinate2D? {
        let parts = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard parts.count == 2, let lat = Double(parts[0]), let lng = Double(parts[1]) else {
            return nil
        }
        return CLLocationCoordinate2D(latitude: lat, longitude: lng)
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
        // Google Directions wraps street names and directions in <b>...</b> tags; the last bold tag is usually the road name.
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
