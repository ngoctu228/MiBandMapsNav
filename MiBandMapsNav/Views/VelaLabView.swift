import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct VelaLabView: View {
    @ObservedObject var bleManager: BLEManager

    private enum ImportTarget {
        case manifestSQLite
        case rpkPackage
    }

    @State private var showFileImporter = false
    @State private var importTarget: ImportTarget = .manifestSQLite
    @State private var rpkImportMessage: String?
    @State private var rpkImportIsError = false
    @State private var extractedCandidates: [ExtractedKeyCandidate] = []
    @State private var extractorMessage: String?
    @State private var extractorIsError = false
    @State private var targetWriteUUID: String = BLEManager.xiaomiWriteUUIDString
    @State private var customHexPayload: String = ""
    @State private var copiedFeedback = false
    @FocusState private var isInputFocused: Bool

    private func dismissKeyboard() {
        isInputFocused = false
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    authKeySection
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
            .navigationTitle("Xiaomi Vela R&D Lab")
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
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: [.item],
                allowsMultipleSelection: false
            ) { result in
                handleImportedFileResult(result)
            }
        }
    }

    // MARK: - 1. Auth Key (`encryptKey`) Manager & SQLite Extractor
    private var authKeySection: some View {
        let isValid = AuthKeyExtractor.isValidAuthKey(bleManager.xiaomiAuthKeyHex)

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Auth Key (encryptKey 16-byte)", systemImage: "key.fill")
                    .font(.headline)
                Spacer()
                Text(isValid ? "Hợp lệ (32 hex)" : "Chưa có / Sai")
                    .font(.caption2.weight(.bold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(isValid ? Color.green.opacity(0.18) : Color.orange.opacity(0.18))
                    .foregroundStyle(isValid ? .green : .orange)
                    .clipShape(Capsule())
            }

            Text("Đường dẫn trong Tệp (Files) hoặc Filza:\nMi Fitness → MHWCahe → <user_id> → VirtualDevice_registerList → manifest.sqlite")
                .font(.caption2)
                .foregroundStyle(.secondary)

            HStack(spacing: 10) {
                Button {
                    dismissKeyboard()
                    importTarget = .manifestSQLite
                    showFileImporter = true
                } label: {
                    Label("Nhập manifest.sqlite", systemImage: "doc.badge.gearshape")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)

                Button {
                    dismissKeyboard()
                    if let pasted = UIPasteboard.general.string {
                        bleManager.xiaomiAuthKeyHex = AuthKeyExtractor.normalizeHexKey(pasted)
                    }
                } label: {
                    Label("Dán Key", systemImage: "doc.on.clipboard")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
            }

            TextField("Nhập 32 ký tự hex Auth Key...", text: $bleManager.xiaomiAuthKeyHex)
                .textFieldStyle(.roundedBorder)
                .font(.caption.monospaced())
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($isInputFocused)
                .submitLabel(.done)
                .onSubmit {
                    dismissKeyboard()
                }

            if let msg = extractorMessage {
                Text(msg)
                    .font(.caption)
                    .foregroundStyle(extractorIsError ? .red : .green)
            }

            if !extractedCandidates.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Key tìm thấy trong file:")
                        .font(.caption.weight(.semibold))
                    ForEach(extractedCandidates) { item in
                        Button {
                            bleManager.xiaomiAuthKeyHex = item.authKeyHex
                            extractorMessage = "Đã chọn Auth Key từ \(item.sourceLabel)."
                            extractorIsError = false
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.authKeyHex)
                                    .font(.caption2.monospaced().bold())
                                Text("\(item.sourceLabel)\(item.contextHint.isEmpty ? "" : " • \(item.contextHint)")")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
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

    // MARK: - 2. GATT Services & Xiaomi Endpoints Inspector
    private var gattExplorerSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("GATT Services & Endpoints", systemImage: "antenna.radiowaves.left.and.right")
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
                    Label("Quét toàn bộ GATT", systemImage: "arrow.clockwise")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)

                Button {
                    dismissKeyboard()
                    bleManager.sendXiaomiEndpointProbe()
                } label: {
                    Label("Test Auth Probe", systemImage: "bolt.horizontal.fill")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .tint(.purple)
                .controlSize(.regular)
            }

            // RPK Test Control (Enabled after MiWear authentication succeeds)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Button {
                        dismissKeyboard()
                        bleManager.testRequestRpkList()
                    } label: {
                        Label("Test RPK (20/1)", systemImage: "shippingbox.fill")
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.indigo)
                    .controlSize(.regular)
                    .disabled(!bleManager.isMiWearAuthenticated)

                    Button {
                        dismissKeyboard()
                        bleManager.probeSystemCommands()
                    } label: {
                        Label(
                            bleManager.isProbingSystemCommands ? "Đang dò..." : "Dò System (2/0..5)",
                            systemImage: "waveform.path.ecg"
                        )
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.teal)
                    .controlSize(.regular)
                    .disabled(!bleManager.isMiWearAuthenticated || bleManager.isProbingSystemCommands)
                }

                Button {
                    dismissKeyboard()
                    bleManager.runV10AllCasesMatrixProbe()
                } label: {
                    Label(
                        bleManager.isRunningMatrixProbe ? "Đang chạy V10 Probe (14 ca)..." : "Chạy V10 Matrix Probe (14 ca)",
                        systemImage: "flask.fill"
                    )
                    .font(.caption.weight(.semibold))
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .controlSize(.regular)
                .disabled(!bleManager.isMiWearAuthenticated || bleManager.isRunningMatrixProbe)

                Text(bleManager.isMiWearAuthenticated
                     ? bleManager.rpkManager.lastStatus
                     : "Bấm \"Test Auth Probe\" và chờ AuthConfirm REPLY OK để mở khóa Test RPK.")
                    .font(.caption2)
                    .foregroundStyle(bleManager.isMiWearAuthenticated ? Color.secondary : Color.orange)

                Divider()
                    .padding(.vertical, 4)

                HStack(spacing: 8) {
                    Button {
                        dismissKeyboard()
                        importTarget = .rpkPackage
                        showFileImporter = true
                    } label: {
                        Label("Chọn file .rpk", systemImage: "doc.badge.plus")
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .tint(.indigo)
                    .controlSize(.regular)

                    if bleManager.selectedRpkFileName != nil {
                        Button("Bỏ chọn") {
                            bleManager.clearSelectedRpkFile()
                            rpkImportMessage = nil
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                    }
                }

                if let fileName = bleManager.selectedRpkFileName {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Đã chọn: \(fileName) (\(bleManager.selectedRpkFileSize) bytes)")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Color.green)
                        if let sha = bleManager.selectedRpkSha256Hex {
                            Text("SHA-256: \(sha.prefix(24))...")
                                .font(.caption2.monospaced())
                                .foregroundStyle(Color.secondary)
                        }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(.tertiarySystemGroupedBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }

                if let msg = rpkImportMessage {
                    Text(msg)
                        .font(.caption2)
                        .foregroundStyle(rpkImportIsError ? Color.red : Color.green)
                }
            }

            if bleManager.discoveredGATTServices.isEmpty {
                Text("Chưa có dữ liệu GATT. Hãy bấm \"Quét toàn bộ GATT\" khi Band đang kết nối để kiểm tra các UUID thật (ví dụ FE95 / 00000051 / 00000052).")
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
                                        Button("Read") {
                                            bleManager.readCharacteristic(uuidString: char.uuid)
                                        }
                                        .font(.caption2)
                                        .buttonStyle(.bordered)
                                        .controlSize(.mini)
                                    }
                                    if char.canNotify {
                                        Button(char.isNotifying ? "Notify ON" : "Notify") {
                                            bleManager.toggleNotify(forCharacteristicUUID: char.uuid)
                                        }
                                        .font(.caption2)
                                        .buttonStyle(.bordered)
                                        .tint(char.isNotifying ? .green : .blue)
                                        .controlSize(.mini)
                                    }
                                    if char.canWrite || char.canWriteWithoutResponse {
                                        Button("Chọn TX") {
                                            targetWriteUUID = char.uuid
                                        }
                                        .font(.caption2)
                                        .buttonStyle(.bordered)
                                        .tint(.purple)
                                        .controlSize(.mini)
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

    // MARK: - 3. Manual Raw Hex TX Tester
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
                TextField("Ví dụ: 08 01 10 01", text: $customHexPayload)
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

    // MARK: - 4. Packet Console (TX / RX / GATT Logs)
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
                    Button("Xóa") {
                        bleManager.clearPacketLogs()
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }

            if bleManager.packetLogs.isEmpty {
                Text("Chưa có gói tin BLE nào. Bấm \"Quét toàn bộ GATT\" hoặc \"Test Auth Probe\" để xem dữ liệu thực tế từ Mi Band 8 Pro.")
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

    private func handleImportedFileResult(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            if importTarget == .rpkPackage {
                rpkImportMessage = "Không thể chọn file .rpk: \(error.localizedDescription)"
                rpkImportIsError = true
            } else {
                extractorMessage = "Không thể chọn file: \(error.localizedDescription)"
                extractorIsError = true
            }
        case .success(let urls):
            guard let url = urls.first else { return }
            if importTarget == .rpkPackage {
                do {
                    try bleManager.importRpkFile(from: url)
                    rpkImportMessage = "Đã nạp \(url.lastPathComponent) (\(bleManager.selectedRpkFileSize)B)."
                    rpkImportIsError = false
                } catch {
                    rpkImportMessage = "Lỗi đọc file .rpk: \(error.localizedDescription)"
                    rpkImportIsError = true
                }
                return
            }

            do {
                let candidates = try AuthKeyExtractor.extractFromImportedFile(at: url)
                extractedCandidates = candidates
                if let first = candidates.first {
                    bleManager.xiaomiAuthKeyHex = first.authKeyHex
                }
                extractorMessage = "Đã trích xuất \(candidates.count) Auth Key từ \(url.lastPathComponent)!"
                extractorIsError = false
            } catch {
                extractedCandidates = []
                extractorMessage = error.localizedDescription
                extractorIsError = true
            }
        }
    }
}
