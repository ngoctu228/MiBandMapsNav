import SwiftUI
import UIKit

struct ContentView: View {
    @ObservedObject var bleManager: BLEManager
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
                    destinationInputCard
                    liveTurnPreviewCard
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
            .navigationTitle("MiBand Maps Nav")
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

    // MARK: - 1. Mi Band 8 Pro BLE & ANCS Card
    private var bandStatusCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(bleManager.connectionStatus.isHealthyForANCS ? Color.green.opacity(0.18) : Color.orange.opacity(0.18))
                        .frame(width: 44, height: 44)
                    Image(systemName: "applewatch.radiowaves.left.and.right")
                        .font(.title3)
                        .foregroundStyle(bleManager.connectionStatus.isHealthyForANCS ? .green : .orange)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(bleManager.connectionStatus.title)
                        .font(.subheadline.weight(.semibold))
                    Text(bleManager.lastEventMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer()
            }

            HStack(spacing: 12) {
                if let battery = bleManager.batteryLevel {
                    Label("\(battery)%", systemImage: "battery.75")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.green.opacity(0.15))
                        .clipShape(Capsule())
                }

                if let rssi = bleManager.rssi {
                    Label("\(rssi) dBm", systemImage: "antenna.radiowaves.left.and.right")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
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

    // MARK: - Permissions Banner
    @ViewBuilder
    private var permissionsBannerIfNeeded: some View {
        let needsNotif = notificationDispatcher.authorizationStatus != .authorized
        let needsLoc = navigationManager.locationAuthStatus == .notDetermined
            || navigationManager.locationAuthStatus == .denied
            || navigationManager.locationAuthStatus == .restricted

        if needsNotif || needsLoc {
            VStack(alignment: .leading, spacing: 8) {
                Label("Cần cấp quyền để đẩy ANCS & chạy ngầm", systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.orange)

                HStack(spacing: 10) {
                    if needsNotif {
                        Button("Bật Thông báo") {
                            Task {
                                _ = await notificationDispatcher.requestAuthorization()
                            }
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

    // MARK: - 2. Destination & Controls Card
    private var destinationInputCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Điểm đến Google Maps")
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

            TextField("Nhập địa chỉ, tọa độ hoặc link maps.app.goo.gl...", text: $navigationManager.destinationInput, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(1...3)
                .focused($isAddressFocused)
                .submitLabel(.done)
                .onSubmit {
                    dismissKeyboard()
                }
                .onChange(of: navigationManager.destinationInput) { newValue in
                    // Multi-line TextField (axis: .vertical) inserts "\n" on Return; treat Return as Done & dismiss keyboard.
                    if newValue.contains("\n") {
                        navigationManager.destinationInput = newValue
                            .replacingOccurrences(of: "\n", with: " ")
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        dismissKeyboard()
                    }
                }

            Picker("Phương tiện", selection: $navigationManager.travelMode) {
                ForEach(TravelMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            if let error = navigationManager.errorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            // Primary one-handed action buttons
            HStack(spacing: 10) {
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
            }

            // Simulation & Instant ANCS Test Row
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
                        navigationManager.isSimulationMode ? "Tắt chạy thử" : "Chạy thử (5s/chặng)",
                        systemImage: navigationManager.isSimulationMode ? "pause.circle.fill" : "play.circle.fill"
                    )
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .tint(navigationManager.isSimulationMode ? .orange : .blue)
                .controlSize(.regular)

                Button {
                    dismissKeyboard()
                    Task {
                        if notificationDispatcher.authorizationStatus != .authorized {
                            _ = await notificationDispatcher.requestAuthorization()
                        }
                        notificationDispatcher.sendTestNotification()
                    }
                } label: {
                    Label("Test Push", systemImage: "bell.badge.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .tint(.purple)
                .controlSize(.regular)
            }
        }
        .padding()
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - 3. Live Mi Band 8 Pro Preview Card
    private var liveTurnPreviewCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Xem trước thẻ trên Mi Band 8 Pro")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if navigationManager.isNavigating {
                    Text(navigationManager.routeSource.rawValue)
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.blue.opacity(0.15))
                        .clipShape(Capsule())
                }
            }

            if let step = navigationManager.currentStep {
                let isArrived = step.maneuver == .arrive
                VStack(alignment: .leading, spacing: 8) {
                    Text(step.formattedBandTitle(remainingMeters: navigationManager.remainingMetersToTurn, isArrived: isArrived))
                        .font(.title3.weight(.bold))
                        .foregroundStyle(.white)
                    Text(step.formattedBandBody(
                        remainingMeters: navigationManager.remainingMetersToTurn,
                        remainingToDestinationMeters: navigationManager.remainingToDestinationMeters,
                        isArrived: isArrived
                    ))
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.88))

                    if let next = navigationManager.nextStep {
                        Divider().background(Color.white.opacity(0.25))
                        Text("Tiếp: \(next.maneuver.emoji) \(next.maneuver.bandActionUppercase) • \(next.cleanedStreetName)")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.75))
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
                .background(
                    LinearGradient(
                        colors: [Color.black, Color(red: 0.12, green: 0.14, blue: 0.22)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text("⬅️ 150m • RẼ TRÁI")
                        .font(.headline.weight(.bold))
                        .foregroundStyle(.white)
                    Text("Vào: Lê Văn Lương • Đích 1.2km")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.82))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
                .background(Color.black.opacity(0.88))
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            }

            Text(navigationManager.statusBannerMessage)
                .font(.caption)
                .foregroundStyle(.secondary)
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
                Text("Lịch sử đẩy thông báo (ANCS)")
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
                Text("Chưa có thông báo nào được gửi trong phiên này. Tối đa 10 mục gần nhất sẽ được giữ lại và tự xóa khi bắt đầu chuyến mới.")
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
                        Text("Đang quét... Nếu không thấy Mi Band 8 Pro, hãy kiểm tra xem vòng tay đã ghép đôi trong app Mi Fitness chưa (khi đã ghép đôi, iOS tự chuyển thông báo qua ANCS).")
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
