import SwiftUI
import MapKit

struct MapPreviewView: UIViewRepresentable {
    let polylineCoordinates: [CLLocationCoordinate2D]
    let focusCoordinate: CLLocationCoordinate2D?
    let showsUserLocation: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> MKMapView {
        let mapView = MKMapView()
        mapView.delegate = context.coordinator
        mapView.overrideUserInterfaceStyle = .dark
        mapView.showsCompass = false
        mapView.showsScale = false
        mapView.pointOfInterestFilter = .excludingAll
        mapView.isRotateEnabled = false
        return mapView
    }

    func updateUIView(_ mapView: MKMapView, context: Context) {
        mapView.showsUserLocation = showsUserLocation

        if polylineCoordinates.count != context.coordinator.lastPolylineCount ||
           !coordinatesRoughlyMatch(polylineCoordinates.first, context.coordinator.lastFirstCoord) {
            mapView.removeOverlays(mapView.overlays)
            mapView.removeAnnotations(mapView.annotations)
            context.coordinator.lastPolylineCount = polylineCoordinates.count
            context.coordinator.lastFirstCoord = polylineCoordinates.first

            if polylineCoordinates.count >= 2 {
                let polyline = MKPolyline(coordinates: polylineCoordinates, count: polylineCoordinates.count)
                mapView.addOverlay(polyline)

                if let dest = polylineCoordinates.last {
                    let pin = MKPointAnnotation()
                    pin.coordinate = dest
                    pin.title = "Đích"
                    mapView.addAnnotation(pin)
                }

                let rect = polyline.boundingMapRect
                mapView.setVisibleMapRect(
                    rect,
                    edgePadding: UIEdgeInsets(top: 32, left: 24, bottom: 52, right: 24),
                    animated: true
                )
            }
        }

        if let focus = focusCoordinate {
            let shouldRecenter: Bool
            if let prev = context.coordinator.lastFocusCoord {
                let dLat = abs(prev.latitude - focus.latitude)
                let dLng = abs(prev.longitude - focus.longitude)
                shouldRecenter = dLat > 0.00025 || dLng > 0.00025
            } else {
                shouldRecenter = true
            }

            if shouldRecenter {
                context.coordinator.lastFocusCoord = focus
                let region = MKCoordinateRegion(
                    center: focus,
                    latitudinalMeters: polylineCoordinates.isEmpty ? 900 : 650,
                    longitudinalMeters: polylineCoordinates.isEmpty ? 900 : 650
                )
                mapView.setRegion(region, animated: true)
            }
        }
    }

    private func coordinatesRoughlyMatch(_ a: CLLocationCoordinate2D?, _ b: CLLocationCoordinate2D?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        return abs(a.latitude - b.latitude) < 1e-5 && abs(a.longitude - b.longitude) < 1e-5
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        var lastPolylineCount: Int = 0
        var lastFirstCoord: CLLocationCoordinate2D?
        var lastFocusCoord: CLLocationCoordinate2D?

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if let polyline = overlay as? MKPolyline {
                let renderer = MKPolylineRenderer(polyline: polyline)
                renderer.strokeColor = UIColor(red: 0.06, green: 0.65, blue: 0.91, alpha: 0.95)
                renderer.lineWidth = 5
                return renderer
            }
            return MKOverlayRenderer(overlay: overlay)
        }
    }
}
