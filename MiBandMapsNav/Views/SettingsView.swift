import SwiftUI

struct SettingsView: View {
    @ObservedObject var bleManager: BLEManager
    @ObservedObject var navigationManager: NavigationManager
    @ObservedObject var notificationDispatcher: NotificationDispatcher
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Google Directions API") {
                    SecureField("Nhập Google Maps API Key...", text: $navigationManager.googleAPIKey)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    Toggle("Dùng Apple Maps khi chưa có Google Key", isOn: $navigationManager.useAppleMapsFallback)

                    Text("Nếu chưa có Google API Key, bạn vẫn có thể test ngay bằng nút \"Chạy thử (5s/chặng)\" hoặc dùng Apple Maps fallback để dẫn đường GPS thực tế.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Bluetooth & Mi Band 8 Pro") {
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

                Section("Checklist hiển thị trên Mi Band 8 Pro (ANCS)") {
                    Label("1. Ghép đôi Mi Band 8 Pro trong app Mi Fitness.", systemImage: "1.circle")
                    Label("2. Mi Fitness > Thiết bị > Thông báo ứng dụng > Bật \"MiBand Nav\".", systemImage: "2.circle")
                    Label("3. Cài đặt iPhone > Bluetooth > chữ (i) cạnh Mi Band 8 Pro > Bật \"Chia sẻ thông báo hệ thống\".", systemImage: "3.circle")
                    Label("4. Khi đi đường, khóa màn hình hoặc chạy nền để iOS đẩy ANCS nhanh nhất lên cổ tay.", systemImage: "4.circle")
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
