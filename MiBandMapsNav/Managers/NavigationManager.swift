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
    @Published var routeProvider: RouteProvider {
        didSet {
            UserDefaults.standard.set(routeProvider.rawValue, forKey: AppConstants.UserDefaultsKeys.routeProvider)
        }
    }
    @Published var useAppleMapsFallback: Bool {
        didSet {
            UserDefaults.standard.set(useAppleMapsFallback, forKey: AppConstants.UserDefaultsKeys.useAppleMapsFallback)
        }
    }
    @Published var streamToRpkEnabled: Bool {
        didSet {
            UserDefaults.standard.set(streamToRpkEnabled, forKey: AppConstants.UserDefaultsKeys.streamToRpkEnabled)
        }
    }
    @Published var ancsFallbackEnabled: Bool {
        didSet {
            UserDefaults.standard.set(ancsFallbackEnabled, forKey: AppConstants.UserDefaultsKeys.ancsFallbackEnabled)
        }
    }

    @Published private(set) var locationAuthStatus: CLAuthorizationStatus = .notDetermined
    @Published private(set) var currentLocation: CLLocation?
    @Published private(set) var currentSpeedKmh: Int = 0
    @Published private(set) var placeSuggestions: [PlaceSuggestion] = []
    @Published private(set) var isSearchingPlaces: Bool = false

    @Published private(set) var isNavigating: Bool = false
    @Published private(set) var isSimulationMode: Bool = false
    @Published private(set) var isLoadingRoute: Bool = false
    @Published private(set) var routeSource: RouteSource = .simulation
    @Published private(set) var routeDestinationName: String = ""
    @Published private(set) var totalDurationText: String = ""
    @Published private(set) var steps: [NavigationStep] = []
    @Published private(set) var routePolyline: [CLLocationCoordinate2D] = []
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
    private let rpkManager: XiaomiRpkManager?
    private var simulationTask: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?
    private var lastVibratedMilestoneByStep: [Int: AlertMilestone] = [:]

    init(notificationDispatcher: NotificationDispatcher, rpkManager: XiaomiRpkManager? = nil) {
        self.notificationDispatcher = notificationDispatcher
        self.rpkManager = rpkManager
        self.googleAPIKey = UserDefaults.standard.string(forKey: AppConstants.UserDefaultsKeys.googleAPIKey) ?? ""
        let savedMode = UserDefaults.standard.string(forKey: AppConstants.UserDefaultsKeys.travelMode) ?? TravelMode.twoWheeler.rawValue
        self.travelMode = TravelMode(rawValue: savedMode) ?? .twoWheeler
        let savedProvider = UserDefaults.standard.string(forKey: AppConstants.UserDefaultsKeys.routeProvider) ?? RouteProvider.auto.rawValue
        self.routeProvider = RouteProvider(rawValue: savedProvider) ?? .auto
        self.useAppleMapsFallback = UserDefaults.standard.object(forKey: AppConstants.UserDefaultsKeys.useAppleMapsFallback) as? Bool ?? true
        self.streamToRpkEnabled = UserDefaults.standard.object(forKey: AppConstants.UserDefaultsKeys.streamToRpkEnabled) as? Bool ?? true
        self.ancsFallbackEnabled = UserDefaults.standard.object(forKey: AppConstants.UserDefaultsKeys.ancsFallbackEnabled) as? Bool ?? true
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

    func searchPlacesDebounced(_ query: String) {
        searchTask?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2,
              !trimmed.lowercased().contains("http"),
              PlaceSearchService.parseCoordinateString(trimmed) == nil else {
            placeSuggestions = []
            isSearchingPlaces = false
            return
        }

        searchTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled, let self else { return }
            self.isSearchingPlaces = true
            let results = await PlaceSearchService.search(query: trimmed, near: self.currentLocation?.coordinate)
            if !Task.isCancelled {
                self.placeSuggestions = results
                self.isSearchingPlaces = false
            }
        }
    }

    func selectSuggestion(_ suggestion: PlaceSuggestion) {
        searchTask?.cancel()
        placeSuggestions = []
        destinationInput = suggestion.queryString
        routeDestinationName = suggestion.title
        statusBannerMessage = "Đã chọn: \(suggestion.title)"
    }

    func clearSuggestions() {
        searchTask?.cancel()
        placeSuggestions = []
    }

    func handleIncomingDestinationText(_ rawText: String, autoStartIfPossible: Bool = false) {
        Task {
            let parsed = await RouteLinkParser.extractDestinationQuery(from: rawText)
            self.destinationInput = parsed
            self.placeSuggestions = []
            self.statusBannerMessage = "Đã nhận điểm đến: \(parsed)"
            if autoStartIfPossible && !parsed.isEmpty {
                await self.startLiveNavigation()
            }
        }
    }

    func startLiveNavigation() async {
        errorMessage = nil
        clearSuggestions()
        let rawInput = destinationInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawInput.isEmpty else {
            errorMessage = "Vui lòng nhập tên địa điểm, tọa độ hoặc dán link Google Maps."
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
        statusBannerMessage = "Đang tìm lộ trình qua \(routeProvider.shortBadge)..."
        stopNavigation(notifyWatchStop: false)

        let resolvedQuery = await RouteLinkParser.extractDestinationQuery(from: rawInput)
        destinationInput = resolvedQuery

        if currentLocation == nil {
            locationManager.startUpdatingLocation()
            try? await Task.sleep(nanoseconds: 1_500_000_000)
        }

        guard let originCoord = currentLocation?.coordinate else {
            isLoadingRoute = false
            errorMessage = "Chưa lấy được tọa độ GPS hiện tại. Hãy thử lại ở nơi thoáng sóng hoặc bấm Chạy thử."
            return
        }

        do {
            let result = try await GoogleDirectionsService.fetchRoute(
                origin: originCoord,
                destinationQuery: resolvedQuery,
                travelMode: travelMode,
                provider: routeProvider,
                googleAPIKey: googleAPIKey,
                useAppleMapsFallback: useAppleMapsFallback
            )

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
        clearSuggestions()
        stopNavigation(notifyWatchStop: false)

        let mock = GoogleDirectionsService.mockSimulationRoute()
        beginRoute(mock, simulation: true)
        statusBannerMessage = "Đang chạy giả lập (mỗi 5s cập nhật real-time lên Band 8 Pro & ANCS)."

        simulationTask = Task { [weak self] in
            guard let self else { return }
            let checkpoints = [300, 100, 30]

            for stepIndex in 0..<self.steps.count {
                guard !Task.isCancelled else { return }
                let step = self.steps[stepIndex]

                if step.maneuver == .arrive {
                    self.currentStepIndex = stepIndex
                    self.remainingMetersToTurn = 0
                    self.currentSpeedKmh = 0
                    self.dispatchNavigationOutputs(
                        step: step,
                        remainingMeters: 0,
                        isNewStep: true,
                        isArrived: true
                    )
                    self.statusBannerMessage = "Giả lập hoàn tất: Đã đến đích!"
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    if !Task.isCancelled {
                        self.stopNavigation(notifyWatchStop: true)
                    }
                    return
                }

                for (tickIndex, distance) in checkpoints.enumerated() {
                    guard !Task.isCancelled else { return }
                    self.currentStepIndex = stepIndex
                    self.remainingMetersToTurn = distance
                    self.currentSpeedKmh = [42, 38, 25][tickIndex]
                    self.dispatchNavigationOutputs(
                        step: step,
                        remainingMeters: distance,
                        isNewStep: tickIndex == 0,
                        isArrived: false
                    )
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                }
            }
        }
    }

    func stopNavigation(notifyWatchStop: Bool = true) {
        simulationTask?.cancel()
        simulationTask = nil
        isNavigating = false
        isSimulationMode = false
        currentSpeedKmh = 0
        locationManager.allowsBackgroundLocationUpdates = false
        if locationAuthStatus != .authorizedAlways && locationAuthStatus != .authorizedWhenInUse {
            locationManager.stopUpdatingLocation()
        }
        if notifyWatchStop && streamToRpkEnabled {
            rpkManager?.sendNavigationStop(reason: "Đã dừng dẫn đường")
        }
        statusBannerMessage = "Đã dừng dẫn đường."
    }

    private func beginRoute(_ result: RouteResult, simulation: Bool) {
        notificationDispatcher.resetSession()
        lastVibratedMilestoneByStep.removeAll()
        steps = result.steps
        routePolyline = result.polyline
        routeDestinationName = result.destinationName
        totalDurationText = result.totalDurationText
        routeSource = result.source
        currentStepIndex = 0
        isSimulationMode = simulation
        isNavigating = !steps.isEmpty

        if let first = steps.first {
            remainingMetersToTurn = first.distanceMeters
            statusBannerMessage = "Đang dẫn đường (\(result.source.shortTag)): \(result.destinationName)"
            if !simulation {
                enableBackgroundGPS()
                dispatchNavigationOutputs(
                    step: first,
                    remainingMeters: first.distanceMeters,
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
        if location.speed >= 0 {
            currentSpeedKmh = max(0, Int((location.speed * 3.6).rounded()))
        }

        guard isNavigating, !isSimulationMode, steps.indices.contains(currentStepIndex) else {
            return
        }

        let step = steps[currentStepIndex]
        if step.maneuver == .arrive {
            let destLocation = CLLocation(latitude: step.endCoordinate.latitude, longitude: step.endCoordinate.longitude)
            let dist = Int(location.distance(from: destLocation))
            remainingMetersToTurn = dist
            let isArrived = dist <= 30
            dispatchNavigationOutputs(
                step: step,
                remainingMeters: isArrived ? 0 : dist,
                isNewStep: false,
                isArrived: isArrived
            )
            if isArrived {
                statusBannerMessage = "Đã đến đích!"
                stopNavigation(notifyWatchStop: true)
            }
            return
        }

        let turnLocation = CLLocation(latitude: step.endCoordinate.latitude, longitude: step.endCoordinate.longitude)
        let remaining = Int(location.distance(from: turnLocation))
        remainingMetersToTurn = remaining

        if remaining <= 25, currentStepIndex + 1 < steps.count {
            currentStepIndex += 1
            let newStep = steps[currentStepIndex]
            let newTurnLoc = CLLocation(latitude: newStep.endCoordinate.latitude, longitude: newStep.endCoordinate.longitude)
            let newRemaining = Int(location.distance(from: newTurnLoc))
            remainingMetersToTurn = newRemaining

            let isArrived = newStep.maneuver == .arrive && newRemaining <= 30
            dispatchNavigationOutputs(
                step: newStep,
                remainingMeters: newRemaining,
                isNewStep: true,
                isArrived: isArrived
            )
            if isArrived {
                stopNavigation(notifyWatchStop: true)
            }
            return
        }

        dispatchNavigationOutputs(
            step: step,
            remainingMeters: remaining,
            isNewStep: false,
            isArrived: false
        )
    }

    private func dispatchNavigationOutputs(
        step: NavigationStep,
        remainingMeters: Int,
        isNewStep: Bool,
        isArrived: Bool
    ) {
        if ancsFallbackEnabled {
            notificationDispatcher.evaluateAndDispatch(
                step: step,
                remainingMeters: remainingMeters,
                remainingToDestinationMeters: remainingToDestinationMeters,
                isNewStep: isNewStep,
                isArrived: isArrived
            )
        }

        if streamToRpkEnabled {
            let vib = computeVibrationLevel(stepIndex: step.index, remainingMeters: remainingMeters, isNewStep: isNewStep, isArrived: isArrived)
            rpkManager?.sendNavigationUpdate(
                step: step,
                nextStep: nextStep,
                remainingToTurnMeters: remainingMeters,
                remainingToDestinationMeters: remainingToDestinationMeters,
                etaText: totalDurationText,
                speedKmh: currentSpeedKmh,
                sourceTag: routeSource.shortTag,
                isNewStep: isNewStep,
                isArrived: isArrived,
                vibrateLevel: vib
            )
        }
    }

    private func computeVibrationLevel(stepIndex: Int, remainingMeters: Int, isNewStep: Bool, isArrived: Bool) -> Int {
        if isArrived {
            return 2
        }
        let milestone: AlertMilestone?
        if remainingMeters <= 35 {
            milestone = .m30
        } else if remainingMeters <= 115 {
            milestone = .m100
        } else if remainingMeters <= 320 {
            milestone = .m300
        } else if isNewStep {
            milestone = .passedTurn
        } else {
            milestone = nil
        }

        guard let m = milestone else { return 0 }
        if lastVibratedMilestoneByStep[stepIndex] == m {
            return 0
        }
        lastVibratedMilestoneByStep[stepIndex] = m
        return 1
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
