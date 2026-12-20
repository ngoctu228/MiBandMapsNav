import SwiftUI
import UIKit

struct ContentView: View {
    @ObservedObject var bleManager: BLEManager
    @ObservedObject var rpkManager: XiaomiRpkManager
    @ObservedObject var notificationDispatcher: NotificationDispatcher
    @ObservedObject var navigationManager: NavigationManager

    @State private var showSettings = false
    @State private var showDevicePicker = false
    @FocusState private var isAddressFocused: Bool

    private func dismissKeyboard() {
        isAddressFocused = false
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    bandStatusCard
                    permissionsBannerIfNeeded
                    bandLivePreviewCard
                    destinationInputCard
                    routeStepsCard
                    recentNotificationLogsCard
                }
                .padding()
                .contentShape(Rectangle())
                .onTapGesture {
                    dismissKeyboard()
                }
            }
            .scrollDismissesKeyboard(.immediately)
            .background(Color(.systemGroupedBackground))
            .navigationTitle("MiBand Nav β")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        dismissKeyboard()
                        showSettings = true
                    } label: {
                        Image(systemName: "gearshape.fill")
                    }
                    .accessibilityLabel("Cài đặt")
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Xong") {
                        dismissKeyboard()
                    }
                    .font(.body.weight(.semibold))
                }
            }
            .sheet(isPresented: $showSettings) {
                SettingsView(
                    bleManager: bleManager,
                    navigationManager: navigationManager,
                    notificationDispatcher: notificationDispatcher
                )
            }
            .sheet(isPresented: $showDevicePicker) {
                devicePickerSheet
            }
        }
    }

    // MARK: - 1. Mi Band 8 Pro BLE, RPK & ANCS Status Card
    private var bandStatusCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(statusColor.opacity(0.18))
                        .frame(width: 44, height: 44)
                    Image(systemName: bleManager.isMiWearAuthenticated ? "applewatch.side.right" : "applewatch.radiowaves.left.and.right")
                        .font(.title3)
                        .foregroundStyle(statusColor)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(bleManager.connectionStatus.title)
                        .font(.subheadline.weight(.semibold))
                    Text(rpkStatusSubtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer()
            }

            HStack(spacing: 8) {
                if bleManager.isMiWearAuthenticated {
                    Label(rpkManager.isWatchAppReady ? "RPK Ready" : "MiWear Auth", systemImage: "bolt.horizontal.circle.fill")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Color.green.opacity(0.16))
                        .foregroundStyle(.green)
                        .clipShape(Capsule())
                }

                if let battery = bleManager.batteryLevel {
                    Label("\(battery)%", systemImage: "battery.75")
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Color.green.opacity(0.15))
                        .clipShape(Capsule())
                }

                if let rssi = bleManager.rssi {
                    Label("\(rssi) dBm", systemImage: "antenna.radiowaves.left.and.right")
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Color.blue.opacity(0.12))
                        .clipShape(Capsule())
                }

                Spacer()

                Button {
                    dismissKeyboard()
                    bleManager.startScan()
                    showDevicePicker = true
                } label: {
                    Label("Quét Band", systemImage: "dot.radiowaves.left.and.right")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .padding()
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var statusColor: Color {
        if bleManager.isMiWearAuthenticated { return .green }
        if bleManager.connectionStatus.isHealthyForANCS { return .cyan }
        return .orange
    }

    private var rpkStatusSubtitle: String {
        if bleManager.isMiWearAuthenticated {
            return rpkManager.lastStatus
        }
        return bleManager.lastEventMessage
    }

    // MARK: - Permissions Banner
    @ViewBuilder
    private var permissionsBannerIfNeeded: some View {
        let needsNotif = notificationDispatcher.authorizationStatus != .authorized
        let needsLoc = navigationManager.locationAuthStatus == .notDetermined
            || navigationManager.locationAuthStatus == .denied
            || navigationManager.locationAuthStatus == .restricted

        if needsNotif || needsLoc {
            VStack(alignment: .leading, spacing: 8) {
                Label("Cần cấp quyền để đẩy ANCS & chạy GPS ngầm", systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.orange)

                HStack(spacing: 10) {
                    if needsNotif {
                        Button("Bật Thông báo") {
                            Task { _ = await notificationDispatcher.requestAuthorization() }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                        .controlSize(.small)
                    }

                    if needsLoc {
                        Button("Cấp quyền Vị trí") {
                            navigationManager.requestLocationPermissions()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
            .background(Color.orange.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    // MARK: - 2. G Navigation Style Band 8 Pro Live Preview (with MapKit + Speed)
    private var bandLivePreviewCard: some View {
        let step = navigationManager.currentStep
        let isArrived = step?.maneuver == .arrive
        let remaining = navigationManager.remainingMetersToTurn
        let focusCoord = navigationManager.isSimulationMode
            ? step?.startCoordinate
            : (navigationManager.currentLocation?.coordinate ?? step?.startCoordinate)

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Màn hình Mi Band 8 Pro (Xem trước)")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if navigationManager.isNavigating {
                    Text(navigationManager.routeSource.rawValue)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.blue.opacity(0.16))
                        .clipShape(Capsule())
                }
            }

            // Watch Bezel Frame
            ZStack {
                MapPreviewView(
                    polylineCoordinates: navigationManager.routePolyline,
                    focusCoordinate: focusCoord,
                    showsUserLocation: !navigationManager.isSimulationMode
                )
                .frame(height: 205)
                .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))

                // Subtle gradient overlay for high-contrast HUD legibility
                LinearGradient(
                    colors: [
                        Color.black.opacity(0.55),
                        Color.clear,
                        Color.black.opacity(0.88)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                .allowsHitTesting(false)

                VStack {
                    // Top HUD bar: ETA & Remaining
                    HStack {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(navigationManager.isNavigating ? Color.green : Color.gray)
                                .frame(width: 7, height: 7)
                            Text(navigationManager.isNavigating
                                 ? "\(navigationManager.totalDurationText) • \(DistanceFormatter.compact(meters: navigationManager.remainingToDestinationMeters))"
                                 : "Chờ lộ trình")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.white)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.black.opacity(0.65))
                        .clipShape(Capsule())

                        Spacer()

                        if navigationManager.isNavigating {
                            Text(navigationManager.routeSource.shortTag)
                                .font(.caption2.monospaced().bold())
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Color.blue.opacity(0.8))
                                .foregroundStyle(.white)
                                .clipShape(Capsule())
                        }
                    }

                    Spacer()

                    // Middle-left speedometer
                    HStack {
                        VStack(spacing: 1) {
                            Text("\(navigationManager.currentSpeedKmh)")
                                .font(.system(size: 20, weight: .bold, design: .rounded))
                                .foregroundStyle(.white)
                            Text("km/h")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.85))
                        }
                        .frame(width: 50, height: 50)
                        .background(Color.blue.opacity(0.88))
                        .clipShape(Circle())
                        .overlay(Circle().stroke(Color.white.opacity(0.85), lineWidth: 2))

                        Spacer()
                    }
                    .padding(.bottom, 4)

                    // Bottom turn instruction bar (mirrors Band 8 Pro .rpk HUD)
                    HStack(spacing: 10) {
                        Text(step?.maneuver.bandArrowSymbol ?? "←")
                            .font(.system(size: 28, weight: .bold))
                            .foregroundStyle(.yellow)
                            .frame(width: 34)

                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 6) {
                                Text(step != nil ? DistanceFormatter.compact(meters: remaining) : "150m")
                                    .font(.headline.weight(.bold))
                                    .foregroundStyle(.yellow)
                                Text(step?.maneuver.bandActionUppercase ?? "RẼ TRÁI")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(.white)
                            }
                            Text(step?.cleanedStreetName ?? "Lê Văn Lương")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.95))
                                .lineLimit(1)
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(Color.black.opacity(0.82))
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .padding(12)
                .allowsHitTesting(false)
            }
            .overlay(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .stroke(Color.white.opacity(0.2), lineWidth: 2)
            )

            Text(navigationManager.statusBannerMessage)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding()
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - 3. Destination Search, Provider Picker & Controls
    private var destinationInputCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Bạn muốn đi đâu?")
                    .font(.headline)
                Spacer()
                Button {
                    dismissKeyboard()
                    if let pasted = UIPasteboard.general.string, !pasted.isEmpty {
                        navigationManager.handleIncomingDestinationText(pasted)
                    }
                } label: {
                    Label("Dán Link", systemImage: "doc.on.clipboard")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Tên địa điểm, tọa độ, hoặc link Google Maps...", text: $navigationManager.destinationInput, axis: .vertical)
                    .lineLimit(1...3)
                    .focused($isAddressFocused)
                    .submitLabel(.done)
                    .onSubmit {
                        dismissKeyboard()
                    }
                    .onChange(of: navigationManager.destinationInput) { newValue in
                        if newValue.contains("\n") {
                            navigationManager.destinationInput = newValue
                                .replacingOccurrences(of: "\n", with: " ")
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                            dismissKeyboard()
                        } else {
                            navigationManager.searchPlacesDebounced(newValue)
                        }
                    }

                if !navigationManager.destinationInput.isEmpty {
                    Button {
                        navigationManager.destinationInput = ""
                        navigationManager.clearSuggestions()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(10)
            .background(Color(.tertiarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

            if navigationManager.isSearchingPlaces {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Đang tìm địa điểm (OpenStreetMap + Apple Maps)...")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if !navigationManager.placeSuggestions.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(navigationManager.placeSuggestions) { item in
                        Button {
                            dismissKeyboard()
                            navigationManager.selectSuggestion(item)
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "mappin.circle.fill")
                                    .foregroundStyle(.blue)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.title)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    if !item.subtitle.isEmpty {
                                        Text(item.subtitle)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer()
                                Text(item.sourceLabel)
                                    .font(.caption2.bold())
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.blue.opacity(0.14))
                                    .clipShape(Capsule())
                            }
                            .padding(.vertical, 5)
                        }
                        .buttonStyle(.plain)
                        if item.id != navigationManager.placeSuggestions.last?.id {
                            Divider()
                        }
                    }
                }
                .padding(10)
                .background(Color(.tertiarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            // Route Provider & Travel Mode
            HStack {
                Text("Nguồn bản đồ:")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Picker("Nguồn bản đồ", selection: $navigationManager.routeProvider) {
                    ForEach(RouteProvider.allCases) { provider in
                        Text(provider.displayName).tag(provider)
                    }
                }
                .pickerStyle(.menu)
            }

            Picker("Phương tiện", selection: $navigationManager.travelMode) {
                ForEach(TravelMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            // Dual Output Mode toggles (.rpk real-time + ANCS fallback)
            HStack(spacing: 12) {
                Toggle(".rpk Real-time", isOn: $navigationManager.streamToRpkEnabled)
                    .font(.caption.weight(.semibold))
                    .toggleStyle(.switch)
                Toggle("ANCS Chữ", isOn: $navigationManager.ancsFallbackEnabled)
                    .font(.caption.weight(.semibold))
                    .toggleStyle(.switch)
            }

            if let error = navigationManager.errorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            // Primary action button
            if navigationManager.isNavigating {
                Button(role: .destructive) {
                    dismissKeyboard()
                    navigationManager.stopNavigation()
                } label: {
                    Label("Dừng dẫn đường", systemImage: "stop.circle.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            } else {
                Button {
                    dismissKeyboard()
                    Task {
                        await navigationManager.startLiveNavigation()
                    }
                } label: {
                    if navigationManager.isLoadingRoute {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                    } else {
                        Label("Bắt đầu dẫn đường", systemImage: "location.north.fill")
                            .frame(maxWidth: .infinity)
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(navigationManager.isLoadingRoute)
            }

            // Simulation & Test Push
            HStack(spacing: 10) {
                Button {
                    dismissKeyboard()
                    if navigationManager.isSimulationMode {
                        navigationManager.stopNavigation()
                    } else {
                        navigationManager.startSimulation()
                    }
                } label: {
                    Label(
                        navigationManager.isSimulationMode ? "Tắt chạy thử" : "Chạy thử (5s)",
                        systemImage: navigationManager.isSimulationMode ? "pause.circle.fill" : "play.circle.fill"
                    )
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .tint(navigationManager.isSimulationMode ? .orange : .blue)

                Button {
                    dismissKeyboard()
                    Task {
                        if notificationDispatcher.authorizationStatus != .authorized {
                            _ = await notificationDispatcher.requestAuthorization()
                        }
                        if navigationManager.ancsFallbackEnabled {
                            notificationDispatcher.sendTestNotification()
                        }
                        if navigationManager.streamToRpkEnabled && bleManager.isMiWearAuthenticated {
                            rpkManager.launchAndPingWatchApp()
                        }
                    }
                } label: {
                    Label("Test Push / RPK", systemImage: "bell.badge.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .tint(.purple)
            }
        }
        .padding()
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - 4. Route Steps List
    @ViewBuilder
    private var routeStepsCard: some View {
        if !navigationManager.steps.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Lộ trình (\(navigationManager.steps.count) chặng)")
                        .font(.headline)
                    Spacer()
                    if !navigationManager.totalDurationText.isEmpty {
                        Text(navigationManager.totalDurationText)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                }

                ForEach(navigationManager.steps) { step in
                    let isCurrent = step.index == navigationManager.currentStepIndex && navigationManager.isNavigating
                    HStack(alignment: .top, spacing: 10) {
                        Text(step.maneuver.emoji)
                            .font(.title3)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(step.instruction)
                                .font(.subheadline.weight(isCurrent ? .bold : .regular))
                            if step.distanceMeters > 0 {
                                Text(DistanceFormatter.compact(meters: step.distanceMeters))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        if isCurrent {
                            Text("Đang đi")
                                .font(.caption2.weight(.bold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.accentColor.opacity(0.2))
                                .clipShape(Capsule())
                        }
                    }
                    .padding(.vertical, 4)
                    if step.index < navigationManager.steps.count - 1 {
                        Divider()
                    }
                }
            }
            .padding()
            .background(Color(.secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }

    // MARK: - 5. Dispatched ANCS Logs
    private var recentNotificationLogsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("Lịch sử thông báo (ANCS)")
                    .font(.headline)
                Spacer()
                Text("Đã gửi: \(notificationDispatcher.totalSentCount)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                if !notificationDispatcher.logs.isEmpty || notificationDispatcher.totalSentCount > 0 {
                    Button("Xóa log") {
                        notificationDispatcher.clearLogs()
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }

            if notificationDispatcher.logs.isEmpty {
                Text("Chưa có thông báo nào trong phiên này (giữ tối đa 10 mục gần nhất).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(notificationDispatcher.logs) { entry in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(entry.title)
                                .font(.caption.weight(.bold))
                            Spacer()
                            Text(entry.milestoneLabel)
                                .font(.caption2)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.blue.opacity(0.12))
                                .clipShape(Capsule())
                        }
                        Text(entry.body)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 3)
                }
            }
        }
        .padding()
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - BLE Device Picker Sheet
    private var devicePickerSheet: some View {
        NavigationStack {
            List {
                Section("Thiết bị BLE tìm thấy") {
                    if bleManager.discoveredDevices.isEmpty {
                        Text("Đang quét... Nếu không thấy Mi Band 8 Pro, hãy kiểm tra xem vòng tay đã ghép đôi trong Mi Fitness chưa.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(bleManager.discoveredDevices) { device in
                            Button {
                                bleManager.connect(to: device)
                                showDevicePicker = false
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(device.name)
                                            .font(.subheadline.weight(device.isMiBandCandidate ? .bold : .regular))
                                            .foregroundStyle(.primary)
                                        Text(device.isSystemConnected ? "Đang kết nối hệ thống iOS" : "RSSI: \(device.rssi) dBm")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if device.isMiBandCandidate {
                                        Text("Xiaomi")
                                            .font(.caption2.weight(.semibold))
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 3)
                                            .background(Color.orange.opacity(0.2))
                                            .clipShape(Capsule())
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Chọn Mi Band 8 Pro")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Quét lại") {
                        bleManager.startScan()
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Đóng") {
                        bleManager.stopScan()
                        showDevicePicker = false
                    }
                }
            }
        }
    }
}
