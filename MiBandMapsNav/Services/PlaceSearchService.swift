import Foundation
import CoreLocation
import MapKit

enum PlaceSearchService {
    /// Searches places concurrently using Apple MapKit (`MKLocalSearch`) and OpenStreetMap Nominatim (zero API key required).
    static func search(query: String, near location: CLLocationCoordinate2D?) async -> [PlaceSuggestion] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else { return [] }

        async let appleResults = searchAppleMapKit(query: trimmed, near: location)
        async let osmResults = searchNominatim(query: trimmed, near: location)

        let (apple, osm) = await (appleResults, osmResults)
        var merged: [PlaceSuggestion] = []
        merged.append(contentsOf: apple)

        for item in osm {
            let duplicate = merged.contains { existing in
                let dLat = abs(existing.coordinate.latitude - item.coordinate.latitude)
                let dLng = abs(existing.coordinate.longitude - item.coordinate.longitude)
                return dLat < 0.0008 && dLng < 0.0008
            }
            if !duplicate {
                merged.append(item)
            }
        }
        return Array(merged.prefix(6))
    }

    static func geocodeDestination(_ query: String, near location: CLLocationCoordinate2D?) async -> (coordinate: CLLocationCoordinate2D, displayName: String)? {
        if let direct = parseCoordinateString(query) {
            return (direct, query)
        }

        // 1. Try Apple CLGeocoder
        let geocoder = CLGeocoder()
        if let placemarks = try? await geocoder.geocodeAddressString(query),
           let first = placemarks.first,
           let coord = first.location?.coordinate {
            return (coord, first.name ?? query)
        }

        // 2. Fallback to OpenStreetMap Nominatim (great for Vietnamese Plus Codes & local POIs)
        let osm = await searchNominatim(query: query, near: location)
        if let first = osm.first {
            return (first.coordinate, first.title)
        }

        // 3. Fallback to Apple MKLocalSearch
        let mk = await searchAppleMapKit(query: query, near: location)
        if let first = mk.first {
            return (first.coordinate, first.title)
        }

        return nil
    }

    static func parseCoordinateString(_ text: String) -> CLLocationCoordinate2D? {
        let parts = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard parts.count == 2,
              let lat = Double(parts[0]),
              let lng = Double(parts[1]),
              abs(lat) <= 90,
              abs(lng) <= 180 else {
            return nil
        }
        return CLLocationCoordinate2D(latitude: lat, longitude: lng)
    }

    private static func searchAppleMapKit(query: String, near location: CLLocationCoordinate2D?) async -> [PlaceSuggestion] {
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        if let location {
            request.region = MKCoordinateRegion(
                center: location,
                latitudinalMeters: 30_000,
                longitudinalMeters: 30_000
            )
        }
        do {
            let response = try await MKLocalSearch(request: request).start()
            return response.mapItems.prefix(4).compactMap { item in
                guard let coord = item.placemark.location?.coordinate else { return nil }
                let title = item.name ?? item.placemark.title ?? query
                let subtitle = [item.placemark.thoroughfare, item.placemark.subLocality, item.placemark.locality]
                    .compactMap { $0 }
                    .joined(separator: ", ")
                return PlaceSuggestion(
                    title: title,
                    subtitle: subtitle.isEmpty ? (item.placemark.title ?? "") : subtitle,
                    coordinate: coord,
                    sourceLabel: "Apple"
                )
            }
        } catch {
            return []
        }
    }

    private static func searchNominatim(query: String, near location: CLLocationCoordinate2D?) async -> [PlaceSuggestion] {
        var components = URLComponents(string: "https://nominatim.openstreetmap.org/search")
        var items = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "limit", value: "4"),
            URLQueryItem(name: "accept-language", value: "vi")
        ]
        if let location {
            let delta = 0.4
            let viewbox = "\(location.longitude - delta),\(location.latitude + delta),\(location.longitude + delta),\(location.latitude - delta)"
            items.append(URLQueryItem(name: "viewbox", value: viewbox))
        }
        components?.queryItems = items
        guard let url = components?.url else { return [] }

        var request = URLRequest(url: url)
        request.timeoutInterval = 6
        request.setValue("MiBandMapsNav/0.9-beta (iOS)", forHTTPHeaderField: "User-Agent")

        do {
            let (data, _) = try await URLSession.shared.data(for: request)
            let decoded = try JSONDecoder().decode([NominatimResult].self, from: data)
            return decoded.compactMap { item in
                guard let lat = Double(item.lat), let lon = Double(item.lon) else { return nil }
                let parts = item.displayName.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                let title = parts.first ?? item.displayName
                let subtitle = parts.dropFirst().prefix(3).joined(separator: ", ")
                return PlaceSuggestion(
                    title: title,
                    subtitle: subtitle,
                    coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon),
                    sourceLabel: "OSM"
                )
            }
        } catch {
            return []
        }
    }
}

private struct NominatimResult: Decodable {
    let lat: String
    let lon: String
    let displayName: String

    enum CodingKeys: String, CodingKey {
        case lat
        case lon
        case displayName = "display_name"
    }
}
