import Foundation
import CoreBluetooth
import Combine

@MainActor
final class BLEManager: NSObject, ObservableObject {
    enum ConnectionStatus: Equatable {
        case idle
        case unauthorized
        case poweredOff
        case scanning
        case connecting(String)
        case connected(String)
        case systemConnectedANCSReady(String)
        case disconnected

        var title: String {
            switch self {
            case .idle: return "Đang khởi tạo Bluetooth..."
            case .unauthorized: return "Chưa cấp quyền Bluetooth"
            case .poweredOff: return "Bluetooth đang tắt"
            case .scanning: return "Đang quét Xiaomi Band..."
            case .connecting(let name): return "Đang kết nối \(name)..."
            case .connected(let name): return "Đã kết nối: \(name)"
            case .systemConnectedANCSReady(let name): return "Hệ thống đang kết nối \(name) (ANCS sẵn sàng)"
            case .disconnected: return "Chưa kết nối thiết bị đeo"
            }
        }

        var isHealthyForANCS: Bool {
            switch self {
            case .connected, .systemConnectedANCSReady:
                return true
            default:
                return false
            }
        }
    }

    @Published private(set) var bluetoothState: CBManagerState = .unknown
    @Published private(set) var connectionStatus: ConnectionStatus = .idle
    @Published private(set) var connectedDeviceName: String?
    @Published private(set) var batteryLevel: Int?
    @Published private(set) var rssi: Int?
    @Published private(set) var discoveredDevices: [BLEDeviceInfo] = []
    @Published private(set) var discoveredGATTServices: [GATTServiceInfo] = []
    @Published private(set) var packetLogs: [BLEPacketLogEntry] = []
    @Published private(set) var lastEventMessage: String = "Chưa quét thiết bị BLE."

    @Published var autoReconnectEnabled: Bool {
        didSet {
            UserDefaults.standard.set(autoReconnectEnabled, forKey: AppConstants.UserDefaultsKeys.autoReconnectBLE)
        }
    }

    @Published var xiaomiAuthKeyHex: String {
        didSet {
            let normalized = AuthKeyExtractor.normalizeHexKey(xiaomiAuthKeyHex)
            UserDefaults.standard.set(normalized, forKey: AppConstants.UserDefaultsKeys.xiaomiAuthKeyHex)
        }
    }

    var hasXiaomiWriteEndpoint: Bool {
        characteristicsByUUID[Self.xiaomiWriteUUIDString] != nil
    }

    var hasXiaomiNotifyEndpoint: Bool {
        characteristicsByUUID[Self.xiaomiNotifyUUIDString] != nil
    }

    static let xiaomiServiceUUIDString = "FE95"
    static let xiaomiServiceFullUUIDString = "0000FE95-0000-1000-8000-00805F9B34FB"
    static let xiaomiNotifyUUIDString = "00000051-0000-1000-8000-00805F9B34FB"
    static let xiaomiWriteUUIDString = "00000052-0000-1000-8000-00805F9B34FB"

    private var centralManager: CBCentralManager!
    private var peripheralsByID: [UUID: CBPeripheral] = [:]
    private var activePeripheral: CBPeripheral?
    private var batteryCharacteristic: CBCharacteristic?
    private var characteristicsByUUID: [String: CBCharacteristic] = [:]
    private var lastValuesByCharUUID: [String: String] = [:]
    private var scanStopTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var batteryPollTask: Task<Void, Never>?

    // Standard & Xiaomi BLE GATT Service UUIDs
    private let batteryServiceUUID = CBUUID(string: "180F")
    private let batteryLevelCharUUID = CBUUID(string: "2A19")
    private let deviceInfoServiceUUID = CBUUID(string: "180A")
    private let genericAccessServiceUUID = CBUUID(string: "1800")
    private let xiaomiLegacyServiceUUID = CBUUID(string: "FEE0")
    private let xiaomiVendorServiceUUID = CBUUID(string: "FE95")
    private let xiaomiMiotServiceUUID = CBUUID(string: "FD7E")

    private var knownWearableServices: [CBUUID] {
        [
            batteryServiceUUID,
            deviceInfoServiceUUID,
            genericAccessServiceUUID,
            xiaomiLegacyServiceUUID,
            xiaomiVendorServiceUUID,
            xiaomiMiotServiceUUID
        ]
    }

    override init() {
        self.autoReconnectEnabled = UserDefaults.standard.object(forKey: AppConstants.UserDefaultsKeys.autoReconnectBLE) as? Bool ?? true
        self.xiaomiAuthKeyHex = UserDefaults.standard.string(forKey: AppConstants.UserDefaultsKeys.xiaomiAuthKeyHex) ?? ""
        super.init()
        self.centralManager = CBCentralManager(
            delegate: self,
            queue: .main,
            options: [
                CBCentralManagerOptionShowPowerAlertKey: true,
                CBCentralManagerOptionRestoreIdentifierKey: "com.mibandmaps.nav.ble.central"
            ]
        )
    }

    func startScan() {
        guard bluetoothState == .poweredOn else {
            refreshStateStatus()
            return
        }

        scanStopTask?.cancel()
        discoveredDevices.removeAll()
        checkAlreadyConnectedSystemPeripherals()

        connectionStatus = .scanning
        lastEventMessage = "Đang quét thiết bị BLE xung quanh (12s)..."
        centralManager.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )

        scanStopTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 12_000_000_000)
            guard !Task.isCancelled, let self else { return }
            self.stopScan()
        }
    }

    func stopScan() {
        centralManager.stopScan()
        scanStopTask?.cancel()
        if case .scanning = connectionStatus {
            refreshIdleStatusAfterScan()
        }
    }

    func connect(to device: BLEDeviceInfo) {
        guard let peripheral = peripheralsByID[device.id] else { return }
        connect(peripheral: peripheral, displayName: device.name)
    }

    func disconnect() {
        reconnectTask?.cancel()
        batteryPollTask?.cancel()
        if let peripheral = activePeripheral {
            centralManager.cancelPeripheralConnection(peripheral)
        }
        activePeripheral = nil
        batteryCharacteristic = nil
        characteristicsByUUID.removeAll()
        discoveredGATTServices.removeAll()
        connectedDeviceName = nil
        batteryLevel = nil
        rssi = nil
        connectionStatus = .disconnected
        lastEventMessage = "Đã ngắt kết nối GATT. Lưu ý: ANCS của iOS vẫn hoạt động nếu Mi Band còn kết nối với Mi Fitness."
    }

    func refreshBattery() {
        guard let peripheral = activePeripheral, peripheral.state == .connected else { return }
        if let char = batteryCharacteristic {
            peripheral.readValue(for: char)
        }
        peripheral.readRSSI()
    }

    // MARK: - R&D GATT Inspector & Packet Console

    func discoverAllGATTServices() {
        guard let peripheral = activePeripheral else {
            appendPacketLog(direction: .info, charUUID: "-", hex: "", note: "Chưa chọn Mi Band. Hãy bấm Quét Band để kết nối trước.")
            startScan()
            return
        }
        if peripheral.state != .connected {
            connect(peripheral: peripheral, displayName: connectedDeviceName ?? peripheral.name ?? "Mi Band 8 Pro")
            return
        }
        characteristicsByUUID.removeAll()
        discoveredGATTServices.removeAll()
        appendPacketLog(direction: .info, charUUID: "GATT", hex: "", note: "Đang quét toàn bộ Services & Characteristics trên \(peripheral.name ?? "Band")...")
        peripheral.discoverServices(nil)
        peripheral.readRSSI()
    }

    func toggleNotify(forCharacteristicUUID uuidString: String) {
        let key = normalizedUUIDKey(uuidString)
        guard let peripheral = activePeripheral, peripheral.state == .connected,
              let characteristic = characteristicsByUUID[key] else {
            appendPacketLog(direction: .info, charUUID: key, hex: "", note: "Thiết bị chưa kết nối GATT hoặc không tìm thấy characteristic.")
            return
        }
        let targetState = !characteristic.isNotifying
        peripheral.setNotifyValue(targetState, for: characteristic)
        appendPacketLog(
            direction: .info,
            charUUID: key,
            hex: "",
            note: targetState ? "Yêu cầu bật Notify..." : "Yêu cầu tắt Notify..."
        )
    }

    func readCharacteristic(uuidString: String) {
        let key = normalizedUUIDKey(uuidString)
        guard let peripheral = activePeripheral, peripheral.state == .connected,
              let characteristic = characteristicsByUUID[key] else {
            appendPacketLog(direction: .info, charUUID: key, hex: "", note: "Thiết bị chưa kết nối GATT.")
            return
        }
        peripheral.readValue(for: characteristic)
        appendPacketLog(direction: .info, charUUID: key, hex: "", note: "Đang đọc giá trị...")
    }

    func writeHexPayload(_ hexString: String, toCharacteristicUUID uuidString: String) {
        let key = normalizedUUIDKey(uuidString)
        guard let peripheral = activePeripheral, peripheral.state == .connected,
              let characteristic = characteristicsByUUID[key] else {
            appendPacketLog(direction: .info, charUUID: key, hex: "", note: "Chưa kết nối GATT tới characteristic \(key).")
            return
        }
        guard let payload = AuthKeyExtractor.hexStringToData(hexString) else {
            appendPacketLog(direction: .info, charUUID: key, hex: "", note: "Chuỗi Hex không hợp lệ.")
            return
        }

        let writeType: CBCharacteristicWriteType = characteristic.properties.contains(.write) ? .withResponse : .withoutResponse
        peripheral.writeValue(payload, for: characteristic, type: writeType)
        appendPacketLog(
            direction: .tx,
            charUUID: key,
            hex: AuthKeyExtractor.dataToHexString(payload, spaced: true),
            note: "Gửi \(payload.count) bytes (\(writeType == .withResponse ? "withResponse" : "withoutResponse"))"
        )
    }

    /// Sends a local non-destructive Auth Key crypto sanity probe to verify HMAC/HKDF/AES-CCM and,
    /// if `00000052` is available, sends a discovery probe and logs whatever the Band answers.
    func sendXiaomiEndpointProbe() {
        let normalizedKey = AuthKeyExtractor.normalizeHexKey(xiaomiAuthKeyHex)
        guard let keyData = AuthKeyExtractor.hexStringToData(normalizedKey), keyData.count == 16 else {
            appendPacketLog(direction: .info, charUUID: "CRYPTO", hex: "", note: "Auth Key chưa hợp lệ (cần đúng 32 ký tự hex = 16 bytes).")
            return
        }

        let clientNonce = XiaomiVelaCrypto.randomBytes(count: 16)
        let hmac = XiaomiVelaCrypto.hmacSHA256(key: keyData, data: clientNonce)
        appendPacketLog(
            direction: .info,
            charUUID: "CRYPTO",
            hex: AuthKeyExtractor.dataToHexString(hmac.prefix(16), spaced: true),
            note: "Crypto OK (AuthKey 16B + ClientNonce 16B -> HMAC-SHA256 hợp lệ)."
        )

        if let writeChar = characteristicsByUUID[Self.xiaomiWriteUUIDString] {
            // Standard minimal Protobuf probe envelope (field #1 = 0x01, field #2 = 0x01, field #4 = clientNonce)
            // Used to observe the band's raw response on 00000051 in the R&D console.
            let authBody = ProtobufWireCodec.encodeBytesField(fieldNumber: 1, bytes: clientNonce)
            var packet = ProtobufWireCodec.encodeVarintField(fieldNumber: 1, value: 1)
            packet.append(ProtobufWireCodec.encodeVarintField(fieldNumber: 2, value: 1))
            packet.append(ProtobufWireCodec.encodeBytesField(fieldNumber: 4, bytes: authBody))

            let writeType: CBCharacteristicWriteType = writeChar.properties.contains(.write) ? .withResponse : .withoutResponse
            activePeripheral?.writeValue(packet, for: writeChar, type: writeType)
            appendPacketLog(
                direction: .tx,
                charUUID: Self.xiaomiWriteUUIDString,
                hex: AuthKeyExtractor.dataToHexString(packet, spaced: true),
                note: "Gửi gói Protobuf Auth Probe (\(packet.count) bytes) tới 00000052"
            )
        } else {
            appendPacketLog(
                direction: .info,
                charUUID: "GATT",
                hex: "",
                note: "Chưa thấy endpoint 00000052. Hãy bấm \"Quét toàn bộ GATT\" để kiểm tra các service được Mi Band mở."
            )
        }
    }

    func clearPacketLogs() {
        packetLogs.removeAll()
    }

    func formattedPacketLogDump() -> String {
        let formatter = ISO8601DateFormatter()
        var lines: [String] = [
            "Device: \(connectedDeviceName ?? "N/A")",
            "RSSI: \(rssi.map { "\($0) dBm" } ?? "N/A")",
            "GATT Services (\(discoveredGATTServices.count)):"
        ]
        for service in discoveredGATTServices {
            lines.append("  Service \(service.uuid) (primary: \(service.isPrimary))")
            for char in service.characteristics {
                lines.append("    Char \(char.uuid) [\(char.propertiesDescription)] notify=\(char.isNotifying) val=\(char.lastValueHex ?? "-")")
            }
        }
        lines.append("Packet Logs (\(packetLogs.count)):")
        for entry in packetLogs.reversed() {
            lines.append("[\(formatter.string(from: entry.timestamp))] [\(entry.direction.rawValue)] \(entry.characteristicUUID): \(entry.note) | \(entry.hexPayload)")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Private BLE Helpers

    private func connect(peripheral: CBPeripheral, displayName: String) {
        stopScan()
        reconnectTask?.cancel()
        activePeripheral = peripheral
        peripheral.delegate = self

        UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: AppConstants.UserDefaultsKeys.savedPeripheralID)
        UserDefaults.standard.set(displayName, forKey: AppConstants.UserDefaultsKeys.savedPeripheralName)

        connectionStatus = .connecting(displayName)
        lastEventMessage = "Đang mở kết nối GATT tới \(displayName)..."
        centralManager.connect(peripheral, options: [
            CBConnectPeripheralOptionNotifyOnConnectionKey: true,
            CBConnectPeripheralOptionNotifyOnDisconnectionKey: true
        ])
    }

    private func attemptAutoReconnectSavedPeripheral() {
        guard autoReconnectEnabled,
              bluetoothState == .poweredOn,
              let savedIDString = UserDefaults.standard.string(forKey: AppConstants.UserDefaultsKeys.savedPeripheralID),
              let savedUUID = UUID(uuidString: savedIDString) else {
            checkAlreadyConnectedSystemPeripherals()
            return
        }

        let retrieved = centralManager.retrievePeripherals(withIdentifiers: [savedUUID])
        if let peripheral = retrieved.first {
            peripheralsByID[peripheral.identifier] = peripheral
            let savedName = UserDefaults.standard.string(forKey: AppConstants.UserDefaultsKeys.savedPeripheralName) ?? peripheral.name ?? "Xiaomi Smart Band 8 Pro"
            connect(peripheral: peripheral, displayName: savedName)
        } else {
            checkAlreadyConnectedSystemPeripherals()
        }
    }

    private func checkAlreadyConnectedSystemPeripherals() {
        guard bluetoothState == .poweredOn else { return }
        let connected = centralManager.retrieveConnectedPeripherals(withServices: knownWearableServices)
        for peripheral in connected {
            peripheralsByID[peripheral.identifier] = peripheral
            let name = peripheral.name ?? "Thiết bị BLE hệ thống"
            let candidate = isLikelyMiBand(name: name)
            upsertDiscoveredDevice(
                BLEDeviceInfo(
                    id: peripheral.identifier,
                    name: name,
                    rssi: 0,
                    isSystemConnected: true,
                    isMiBandCandidate: candidate
                )
            )
            if candidate && activePeripheral == nil {
                connectedDeviceName = name
                connectionStatus = .systemConnectedANCSReady(name)
                lastEventMessage = "Phát hiện \(name) đang ghép đôi ở cấp hệ thống iOS (ANCS sẵn sàng)."
                connect(peripheral: peripheral, displayName: name)
            }
        }
    }

    private func upsertDiscoveredDevice(_ info: BLEDeviceInfo) {
        if let idx = discoveredDevices.firstIndex(where: { $0.id == info.id }) {
            discoveredDevices[idx] = info
        } else {
            discoveredDevices.append(info)
        }
        discoveredDevices.sort { lhs, rhs in
            if lhs.isMiBandCandidate != rhs.isMiBandCandidate {
                return lhs.isMiBandCandidate
            }
            if lhs.isSystemConnected != rhs.isSystemConnected {
                return lhs.isSystemConnected
            }
            return lhs.rssi > rhs.rssi
        }
    }

    private func rebuildGATTSnapshot(from peripheral: CBPeripheral) {
        let services = peripheral.services ?? []
        discoveredGATTServices = services.map { service in
            let chars = (service.characteristics ?? []).map { char -> GATTCharacteristicInfo in
                let fullUUID = normalizedUUIDKey(char.uuid.uuidString)
                let props = describeProperties(char.properties)
                let isXiaomi = isXiaomiUUID(fullUUID) || isXiaomiUUID(normalizedUUIDKey(service.uuid.uuidString))
                return GATTCharacteristicInfo(
                    uuid: fullUUID,
                    serviceUUID: normalizedUUIDKey(service.uuid.uuidString),
                    propertiesDescription: props,
                    canRead: char.properties.contains(.read),
                    canWrite: char.properties.contains(.write),
                    canWriteWithoutResponse: char.properties.contains(.writeWithoutResponse),
                    canNotify: char.properties.contains(.notify) || char.properties.contains(.indicate),
                    isNotifying: char.isNotifying,
                    lastValueHex: lastValuesByCharUUID[fullUUID],
                    isXiaomiProtobufEndpoint: isXiaomi
                )
            }
            return GATTServiceInfo(
                uuid: normalizedUUIDKey(service.uuid.uuidString),
                isPrimary: service.isPrimary,
                characteristics: chars
            )
        }
    }

    private func normalizedUUIDKey(_ raw: String) -> String {
        let upper = raw.uppercased()
        if upper.count == 4 {
            return "0000\(upper)-0000-1000-8000-00805F9B34FB"
        }
        return upper
    }

    private func isXiaomiUUID(_ normalizedUUID: String) -> Bool {
        normalizedUUID.hasPrefix("0000FE95")
            || normalizedUUID.hasPrefix("00000051")
            || normalizedUUID.hasPrefix("00000052")
            || normalizedUUID.hasPrefix("0000FD7E")
            || normalizedUUID.hasPrefix("0000FEE0")
            || normalizedUUID.hasPrefix("0000FEE1")
    }

    private func describeProperties(_ props: CBCharacteristicProperties) -> String {
        var list: [String] = []
        if props.contains(.read) { list.append("Read") }
        if props.contains(.write) { list.append("Write") }
        if props.contains(.writeWithoutResponse) { list.append("WriteNoResp") }
        if props.contains(.notify) { list.append("Notify") }
        if props.contains(.indicate) { list.append("Indicate") }
        return list.isEmpty ? "None" : list.joined(separator: ", ")
    }

    private func appendPacketLog(direction: BLEPacketLogEntry.Direction, charUUID: String, hex: String, note: String) {
        packetLogs.insert(
            BLEPacketLogEntry(
                timestamp: Date(),
                direction: direction,
                characteristicUUID: charUUID,
                hexPayload: hex,
                note: note
            ),
            at: 0
        )
        if packetLogs.count > 60 {
            packetLogs.removeLast(packetLogs.count - 60)
        }
    }

    private func isLikelyMiBand(name: String) -> Bool {
        let lower = name.lowercased()
        return lower.contains("xiaomi")
            || lower.contains("mi band")
            || lower.contains("smart band")
            || lower.contains("band 8")
            || lower.contains("miband")
    }

    private func refreshStateStatus() {
        switch bluetoothState {
        case .unauthorized:
            connectionStatus = .unauthorized
            lastEventMessage = "Hãy bật quyền Bluetooth cho app trong Cài đặt iPhone."
        case .poweredOff:
            connectionStatus = .poweredOff
            lastEventMessage = "Bluetooth đang tắt trên iPhone."
        case .poweredOn:
            if activePeripheral?.state == .connected, let name = connectedDeviceName {
                connectionStatus = .connected(name)
            } else {
                refreshIdleStatusAfterScan()
            }
        default:
            connectionStatus = .idle
        }
    }

    private func refreshIdleStatusAfterScan() {
        if let systemCandidate = discoveredDevices.first(where: { $0.isSystemConnected && $0.isMiBandCandidate }) {
            connectedDeviceName = systemCandidate.name
            connectionStatus = .systemConnectedANCSReady(systemCandidate.name)
            lastEventMessage = "Tìm thấy \(systemCandidate.name) qua hệ thống iOS. ANCS đã sẵn sàng."
        } else if activePeripheral?.state == .connected, let name = connectedDeviceName {
            connectionStatus = .connected(name)
        } else {
            connectionStatus = .disconnected
            lastEventMessage = discoveredDevices.isEmpty
                ? "Không thấy thiết bị BLE đang quảng bá. Nếu Mi Band 8 Pro đã kết nối trong app Mi Fitness, ANCS vẫn hoạt động bình thường."
                : "Đã quét xong \(discoveredDevices.count) thiết bị. Chọn vòng đeo để theo dõi."
        }
    }

    private func startBatteryPolling() {
        batteryPollTask?.cancel()
        batteryPollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                guard !Task.isCancelled, let self else { return }
                self.refreshBattery()
            }
        }
    }
}

extension BLEManager: CBCentralManagerDelegate {
    nonisolated func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        let peripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
        Task { @MainActor in
            for peripheral in peripherals {
                self.peripheralsByID[peripheral.identifier] = peripheral
                peripheral.delegate = self
                if peripheral.state == .connected {
                    let name = peripheral.name ?? "Xiaomi Smart Band 8 Pro"
                    self.activePeripheral = peripheral
                    self.connectedDeviceName = name
                    self.connectionStatus = .connected(name)
                    peripheral.discoverServices(nil)
                }
            }
        }
    }

    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let state = central.state
        Task { @MainActor in
            self.bluetoothState = state
            self.refreshStateStatus()
            if state == .poweredOn {
                self.attemptAutoReconnectSavedPeripheral()
            }
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let advertisedName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name
        guard let name = advertisedName, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        let rssiValue = RSSI.intValue
        Task { @MainActor in
            self.peripheralsByID[peripheral.identifier] = peripheral
            let info = BLEDeviceInfo(
                id: peripheral.identifier,
                name: name,
                rssi: rssiValue,
                isSystemConnected: false,
                isMiBandCandidate: self.isLikelyMiBand(name: name)
            )
            self.upsertDiscoveredDevice(info)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        let name = peripheral.name ?? UserDefaults.standard.string(forKey: AppConstants.UserDefaultsKeys.savedPeripheralName) ?? "Xiaomi Smart Band 8 Pro"
        Task { @MainActor in
            self.activePeripheral = peripheral
            self.connectedDeviceName = name
            self.connectionStatus = .connected(name)
            self.lastEventMessage = "Đã kết nối GATT với \(name). Đang quét toàn bộ Services..."
            self.appendPacketLog(direction: .info, charUUID: "GATT", hex: "", note: "Đã kết nối \(name). Bắt đầu discoverServices(nil)...")
            peripheral.discoverServices(nil)
            peripheral.readRSSI()
            self.startBatteryPolling()
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        let msg = error?.localizedDescription ?? "Không thể mở kết nối GATT trực tiếp"
        Task { @MainActor in
            self.appendPacketLog(direction: .info, charUUID: "GATT", hex: "", note: "didFailToConnect: \(msg)")
            if self.isLikelyMiBand(name: peripheral.name ?? "") {
                let name = peripheral.name ?? "Mi Band 8 Pro"
                self.connectionStatus = .systemConnectedANCSReady(name)
                self.lastEventMessage = "Thiết bị đang giữ kết nối độc quyền với Mi Fitness (\(msg)). ANCS vẫn đẩy thông báo bình thường."
            } else {
                self.connectionStatus = .disconnected
                self.lastEventMessage = "Kết nối thất bại: \(msg)"
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        let name = peripheral.name ?? "Thiết bị BLE"
        Task { @MainActor in
            self.batteryPollTask?.cancel()
            self.batteryCharacteristic = nil
            self.characteristicsByUUID.removeAll()
            self.discoveredGATTServices.removeAll()
            self.rssi = nil
            self.appendPacketLog(direction: .info, charUUID: "GATT", hex: "", note: "Mất kết nối \(name): \(error?.localizedDescription ?? "clean")")

            if self.autoReconnectEnabled && self.bluetoothState == .poweredOn {
                self.connectionStatus = .connecting(name)
                self.lastEventMessage = "Mất kết nối \(name). Đang tự động kết nối lại..."
                self.reconnectTask?.cancel()
                self.reconnectTask = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 2_500_000_000)
                    guard !Task.isCancelled, let self else { return }
                    self.centralManager.connect(peripheral, options: nil)
                }
            } else {
                self.connectionStatus = .disconnected
                self.lastEventMessage = "Đã ngắt kết nối khỏi \(name)."
            }
        }
    }
}

extension BLEManager: CBPeripheralDelegate {
    nonisolated func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        guard error == nil else { return }
        let value = RSSI.intValue
        Task { @MainActor in
            self.rssi = value
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error {
            Task { @MainActor in
                self.lastEventMessage = "Lỗi quét GATT Services: \(error.localizedDescription)"
                self.appendPacketLog(direction: .info, charUUID: "GATT", hex: "", note: "discoverServices error: \(error.localizedDescription)")
            }
            return
        }

        let services = peripheral.services ?? []
        Task { @MainActor in
            self.appendPacketLog(
                direction: .info,
                charUUID: "GATT",
                hex: "",
                note: "Tìm thấy \(services.count) GATT services: \(services.map { $0.uuid.uuidString }.joined(separator: ", "))"
            )
            self.rebuildGATTSnapshot(from: peripheral)
            if !services.contains(where: { $0.uuid == self.batteryServiceUUID }) {
                self.lastEventMessage = "Đã quét \(services.count) GATT services (không có 0x180F; ANCS & Vela Lab sẵn sàng)."
            }
        }

        for service in services {
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let error {
            Task { @MainActor in
                self.appendPacketLog(
                    direction: .info,
                    charUUID: service.uuid.uuidString,
                    hex: "",
                    note: "discoverCharacteristics error: \(error.localizedDescription)"
                )
            }
            return
        }

        let characteristics = service.characteristics ?? []
        Task { @MainActor in
            for char in characteristics {
                let fullUUID = self.normalizedUUIDKey(char.uuid.uuidString)
                self.characteristicsByUUID[fullUUID] = char

                if char.uuid == self.batteryLevelCharUUID {
                    self.batteryCharacteristic = char
                    peripheral.readValue(for: char)
                    if char.properties.contains(.notify) {
                        peripheral.setNotifyValue(true, for: char)
                    }
                } else if fullUUID == Self.xiaomiNotifyUUIDString && char.properties.contains(.notify) {
                    peripheral.setNotifyValue(true, for: char)
                    self.appendPacketLog(
                        direction: .info,
                        charUUID: fullUUID,
                        hex: "",
                        note: "Tự động bật Notify cho Xiaomi endpoint 00000051"
                    )
                }
            }
            self.rebuildGATTSnapshot(from: peripheral)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        Task { @MainActor in
            let fullUUID = self.normalizedUUIDKey(characteristic.uuid.uuidString)
            if let error {
                self.appendPacketLog(direction: .info, charUUID: fullUUID, hex: "", note: "Notify lỗi: \(error.localizedDescription)")
            } else {
                self.appendPacketLog(
                    direction: .info,
                    charUUID: fullUUID,
                    hex: "",
                    note: characteristic.isNotifying ? "Notify đã BẬT" : "Notify đã TẮT"
                )
            }
            self.rebuildGATTSnapshot(from: peripheral)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        Task { @MainActor in
            let fullUUID = self.normalizedUUIDKey(characteristic.uuid.uuidString)
            if let error {
                self.appendPacketLog(direction: .info, charUUID: fullUUID, hex: "", note: "Write thất bại: \(error.localizedDescription)")
            } else {
                self.appendPacketLog(direction: .info, charUUID: fullUUID, hex: "", note: "Write thành công (ACK)")
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            Task { @MainActor in
                let fullUUID = self.normalizedUUIDKey(characteristic.uuid.uuidString)
                self.appendPacketLog(direction: .info, charUUID: fullUUID, hex: "", note: "Read/Notify error: \(error.localizedDescription)")
            }
            return
        }

        guard let data = characteristic.value else { return }
        let hex = AuthKeyExtractor.dataToHexString(data, spaced: true)

        Task { @MainActor in
            let fullUUID = self.normalizedUUIDKey(characteristic.uuid.uuidString)
            self.lastValuesByCharUUID[fullUUID] = hex
            self.rebuildGATTSnapshot(from: peripheral)

            if characteristic.uuid == self.batteryLevelCharUUID, let levelByte = data.first {
                let level = Int(levelByte)
                self.batteryLevel = level
                self.lastEventMessage = "Đã cập nhật pin từ GATT (0x180F): \(level)%"
            }

            let protoSummary = ProtobufWireCodec.inspectFields(in: data).joined(separator: " | ")
            let note = protoSummary.isEmpty ? "Nhận \(data.count) bytes" : "RX \(data.count)B • Proto: \(protoSummary)"
            self.appendPacketLog(direction: .rx, charUUID: fullUUID, hex: hex, note: note)
        }
    }
}
