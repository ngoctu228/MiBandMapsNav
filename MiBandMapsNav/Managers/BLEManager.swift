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
    @Published private(set) var lastEventMessage: String = "Chưa quét thiết bị BLE."
    @Published var autoReconnectEnabled: Bool {
        didSet {
            UserDefaults.standard.set(autoReconnectEnabled, forKey: AppConstants.UserDefaultsKeys.autoReconnectBLE)
        }
    }

    private var centralManager: CBCentralManager!
    private var peripheralsByID: [UUID: CBPeripheral] = [:]
    private var activePeripheral: CBPeripheral?
    private var batteryCharacteristic: CBCharacteristic?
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
        } else {
            peripheral.discoverServices([batteryServiceUUID])
        }
        peripheral.readRSSI()
    }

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
                    peripheral.discoverServices([self.batteryServiceUUID, self.deviceInfoServiceUUID])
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
            self.lastEventMessage = "Đã kết nối GATT với \(name). Đang kiểm tra Battery Service (0x180F)..."
            peripheral.discoverServices([self.batteryServiceUUID, self.deviceInfoServiceUUID])
            peripheral.readRSSI()
            self.startBatteryPolling()
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        let msg = error?.localizedDescription ?? "Không thể mở kết nối GATT trực tiếp"
        Task { @MainActor in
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
            self.rssi = nil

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
        guard error == nil, let services = peripheral.services else {
            Task { @MainActor in
                self.lastEventMessage = "Đã kết nối (không đọc được GATT Battery Service 0x180F - Mi Band 8 Pro vẫn nhận thông báo qua ANCS)."
            }
            return
        }

        let hasBattery = services.contains { $0.uuid == CBUUID(string: "180F") }
        for service in services where service.uuid == CBUUID(string: "180F") {
            peripheral.discoverCharacteristics([CBUUID(string: "2A19")], for: service)
        }

        if !hasBattery {
            Task { @MainActor in
                self.lastEventMessage = "Thiết bị không mở Battery Service 0x180F công khai; Mi Fitness quản lý pin trực tiếp, ANCS vẫn hoạt động."
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard error == nil, let characteristics = service.characteristics else { return }
        for char in characteristics where char.uuid == CBUUID(string: "2A19") {
            Task { @MainActor in
                self.batteryCharacteristic = char
            }
            peripheral.readValue(for: char)
            if char.properties.contains(.notify) {
                peripheral.setNotifyValue(true, for: char)
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil,
              characteristic.uuid == CBUUID(string: "2A19"),
              let data = characteristic.value,
              let levelByte = data.first else {
            return
        }
        let level = Int(levelByte)
        Task { @MainActor in
            self.batteryLevel = level
            self.lastEventMessage = "Đã cập nhật pin từ GATT (0x180F): \(level)%"
        }
    }
}
