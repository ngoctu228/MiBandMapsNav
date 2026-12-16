import Foundation
import CoreLocation
import Combine

@MainActor
final class NavigationManager: NSObject, ObservableObject {
    @Published var destinationInput: String = ""
    @Published var googleAPIKey: String {
        didSet {
            UserDefaults.standard.set(googleAPIKey, forKey: AppConstants.UserDefaultsKeys.googleAPIKey)
        }
    }
    @Published var travelMode: TravelMode {
        didSet {
            UserDefaults.standard.set(travelMode.rawValue, forKey: AppConstants.UserDefaultsKeys.travelMode)
        }
    }
    @Published var useAppleMapsFallback: Bool {
        didSet {
            UserDefaults.standard.set(useAppleMapsFallback, forKey: AppConstants.UserDefaultsKeys.useAppleMapsFallback)
        }
    }

    @Published private(set) var locationAuthStatus: CLAuthorizationStatus = .notDetermined
    @Published private(set) var currentLocation: CLLocation?
    @Published private(set) var isNavigating: Bool = false
    @Published private(set) var isSimulationMode: Bool = false
    @Published private(set) var isLoadingRoute: Bool = false
    @Published private(set) var routeSource: RouteSource = .simulation
    @Published private(set) var routeDestinationName: String = ""
    @Published private(set) var totalDurationText: String = ""
    @Published private(set) var steps: [NavigationStep] = []
    @Published private(set) var currentStepIndex: Int = 0
    @Published private(set) var remainingMetersToTurn: Int = 0
    @Published private(set) var statusBannerMessage: String = "Sẵn sàng dẫn đường."
    @Published private(set) var errorMessage: String?

    var currentStep: NavigationStep? {
        guard steps.indices.contains(currentStepIndex) else { return nil }
        return steps[currentStepIndex]
    }

    var nextStep: NavigationStep? {
        let next = currentStepIndex + 1
        guard steps.indices.contains(next) else { return nil }
        return steps[next]
    }

    var remainingToDestinationMeters: Int {
        guard steps.indices.contains(currentStepIndex) else { return 0 }
        let trailingMeters = steps.dropFirst(currentStepIndex + 1).reduce(0) { $0 + $1.distanceMeters }
        return max(0, remainingMetersToTurn + trailingMeters)
    }

    private let locationManager = CLLocationManager()
    private let notificationDispatcher: NotificationDispatcher
    private var simulationTask: Task<Void, Never>?

    init(notificationDispatcher: NotificationDispatcher) {
        self.notificationDispatcher = notificationDispatcher
        self.googleAPIKey = UserDefaults.standard.string(forKey: AppConstants.UserDefaultsKeys.googleAPIKey) ?? ""
        let savedMode = UserDefaults.standard.string(forKey: AppConstants.UserDefaultsKeys.travelMode) ?? TravelMode.twoWheeler.rawValue
        self.travelMode = TravelMode(rawValue: savedMode) ?? .twoWheeler
        self.useAppleMapsFallback = UserDefaults.standard.object(forKey: AppConstants.UserDefaultsKeys.useAppleMapsFallback) as? Bool ?? true
        super.init()

        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        locationManager.distanceFilter = 5
        locationManager.pausesLocationUpdatesAutomatically = false
        locationAuthStatus = locationManager.authorizationStatus
    }

    func requestLocationPermissions() {
        switch locationManager.authorizationStatus {
        case .notDetermined:
            locationManager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse:
            locationManager.requestAlwaysAuthorization()
        case .authorizedAlways:
            locationManager.startUpdatingLocation()
        default:
            break
        }
    }

    func handleIncomingDestinationText(_ rawText: String, autoStartIfPossible: Bool = false) {
        Task {
            let parsed = await RouteLinkParser.extractDestinationQuery(from: rawText)
            self.destinationInput = parsed
            self.statusBannerMessage = "Đã nhận điểm đến từ liên kết: \(parsed)"
            if autoStartIfPossible && !parsed.isEmpty {
                await self.startLiveNavigation()
            }
        }
    }

    func startLiveNavigation() async {
        errorMessage = nil
        let rawInput = destinationInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawInput.isEmpty else {
            errorMessage = "Vui lòng nhập điểm đến hoặc dán link chia sẻ từ Google Maps."
            return
        }

        if locationAuthStatus == .notDetermined {
            locationManager.requestWhenInUseAuthorization()
        }

        guard locationAuthStatus == .authorizedWhenInUse || locationAuthStatus == .authorizedAlways else {
            errorMessage = "Chưa có quyền Vị trí. Hãy cấp quyền Vị trí (luôn cho phép) trong Cài đặt iPhone."
            return
        }

        isLoadingRoute = true
        statusBannerMessage = "Đang phân tích điểm đến & tải lộ trình..."
        stopNavigation()

        let resolvedQuery = await RouteLinkParser.extractDestinationQuery(from: rawInput)
        destinationInput = resolvedQuery

        // Ensure we have a current GPS fix
        if currentLocation == nil {
            locationManager.startUpdatingLocation()
            try? await Task.sleep(nanoseconds: 1_500_000_000)
        }

        guard let originCoord = currentLocation?.coordinate else {
            isLoadingRoute = false
            errorMessage = "Chưa lấy được tọa độ GPS hiện tại. Hãy thử lại ở nơi thoáng sóng hoặc bật Simulation Mode."
            return
        }

        do {
            let result: RouteResult
            let trimmedKey = googleAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedKey.isEmpty {
                result = try await GoogleDirectionsService.fetchGoogleRoute(
                    origin: originCoord,
                    destination: resolvedQuery,
                    travelMode: travelMode,
                    apiKey: trimmedKey
                )
            } else if useAppleMapsFallback {
                result = try await GoogleDirectionsService.fetchAppleMapsFallbackRoute(
                    origin: originCoord,
                    destinationQuery: resolvedQuery,
                    travelMode: travelMode
                )
            } else {
                throw DirectionsError.missingAPIKey
            }

            isLoadingRoute = false
            beginRoute(result, simulation: false)
        } catch {
            isLoadingRoute = false
            errorMessage = error.localizedDescription
            statusBannerMessage = "Không thể tải lộ trình."
        }
    }

    func startSimulation() {
        errorMessage = nil
        stopNavigation()

        let mock = GoogleDirectionsService.mockSimulationRoute()
        beginRoute(mock, simulation: true)
        statusBannerMessage = "Đang chạy giả lập (mỗi 5 giây cập nhật 1 chặng/mốc khoảng cách)."

        simulationTask = Task { [weak self] in
            guard let self else { return }
            let checkpoints = [300, 100, 30]

            for stepIndex in 0..<self.steps.count {
                guard !Task.isCancelled else { return }
                let step = self.steps[stepIndex]

                if step.maneuver == .arrive {
                    self.currentStepIndex = stepIndex
                    self.remainingMetersToTurn = 0
                    self.notificationDispatcher.evaluateAndDispatch(
                        step: step,
                        remainingMeters: 0,
                        remainingToDestinationMeters: 0,
                        isNewStep: true,
                        isArrived: true
                    )
                    self.statusBannerMessage = "Giả lập hoàn tất: Đã đến đích!"
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    if !Task.isCancelled {
                        self.isNavigating = false
                        self.isSimulationMode = false
                    }
                    return
                }

                // Step entry ("passed previous turn") + distance checkpoints every 5 seconds
                for (tickIndex, distance) in checkpoints.enumerated() {
                    guard !Task.isCancelled else { return }
                    self.currentStepIndex = stepIndex
                    self.remainingMetersToTurn = distance
                    self.notificationDispatcher.evaluateAndDispatch(
                        step: step,
                        remainingMeters: distance,
                        remainingToDestinationMeters: self.remainingToDestinationMeters,
                        isNewStep: tickIndex == 0,
                        isArrived: false
                    )
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                }
            }
        }
    }

    func stopNavigation() {
        simulationTask?.cancel()
        simulationTask = nil
        isNavigating = false
        isSimulationMode = false
        locationManager.allowsBackgroundLocationUpdates = false
        if locationAuthStatus != .authorizedAlways && locationAuthStatus != .authorizedWhenInUse {
            locationManager.stopUpdatingLocation()
        }
        statusBannerMessage = "Đã dừng dẫn đường."
    }

    private func beginRoute(_ result: RouteResult, simulation: Bool) {
        notificationDispatcher.resetSession()
        steps = result.steps
        routeDestinationName = result.destinationName
        totalDurationText = result.totalDurationText
        routeSource = result.source
        currentStepIndex = 0
        isSimulationMode = simulation
        isNavigating = !steps.isEmpty

        if let first = steps.first {
            remainingMetersToTurn = first.distanceMeters
            if !simulation {
                enableBackgroundGPS()
                notificationDispatcher.evaluateAndDispatch(
                    step: first,
                    remainingMeters: first.distanceMeters,
                    remainingToDestinationMeters: remainingToDestinationMeters,
                    isNewStep: true,
                    isArrived: first.maneuver == .arrive
                )
            }
        }
    }

    private func enableBackgroundGPS() {
        if locationAuthStatus == .authorizedAlways || locationAuthStatus == .authorizedWhenInUse {
            locationManager.allowsBackgroundLocationUpdates = true
            locationManager.showsBackgroundLocationIndicator = true
            locationManager.startUpdatingLocation()
        }
    }

    private func processLiveLocationUpdate(_ location: CLLocation) {
        guard isNavigating, !isSimulationMode, steps.indices.contains(currentStepIndex) else {
            return
        }

        let step = steps[currentStepIndex]
        if step.maneuver == .arrive {
            let destLocation = CLLocation(latitude: step.endCoordinate.latitude, longitude: step.endCoordinate.longitude)
            let dist = Int(location.distance(from: destLocation))
            remainingMetersToTurn = dist
            if dist <= 30 {
                notificationDispatcher.evaluateAndDispatch(
                    step: step,
                    remainingMeters: 0,
                    remainingToDestinationMeters: 0,
                    isNewStep: true,
                    isArrived: true
                )
                statusBannerMessage = "Đã đến đích!"
                stopNavigation()
            }
            return
        }

        let turnLocation = CLLocation(latitude: step.endCoordinate.latitude, longitude: step.endCoordinate.longitude)
        let remaining = Int(location.distance(from: turnLocation))
        remainingMetersToTurn = remaining

        // When user passes within 25m of the turn coordinate, advance to the next step
        if remaining <= 25, currentStepIndex + 1 < steps.count {
            currentStepIndex += 1
            let newStep = steps[currentStepIndex]
            let newTurnLoc = CLLocation(latitude: newStep.endCoordinate.latitude, longitude: newStep.endCoordinate.longitude)
            let newRemaining = Int(location.distance(from: newTurnLoc))
            remainingMetersToTurn = newRemaining

            let isArrived = newStep.maneuver == .arrive && newRemaining <= 30
            notificationDispatcher.evaluateAndDispatch(
                step: newStep,
                remainingMeters: newRemaining,
                remainingToDestinationMeters: remainingToDestinationMeters,
                isNewStep: true,
                isArrived: isArrived
            )
            if isArrived {
                stopNavigation()
            }
            return
        }

        notificationDispatcher.evaluateAndDispatch(
            step: step,
            remainingMeters: remaining,
            remainingToDestinationMeters: remainingToDestinationMeters,
            isNewStep: false,
            isArrived: false
        )
    }
}

extension NavigationManager: CLLocationManagerDelegate {
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor in
            self.locationAuthStatus = status
            if status == .authorizedWhenInUse || status == .authorizedAlways {
                manager.startUpdatingLocation()
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let latest = locations.last, latest.horizontalAccuracy >= 0 else { return }
        Task { @MainActor in
            self.currentLocation = latest
            self.processLiveLocationUpdate(latest)
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor in
            self.statusBannerMessage = "Cảnh báo GPS: \(error.localizedDescription)"
        }
    }
}
