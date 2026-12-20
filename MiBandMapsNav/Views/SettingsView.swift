import SwiftUI

struct SettingsView: View {
    @ObservedObject var bleManager: BLEManager
    @ObservedObject var navigationManager: NavigationManager
    @ObservedObject var notificationDispatcher: NotificationDispatcher
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Nguồn chỉ đường") {
                    Picker("Nhà cung cấp mặc định", selection: $navigationManager.routeProvider) {
                        ForEach(RouteProvider.allCases) { provider in
                            Text(provider.displayName).tag(provider)
                        }
                    }

                    SecureField("Google Directions API Key (không bắt buộc)", text: $navigationManager.googleAPIKey)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    Toggle("Dùng Apple Maps fallback khi OSRM lỗi", isOn: $navigationManager.useAppleMapsFallback)

                    Text("Mặc định dùng OpenStreetMap (OSRM) + Apple Maps hoàn toàn miễn phí, không cần Google API Key. Link chia sẻ từ Google Maps vẫn được giải mã và dẫn đường bình thường.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Đẩy dữ liệu lên Mi Band 8 Pro") {
                    Toggle("Đẩy real-time sang QuickApp (.rpk)", isOn: $navigationManager.streamToRpkEnabled)
                    Toggle("Bắn thông báo ANCS dự phòng", isOn: $navigationManager.ancsFallbackEnabled)
                    Toggle("Tự động kết nối lại BLE", isOn: $bleManager.autoReconnectEnabled)

                    Button("Đọc lại mức pin (0x180F)") {
                        bleManager.refreshBattery()
                    }
                    .disabled(!bleManager.connectionStatus.isHealthyForANCS)

                    if bleManager.connectedDeviceName != nil {
                        Button("Ngắt kết nối GATT", role: .destructive) {
                            bleManager.disconnect()
                        }
                    }
                }

                Section("Hướng dẫn cài đặt Beta (.rpk + ANCS)") {
                    Label("1. Vào tab Vela Lab để lấy AuthKey từ Mi Fitness (MHWCahe).", systemImage: "1.circle")
                    Label("2. Vuốt tắt hẳn Mi Fitness rồi bấm Kết nối & Auth trong Vela Lab.", systemImage: "2.circle")
                    Label("3. Cài MiBandNav.rpk (hoặc Xuất .rpk cài qua AstroBox nếu bản Global khóa cài qua BLE).", systemImage: "3.circle")
                    Label("4. Bật thêm Chia sẻ thông báo hệ thống + Mi Fitness > MiBand Nav để ANCS chạy song song.", systemImage: "4.circle")
                }
                .font(.caption)
            }
            .navigationTitle("Cài đặt")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Xong") {
                        dismiss()
                    }
                }
            }
        }
    }
}
