import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct VelaLabView: View {
    @ObservedObject var bleManager: BLEManager
    @ObservedObject var rpkManager: XiaomiRpkManager

    @State private var extractedCredentials: [ExtractedBandCredential] = []
    @State private var extractorMessage: String?
    @State private var extractorIsError = false
    @State private var targetWriteUUID: String = BLEManager.xiaomiWriteUUIDString
    @State private var customHexPayload: String = ""
    @State private var copiedFeedback = false
    @State private var exportRpkURL: URL?
    @State private var showShareSheet = false
    @State private var rpkActionMessage: String?
    @FocusState private var isInputFocused: Bool

    private var bundledRpkURL: URL? {
        Bundle.main.url(forResource: "MiBandNav", withExtension: "rpk")
    }

    private func dismissKeyboard() {
        isInputFocused = false
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    authKeySection
                    rpkInstallAndControlSection
                    gattExplorerSection
                    manualHexSenderSection
                    packetConsoleSection
                }
                .padding()
                .contentShape(Rectangle())
                .onTapGesture {
                    dismissKeyboard()
                }
            }
            .scrollDismissesKeyboard(.immediately)
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Vela R&D & .rpk")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Xong") {
                        dismissKeyboard()
                    }
                    .font(.body.weight(.semibold))
                }
            }
            .sheet(isPresented: $showShareSheet) {
                if let url = exportRpkURL {
                    ShareSheet(items: [url])
                }
            }
        }
    }

    // MARK: - 1. Auth Key (`encryptKey`) Manager & MiFitnessFolderParser
    private var authKeySection: some View {
        let isValid = MiBandAuthHelper.parseAuthKeyData(bleManager.xiaomiAuthKeyHex) != nil

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("AuthKey (miwear-auth)", systemImage: "key.fill")
                    .font(.headline)
                Spacer()
                Text(isValid ? "Hợp lệ (16B)" : "Chưa có / Sai")
                    .font(.caption2.weight(.bold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(isValid ? Color.green.opacity(0.18) : Color.orange.opacity(0.18))
                    .foregroundStyle(isValid ? .green : .orange)
                    .clipShape(Capsule())
            }

            Picker("Vùng Firmware", selection: $bleManager.xiaomiRegion) {
                Text("Quốc tế (GL)").tag("GL")
                Text("Nội địa (CN)").tag("CN")
            }
            .pickerStyle(.segmented)

            VStack(spacing: 8) {
                Button {
                    dismissKeyboard()
                    pickMiFitnessFolder()
                } label: {
                    Label("Chọn thư mục Mi Fitness / MHWCahe", systemImage: "folder.badge.gearshape")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)

                HStack(spacing: 8) {
                    Button {
                        dismissKeyboard()
                        pickMiFitnessFile()
                    } label: {
                        Label("Nhập .sqlite / .zip", systemImage: "doc.zipper")
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)

                    Button {
                        dismissKeyboard()
                        scanAppDocumentsFolder()
                    } label: {
                        Label("Quét thư mục app", systemImage: "tray.and.arrow.down")
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
            }

            HStack(spacing: 8) {
                TextField("Nhập 32 ký tự hex AuthKey...", text: $bleManager.xiaomiAuthKeyHex)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption.monospaced())
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($isInputFocused)
                    .submitLabel(.done)
                    .onSubmit { dismissKeyboard() }

                Button {
                    dismissKeyboard()
                    if let pasted = UIPasteboard.general.string {
                        bleManager.xiaomiAuthKeyHex = AuthKeyExtractor.normalizeHexKey(pasted)
                    }
                } label: {
                    Image(systemName: "doc.on.clipboard")
                }
                .buttonStyle(.bordered)
            }

            if let msg = extractorMessage {
                Text(msg)
                    .font(.caption)
                    .foregroundStyle(extractorIsError ? .red : .green)
            }

            if !extractedCredentials.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Thiết bị tìm thấy:")
                        .font(.caption.weight(.semibold))
                    ForEach(extractedCredentials) { item in
                        Button {
                            bleManager.xiaomiAuthKeyHex = item.authKeyHex
                            bleManager.xiaomiRegion = item.region
                            extractorMessage = "Đã chọn \(item.name) (\(item.region))."
                            extractorIsError = false
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(item.name) (\(item.region))")
                                    .font(.caption.weight(.bold))
                                Text(item.authKeyHex)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.blue)
                                Text("\(item.macAddress.isEmpty ? "" : item.macAddress + " • ")\(item.source)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                            .background(Color(.tertiarySystemGroupedBackground))
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding()
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - 2. QuickApp (.rpk) Installer & Real-Time Interconnect Control
    private var rpkInstallAndControlSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("QuickApp MiBandNav.rpk", systemImage: "app.badge.checkmark")
                    .font(.headline)
                Spacer()
                Text(bleManager.isMiWearAuthenticated ? "Auth OK" : "Chưa Auth")
                    .font(.caption2.weight(.bold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(bleManager.isMiWearAuthenticated ? Color.green.opacity(0.18) : Color.secondary.opacity(0.18))
                    .foregroundStyle(bleManager.isMiWearAuthenticated ? .green : .secondary)
                    .clipShape(Capsule())
            }

            if let info = bleManager.deviceInfo {
                Text("Model: \(info.model) • FW: \(info.firmware) • \(bleManager.transportMode.rawValue)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else if bleManager.transportMode != .unknown {
                Text("Transport: \(bleManager.transportMode.rawValue)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if let supports = bleManager.supportsThirdPartyApp {
                Label(
                    supports
                        ? "Firmware hỗ trợ QuickApp (type=20) qua BLE!"
                        : "Firmware chưa phản hồi type=20 qua BLE (nếu dùng bản Global stock, hãy Xuất .rpk để cài qua AstroBox / Mod Mi Fitness).",
                    systemImage: supports ? "checkmark.seal.fill" : "exclamationmark.triangle.fill"
                )
                .font(.caption2)
                .foregroundStyle(supports ? .green : .orange)
            }

            if bleManager.isInstallingRpk {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: bleManager.installProgress)
                    Text(bleManager.installStatusText)
                        .font(.caption2)
                        .foregroundStyle(.blue)
                }
            }

            if let bundled = bundledRpkURL {
                Button {
                    dismissKeyboard()
                    if let data = try? Data(contentsOf: bundled) {
                        installRpkData(data)
                    }
                } label: {
                    Label("Cài / Cập nhật MiBandNav.rpk tích hợp sẵn", systemImage: "arrow.down.app.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!bleManager.isMiWearAuthenticated || bleManager.isInstallingRpk)
            } else {
                Text("Bản build này chưa nhúng sẵn MiBandNav.rpk — bạn có thể chọn file .rpk rời bên dưới.")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }

            HStack(spacing: 8) {
                Button {
                    dismissKeyboard()
                    pickCustomRpkFile()
                } label: {
                    Label("Chọn file .rpk", systemImage: "folder")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(!bleManager.isMiWearAuthenticated || bleManager.isInstallingRpk)

                if let bundled = bundledRpkURL {
                    Button {
                        exportRpkURL = bundled
                        showShareSheet = true
                    } label: {
                        Label("Xuất .rpk", systemImage: "square.and.arrow.up")
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
            }

            HStack(spacing: 8) {
                Button {
                    rpkManager.requestInstalledAppList()
                } label: {
                    Label("Danh sách .rpk", systemImage: "list.bullet")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(!bleManager.isMiWearAuthenticated)

                Button {
                    rpkManager.launchAndPingWatchApp()
                } label: {
                    Label("Mở & Ping .rpk", systemImage: "paperplane.fill")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .tint(.purple)
                .disabled(!bleManager.isMiWearAuthenticated)
            }

            Text("Trạng thái RPK: \(rpkManager.lastStatus) (Đã gửi: \(rpkManager.totalFramesSent), Ack #\(rpkManager.lastAckSeq))")
                .font(.caption2)
                .foregroundStyle(.secondary)

            if let rpkActionMessage {
                Text(rpkActionMessage)
                    .font(.caption)
                    .foregroundStyle(.blue)
            }
        }
        .padding()
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - 3. GATT Services & Xiaomi Endpoints Inspector
    private var gattExplorerSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("GATT Services & Auth Handshake", systemImage: "antenna.radiowaves.left.and.right")
                    .font(.headline)
                Spacer()
                Text("\(bleManager.discoveredGATTServices.count) services")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 10) {
                Button {
                    dismissKeyboard()
                    bleManager.discoverAllGATTServices()
                } label: {
                    Label("Quét GATT", systemImage: "arrow.clockwise")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)

                Button {
                    dismissKeyboard()
                    bleManager.startMiWearAuthentication()
                } label: {
                    Label("Kết nối & Auth", systemImage: "bolt.horizontal.fill")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .tint(.purple)
            }

            if bleManager.discoveredGATTServices.isEmpty {
                Text("Mẹo: Vuốt tắt hẳn app Mi Fitness khỏi đa nhiệm iPhone trước khi bấm \"Kết nối & Auth\" để Band không bị chiếm phiên BLE.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(bleManager.discoveredGATTServices) { service in
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Service: \(service.uuid)")
                            .font(.caption.monospaced().weight(.bold))
                            .foregroundStyle(service.uuid.contains("FE95") || service.uuid.contains("FD7E") || service.uuid.contains("FEE0") ? .orange : .primary)

                        ForEach(service.characteristics) { char in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(char.uuid)
                                        .font(.caption2.monospaced().weight(.semibold))
                                        .foregroundStyle(char.isXiaomiProtobufEndpoint ? .blue : .primary)
                                    Spacer()
                                    if char.isXiaomiProtobufEndpoint {
                                        Text("Xiaomi")
                                            .font(.caption2.weight(.bold))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color.blue.opacity(0.15))
                                            .clipShape(Capsule())
                                    }
                                }
                                Text("Props: \(char.propertiesDescription)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                if let val = char.lastValueHex {
                                    Text("Value: \(val)")
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.green)
                                }
                                HStack(spacing: 8) {
                                    if char.canRead {
                                        Button("Read") { bleManager.readCharacteristic(uuidString: char.uuid) }
                                            .font(.caption2).buttonStyle(.bordered).controlSize(.mini)
                                    }
                                    if char.canNotify {
                                        Button(char.isNotifying ? "Notify ON" : "Notify") {
                                            bleManager.toggleNotify(forCharacteristicUUID: char.uuid)
                                        }
                                        .font(.caption2).buttonStyle(.bordered)
                                        .tint(char.isNotifying ? .green : .blue).controlSize(.mini)
                                    }
                                    if char.canWrite || char.canWriteWithoutResponse {
                                        Button("Chọn TX") { targetWriteUUID = char.uuid }
                                            .font(.caption2).buttonStyle(.bordered).tint(.purple).controlSize(.mini)
                                    }
                                }
                            }
                            .padding(8)
                            .background(Color(.tertiarySystemGroupedBackground))
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .padding()
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - 4. Manual Raw Hex TX Tester
    private var manualHexSenderSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Gửi Raw Hex tới GATT Characteristic")
                .font(.headline)

            TextField("Target Characteristic UUID", text: $targetWriteUUID)
                .textFieldStyle(.roundedBorder)
                .font(.caption2.monospaced())
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($isInputFocused)

            HStack(spacing: 8) {
                TextField("Ví dụ: 00 00 02 02 ...", text: $customHexPayload)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption.monospaced())
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($isInputFocused)

                Button("Gửi TX") {
                    dismissKeyboard()
                    bleManager.writeHexPayload(customHexPayload, toCharacteristicUUID: targetWriteUUID)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(customHexPayload.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding()
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - 5. Packet Console
    private var packetConsoleSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("Console BLE (\(bleManager.packetLogs.count))")
                    .font(.headline)
                Spacer()
                Button(copiedFeedback ? "Đã copy!" : "Copy Log") {
                    UIPasteboard.general.string = bleManager.formattedPacketLogDump()
                    copiedFeedback = true
                    Task {
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        copiedFeedback = false
                    }
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.bordered)
                .controlSize(.mini)

                if !bleManager.packetLogs.isEmpty {
                    Button("Xóa") { bleManager.clearPacketLogs() }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                }
            }

            if bleManager.packetLogs.isEmpty {
                Text("Chưa có gói tin BLE nào.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(bleManager.packetLogs.prefix(25)) { entry in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(entry.direction.rawValue)
                                .font(.caption2.monospaced().bold())
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(badgeColor(for: entry.direction).opacity(0.18))
                                .foregroundStyle(badgeColor(for: entry.direction))
                                .clipShape(Capsule())
                            Text(entry.characteristicUUID)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Text(entry.note)
                            .font(.caption2)
                        if !entry.hexPayload.isEmpty {
                            Text(entry.hexPayload)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.blue)
                        }
                    }
                    .padding(.vertical, 3)
                    Divider()
                }
            }
        }
        .padding()
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func badgeColor(for direction: BLEPacketLogEntry.Direction) -> Color {
        switch direction {
        case .tx: return .purple
        case .rx: return .green
        case .info: return .blue
        }
    }

    // MARK: - Pickers & Actions
    private func pickMiFitnessFolder() {
        NativeDocumentPicker.shared.presentFolderPicker { folderURL in
            let accessed = folderURL.startAccessingSecurityScopedResource()
            extractorMessage = "Đang quét thư mục \(folderURL.lastPathComponent)..."
            extractorIsError = false
            Task.detached {
                defer { if accessed { folderURL.stopAccessingSecurityScopedResource() } }
                let report = MiFitnessFolderParser.scanFolderAlreadyAccessedWithReport(at: folderURL)
                await MainActor.run {
                    applyScanReport(report, originLabel: folderURL.lastPathComponent)
                }
            }
        }
    }

    private func pickMiFitnessFile() {
        NativeDocumentPicker.shared.presentFilePicker(contentTypes: NativeDocumentPicker.miFitnessFileTypes) { urls in
            guard let first = urls.first else { return }
            extractorMessage = "Đang phân tích \(first.lastPathComponent)..."
            extractorIsError = false
            Task.detached {
                let report = MiFitnessFolderParser.scanSingleFileWithReport(at: first)
                await MainActor.run {
                    applyScanReport(report, originLabel: first.lastPathComponent)
                }
            }
        }
    }

    private func scanAppDocumentsFolder() {
        extractorMessage = "Đang quét thư mục ứng dụng..."
        extractorIsError = false
        Task.detached {
            let report = MiFitnessFolderParser.scanAppDocumentsFolderWithReport()
            await MainActor.run {
                applyScanReport(report, originLabel: "Documents")
            }
        }
    }

    private func applyScanReport(_ report: MiFitnessScanReport, originLabel: String) {
        extractedCredentials = report.credentials
        if let first = report.credentials.first {
            bleManager.xiaomiAuthKeyHex = first.authKeyHex
            bleManager.xiaomiRegion = first.region
            extractorMessage = "Tìm thấy \(report.credentials.count) AuthKey từ \(originLabel)!"
            extractorIsError = false
        } else {
            extractorMessage = "Không tìm thấy AuthKey trong \(originLabel) (đã quét \(report.filesScanned) file, \(report.sqliteOpened) SQLite). Mẹo: copy thư mục MHWCahe vào Trên iPhone → MiBand Nav rồi bấm Quét thư mục app."
            extractorIsError = true
        }
    }

    private func pickCustomRpkFile() {
        NativeDocumentPicker.shared.presentFilePicker(contentTypes: NativeDocumentPicker.rpkFileTypes) { urls in
            guard let first = urls.first, let data = try? Data(contentsOf: first) else {
                rpkActionMessage = "Không đọc được file .rpk đã chọn."
                return
            }
            installRpkData(data)
        }
    }

    private func installRpkData(_ data: Data) {
        rpkActionMessage = "Đang cài đặt .rpk lên đồng hồ..."
        Task {
            do {
                let installed = try await bleManager.installRpk(data: data)
                rpkActionMessage = "Cài thành công \(installed.name) v\(installed.versionCode)!"
            } catch {
                rpkActionMessage = "Lỗi cài .rpk: \(error.localizedDescription)"
            }
        }
    }
}
