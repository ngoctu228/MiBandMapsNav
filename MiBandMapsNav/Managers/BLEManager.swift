import Foundation
import CoreBluetooth
import Combine

enum XiaomiBLETransportMode: String {
    case unknown = "Chưa xác định"
    case bleV1Packet = "BLE V1 (0051/0052 • Band 8 Pro)"
    case velaV2L1 = "BLE V2 (005E/005F • Vela L1)"
}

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

    // MiWear / Vela Session State
    @Published private(set) var isMiWearAuthenticated: Bool = false
    @Published private(set) var transportMode: XiaomiBLETransportMode = .unknown
    @Published private(set) var deviceInfo: MiWearDeviceInfo?
    @Published private(set) var activeCipherMode: MiWearPostAuthCipherMode?
    @Published private(set) var watchHMACVerified: Bool?
    @Published private(set) var supportsThirdPartyApp: Bool?
    @Published private(set) var isProbing: Bool = false
    @Published private(set) var installedApps: [RpkAppInfo] = []
    @Published private(set) var targetAppRef: RpkRef?
    @Published private(set) var interconnectOpen: Bool = false
    @Published private(set) var isInstallingRpk: Bool = false
    @Published private(set) var installProgress: Double = 0
    @Published private(set) var installStatusText: String = ""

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

    @Published var xiaomiRegion: String {
        didSet {
            UserDefaults.standard.set(xiaomiRegion, forKey: AppConstants.UserDefaultsKeys.xiaomiRegion)
        }
    }

    var hasXiaomiWriteEndpoint: Bool {
        activeWriteCharacteristic != nil
    }

    var hasXiaomiNotifyEndpoint: Bool {
        !activeNotifyCharacteristics.isEmpty
    }

    static let xiaomiServiceUUIDString = "FE95"
    static let xiaomiServiceFullUUIDString = "0000FE95-0000-1000-8000-00805F9B34FB"
    static let xiaomiNotifyUUIDString = "00000051-0000-1000-8000-00805F9B34FB"
    static let xiaomiWriteUUIDString = "00000052-0000-1000-8000-00805F9B34FB"
    static let xiaomiMassNotifyUUIDString = "00000053-0000-1000-8000-00805F9B34FB"
    static let xiaomiMassWriteUUIDString = "00000054-0000-1000-8000-00805F9B34FB"
    static let xiaomiV2NotifyUUIDString = "0000005E-0000-1000-8000-00805F9B34FB"
    static let xiaomiV2WriteUUIDString = "0000005F-0000-1000-8000-00805F9B34FB"

    weak var rpkManager: XiaomiRpkManager?

    private var centralManager: CBCentralManager!
    private var peripheralsByID: [UUID: CBPeripheral] = [:]
    private var activePeripheral: CBPeripheral?
    private var batteryCharacteristic: CBCharacteristic?
    private var characteristicsByUUID: [String: CBCharacteristic] = [:]
    private var activeWriteCharacteristic: CBCharacteristic?
    private var activeNotifyCharacteristics: [CBCharacteristic] = []
    private var lastValuesByCharUUID: [String: String] = [:]
    private var scanStopTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var batteryPollTask: Task<Void, Never>?

    // Protocol codecs & waiters
    private let txCodec = MiWearFrameCodec()
    private var rxCodecs: [String: MiWearFrameCodec] = [:]
    private let handshakeGate = MiWearHandshakeGate()
    private let packetWaiter = MiWearPacketWaiter()
    private var authTask: Task<Void, Never>?

    private struct PendingInterconnectWaiter {
        let id: UUID
        let predicate: ([String: Any]) -> Bool
        let continuation: CheckedContinuation<[String: Any], Error>
        var timeoutTask: Task<Void, Never>?
    }
    private var interconnectWaiters: [PendingInterconnectWaiter] = []

    // Crypto session state
    private var pendingPhoneNonce: Data?
    private var sessionKeys: MiWearSessionKeys?
    private var txCounter: UInt32 = 0
    private var rxCounter: UInt32 = 0
    private var lastRPKInstallResult: (status: UInt32, packageName: String)?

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
        self.xiaomiRegion = UserDefaults.standard.string(forKey: AppConstants.UserDefaultsKeys.xiaomiRegion) ?? "GL"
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

    // MARK: - Discovery & Connection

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
        authTask?.cancel()
        reconnectTask?.cancel()
        batteryPollTask?.cancel()

        if let ref = targetAppRef, interconnectOpen, isMiWearAuthenticated {
            let pkt = MiWearProtobuf.buildPhoneAppStatus(ref: ref, status: 2)
            sendEncryptedWearPacket(pkt, label: "PhoneAppStatus(2)")
        }
        if let peripheral = activePeripheral {
            centralManager.cancelPeripheralConnection(peripheral)
        }
        resetMiWearSessionState()
        activePeripheral = nil
        batteryCharacteristic = nil
        characteristicsByUUID.removeAll()
        discoveredGATTServices.removeAll()
        connectedDeviceName = nil
        batteryLevel = nil
        rssi = nil
        connectionStatus = .disconnected
        lastEventMessage = "Đã ngắt kết nối GATT. ANCS iOS vẫn hoạt động nếu Mi Band còn ghép với Mi Fitness."
        rpkManager?.onDisconnect()
    }

    func refreshBattery() {
        guard let peripheral = activePeripheral, peripheral.state == .connected else { return }
        if let char = batteryCharacteristic {
            peripheral.readValue(for: char)
        }
        peripheral.readRSSI()
    }

    private func resetMiWearSessionState() {
        authTask?.cancel()
        authTask = nil
        txCodec.reset()
        rxCodecs.removeAll()
        handshakeGate.reset()
        packetWaiter.cancelAll()
        cancelAllInterconnectWaiters(error: CancellationError())
        pendingPhoneNonce = nil
        sessionKeys = nil
        txCounter = 0
        rxCounter = 0
        isMiWearAuthenticated = false
        transportMode = .unknown
        deviceInfo = nil
        activeCipherMode = nil
        watchHMACVerified = nil
        supportsThirdPartyApp = nil
        isProbing = false
        installedApps = []
        targetAppRef = nil
        interconnectOpen = false
        lastRPKInstallResult = nil
        activeWriteCharacteristic = nil
        activeNotifyCharacteristics.removeAll()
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

    // MARK: - Unified MiWear Auth Handshake (BLE V1 & BLE V2)

    func startMiWearAuthentication() {
        authTask?.cancel()
        authTask = Task { [weak self] in
            await self?.runMiWearHandshakeSequence()
        }
    }

    func sendXiaomiEndpointProbe() {
        startMiWearAuthentication()
    }

    private func runMiWearHandshakeSequence() async {
        guard let authKey = MiBandAuthHelper.parseAuthKeyData(xiaomiAuthKeyHex) else {
            appendPacketLog(direction: .info, charUUID: "CRYPTO", hex: "", note: "Auth Key chưa hợp lệ (cần đúng 32 ký tự hex = 16 bytes).")
            return
        }
        guard activeWriteCharacteristic != nil else {
            appendPacketLog(direction: .info, charUUID: "GATT", hex: "", note: "Chưa thấy endpoint 0052/005F. Hãy bấm Quét toàn bộ GATT trước.")
            return
        }

        isMiWearAuthenticated = false
        sessionKeys = nil
        activeCipherMode = nil
        watchHMACVerified = nil
        txCounter = 0
        rxCounter = 0

        // For BLE V2 (005E/005F), open L1 SessionConfig first
        if transportMode == .velaV2L1 {
            let opened = await openL1SessionIfNeeded()
            if !opened {
                appendPacketLog(direction: .info, charUUID: "L1", hex: "", note: "Không nhận được SessionConfig từ Band V2. Hãy vuốt tắt hẳn Mi Fitness rồi thử lại.")
                return
            }
        }

        let phoneNonce = MiWearCrypto.randomBytes(16)
        self.pendingPhoneNonce = phoneNonce

        var step2Packet: MiWearParsedPacket?
        var matchedVariant: MiWearAuthVariant = .commandAuthField30

        for variant in MiWearAuthVariant.allCases {
            let step1 = MiWearProtobuf.buildAuthStep1(phoneNonce: phoneNonce, variant: variant)
            appendPacketLog(
                direction: .tx,
                charUUID: activeWriteCharacteristic?.uuid.uuidString ?? "TX",
                hex: MiWearCrypto.hexString(step1),
                note: "TX Auth Step 1 [\(variant.rawValue)] phoneNonce=\(MiWearCrypto.hexString(phoneNonce).prefix(12))..."
            )
            sendPlainWearPacket(step1, label: "AuthStep1")

            if let resp = try? await packetWaiter.wait(
                timeoutSeconds: 3.5,
                description: "Auth Step 2",
                matching: { pkt in
                    pkt.type == MiWearProtobuf.CommandType.account && pkt.subtype == 26
                }
            ) {
                step2Packet = resp
                matchedVariant = variant
                break
            }
        }

        guard let step2 = step2Packet,
              let (watchNonce, watchHMAC) = MiWearProtobuf.parseAuthStep2(step2) else {
            appendPacketLog(direction: .info, charUUID: "AUTH", hex: "", note: "Band không phản hồi Step 1. Hãy vuốt tắt hẳn Mi Fitness trên iPhone rồi thử lại.")
            return
        }

        let keys = MiWearCrypto.deriveSessionKeys(authKey: authKey, phoneNonce: phoneNonce, watchNonce: watchNonce)
        self.sessionKeys = keys

        var watchProof = Data()
        watchProof.append(watchNonce)
        watchProof.append(phoneNonce)
        let expectedWatchHMAC = MiWearCrypto.hmacSHA256(key: keys.decKey, message: watchProof)
        let hmacOK = (expectedWatchHMAC == watchHMAC)
        self.watchHMACVerified = hmacOK

        appendPacketLog(
            direction: .info,
            charUUID: "HKDF",
            hex: MiWearCrypto.hexString(keys.encKey + keys.decKey),
            note: "watchHMAC=\(hmacOK ? "OK 100%" : "MISMATCH (kiểm tra lại AuthKey!)")"
        )
        guard hmacOK else { return }

        var phoneProof = Data()
        phoneProof.append(phoneNonce)
        phoneProof.append(watchNonce)
        let phoneHMAC = MiWearCrypto.hmacSHA256(key: keys.encKey, message: phoneProof)

        // Band 8 Pro BLE V1 expects {#1=2}; Vela V2 expects {#1=1, #2=float(18), ...}
        let devInfoProto = (transportMode == .velaV2L1)
            ? MiWearProtobuf.buildAuthDeviceInfoVelaV5(phoneModel: "iPhone", apiLevel: 18.0, region: xiaomiRegion)
            : MiWearProtobuf.buildAuthDeviceInfoBand8Pro()

        let encryptedDevInfo = MiWearCrypto.aes128CCMEncrypt(
            plaintext: devInfoProto,
            key: keys.encKey,
            noncePrefix4: keys.encNonce,
            counter: 0
        )

        let step3 = MiWearProtobuf.buildAuthStep3(
            encryptedNonces: phoneHMAC,
            encryptedDeviceInfo: encryptedDevInfo,
            variant: matchedVariant
        )
        sendPlainWearPacket(step3, label: "AuthStep3")

        guard let step3Result = try? await packetWaiter.wait(
            timeoutSeconds: 5.0,
            description: "Auth Step 3",
            matching: { pkt in
                pkt.type == MiWearProtobuf.CommandType.account && pkt.subtype == 27
            }
        ) else {
            appendPacketLog(direction: .info, charUUID: "AUTH", hex: "", note: "Timeout chờ Auth Step 3.")
            return
        }

        let status = MiWearProtobuf.parseAuthStep3Status(step3Result)
        if let st = status, st != 0 && st != 1 {
            appendPacketLog(direction: .info, charUUID: "AUTH", hex: "", note: "Band từ chối Auth Step 3 (status=\(st)).")
            return
        }

        isMiWearAuthenticated = true
        lastEventMessage = "Đã xác thực MiWear thành công với \(connectedDeviceName ?? "Mi Band")!"
        appendPacketLog(direction: .info, charUUID: "AUTH", hex: "", note: "Xác thực miwear-auth THÀNH CÔNG! Đang dò kênh mã hóa & QuickApp...")

        try? await Task.sleep(nanoseconds: 200_000_000)
        await probeBandCapabilities()
    }

    private func openL1SessionIfNeeded() async -> Bool {
        if await handshakeGate.waitForSessionConfig(timeoutSeconds: 0.4) {
            return true
        }
        let reqFrame = MiWearFrameCodec.encodeSessionConfigRequest(sequence: 0)
        for attempt in 1...3 {
            appendPacketLog(direction: .tx, charUUID: "L1", hex: MiWearCrypto.hexString(reqFrame), note: "TX SessionConfig \(attempt)/3")
            writeRawFrame(reqFrame, label: "SessionConfig(\(attempt))", logVerbose: false)
            if await handshakeGate.waitForSessionConfig(timeoutSeconds: 1.8) {
                try? await Task.sleep(nanoseconds: 150_000_000)
                return true
            }
        }
        return false
    }

    func probeBandCapabilities() async {
        guard isMiWearAuthenticated, !isProbing else { return }
        isProbing = true
        defer { isProbing = false }

        let getInfo = MiWearProtobuf.buildGetDeviceInfo()
        let probeOrder: [MiWearPostAuthCipherMode] = (transportMode == .bleV1Packet)
            ? [.ccmCounter0, .ccmSequenceLE, .velaV5CTR, .ccmCounter1, .plain]
            : [.velaV5CTR, .ccmCounter0, .miWearCTRNonceBE, .ccmSequenceLE, .ccmCounter1, .plain]

        var foundInfo: MiWearDeviceInfo?
        for mode in probeOrder {
            activeCipherMode = mode
            txCounter = 0
            rxCounter = 0
            sendWearPacket(getInfo, mode: mode, label: "GetDeviceInfo(\(mode.rawValue))")
            if let resp = try? await packetWaiter.wait(
                timeoutSeconds: 1.8,
                description: "GetDeviceInfo",
                matching: { pkt in
                    pkt.type == MiWearProtobuf.CommandType.system
                }
            ) {
                foundInfo = MiWearProtobuf.parseDeviceInfo(resp)
                appendPacketLog(
                    direction: .info,
                    charUUID: "SYS",
                    hex: "",
                    note: "Kênh sau Auth THÔNG [\(mode.rawValue)] • Model=\(foundInfo?.model ?? "?") FW=\(foundInfo?.firmware ?? "?")"
                )
                break
            }
        }

        if foundInfo == nil {
            // Even if GetDeviceInfo (2/2) isn't answered on some Band 8 Pro firmwares, default TX cipher to ccmCounter0
            activeCipherMode = (transportMode == .bleV1Packet) ? .ccmCounter0 : .velaV5CTR
            appendPacketLog(direction: .info, charUUID: "SYS", hex: "", note: "GetDeviceInfo (2/2) chưa phản hồi; giữ cipher \(activeCipherMode?.rawValue ?? "") để thử QuickApp (type=20).")
        } else {
            self.deviceInfo = foundInfo
        }

        do {
            let apps = try await refreshInstalledApps()
            supportsThirdPartyApp = true
            appendPacketLog(direction: .info, charUUID: "RPK", hex: "", note: "THIRDPARTY_APP (20/0) MỞ! Tìm thấy \(apps.count) QuickApp.")
        } catch {
            supportsThirdPartyApp = false
            appendPacketLog(direction: .info, charUUID: "RPK", hex: "", note: "QuickApp (20/0) chưa phản hồi — firmware Global stock có thể khóa cài .rpk qua BLE (vẫn có thể xuất file .rpk cài qua AstroBox/Mod Mi Fitness).")
        }
    }

    // MARK: - QuickApp (.rpk) Management & Install

    @discardableResult
    func refreshInstalledApps() async throws -> [RpkAppInfo] {
        guard isMiWearAuthenticated else { throw MiWearProtocolError.notConnected }
        sendEncryptedWearPacket(MiWearProtobuf.buildGetAppList(), label: "GetAppList(20/0)")
        let resp = try await packetWaiter.wait(
            timeoutSeconds: 4.0,
            description: "GetAppList (20/0)",
            matching: { pkt in
                pkt.type == MiWearProtobuf.CommandType.thirdPartyApp && pkt.subtype == 0
            }
        )
        let apps = MiWearProtobuf.parseAppList(resp)
        self.installedApps = apps
        if let found = apps.first(where: { $0.packageName == AppConstants.rpkPackageName }) {
            self.targetAppRef = found.ref
            rpkManager?.registerInstalledApp(id: found.packageName, sha: found.fingerprint)
            appendPacketLog(direction: .info, charUUID: "RPK", hex: "", note: "Đã thấy \(found.packageName) v\(found.versionCode) trên đồng hồ!")
        }
        return apps
    }

    func installRpk(data: Data) async throws -> RpkAppInfo {
        guard isMiWearAuthenticated else { throw MiWearProtocolError.notConnected }
        guard let meta = MiWearInstallSupport.parseRpkMetadata(from: data) else {
            throw MiWearProtocolError.installFailed("File .rpk không chứa manifest.json hợp lệ.")
        }

        isInstallingRpk = true
        installProgress = 0
        installStatusText = "Đang chuẩn bị cài \(meta.name) (\(data.count / 1024) KB)..."
        lastRPKInstallResult = nil
        defer {
            isInstallingRpk = false
            installStatusText = ""
        }

        let size = UInt32(data.count)
        let md5 = MiWearCrypto.md5(data)

        // 1. 20/1 PrepareInstall
        sendEncryptedWearPacket(
            MiWearProtobuf.buildPrepareInstall(packageName: meta.packageName, versionCode: meta.versionCode, size: size),
            label: "PrepareInstall(20/1)"
        )
        let prepResp = try await packetWaiter.wait(
            timeoutSeconds: 6.0,
            description: "PrepareInstall (20/1)",
            matching: { pkt in
                pkt.type == MiWearProtobuf.CommandType.thirdPartyApp
            }
        )
        if let approvalCmd = MiWearProtobuf.parsePrepareInstallCmd(prepResp), approvalCmd != 0 {
            throw MiWearProtocolError.installFailed("Band từ chối cài RPK (cmd=\(approvalCmd)).")
        }

        // 2. 22/0 DataUploadRequest
        installStatusText = "Đang thương lượng truyền tệp (22/0)..."
        sendEncryptedWearPacket(
            MiWearProtobuf.buildDataUploadRequest(md5sum: md5, size: size, uploadType: 64),
            label: "DataUploadReq(22/0)"
        )
        let uploadResp = try await packetWaiter.wait(
            timeoutSeconds: 6.0,
            description: "DataUploadAck (22/0)",
            matching: { pkt in
                pkt.type == MiWearProtobuf.CommandType.dataUpload
            }
        )
        let ack = MiWearProtobuf.parseDataUploadAck(uploadResp)
        let resumePos = Int(ack?.resumePosition ?? 0)

        // 3. Mass Transfer
        let massBlock = MiWearInstallSupport.buildMassDataBlock(fileData: data, md5sum: md5, resumeOffset: resumePos)
        let fragments = MiWearInstallSupport.fragmentMassBlock(massBlock, maxFragmentSize: 880)
        appendPacketLog(direction: .info, charUUID: "MASS", hex: "", note: "Truyền \(fragments.count) mảnh (\(data.count)B)...")

        for (idx, frag) in fragments.enumerated() {
            if transportMode == .velaV2L1 {
                let frame = txCodec.encodeDataFrame(channel: .mass, opcode: .plain, payload: frag)
                writeRawFrame(frame, label: "Mass(\(idx + 1)/\(fragments.count))", logVerbose: idx == 0 || idx + 1 == fragments.count)
            } else {
                // On BLE V1, write Mass fragments to 00000054 if available, else 00000052
                let massChar = characteristicsByUUID[Self.xiaomiMassWriteUUIDString] ?? activeWriteCharacteristic
                if let ch = massChar, let p = activePeripheral {
                    let wt: CBCharacteristicWriteType = ch.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
                    let mtu = max(20, p.maximumWriteValueLength(for: wt))
                    for slice in MiWearFrameCodec.fragmentForMTU(frag, mtu: mtu) {
                        p.writeValue(slice, for: ch, type: wt)
                    }
                }
            }
            installProgress = Double(idx + 1) / Double(max(1, fragments.count))
            installStatusText = "Đang cài \(meta.name) (\(Int(installProgress * 100))%)..."
            try await Task.sleep(nanoseconds: 70_000_000)
        }

        installStatusText = "Đang chờ Band giải nén & xác nhận..."
        if lastRPKInstallResult == nil {
            if let resPkt = try? await packetWaiter.wait(timeoutSeconds: 15.0, description: "InstallResult (20/2)", matching: { pkt in
                pkt.type == MiWearProtobuf.CommandType.thirdPartyApp && pkt.subtype == 2
            }), let res = MiWearProtobuf.parseInstallResult(resPkt) {
                lastRPKInstallResult = res
            }
        }

        let apps = try await refreshInstalledApps()
        guard let confirmed = apps.first(where: { $0.packageName == meta.packageName }) else {
            let hint = lastRPKInstallResult.map { " (status=\($0.status))" } ?? ""
            throw MiWearProtocolError.installFailed("Đã truyền xong nhưng chưa thấy \(meta.packageName) trong danh sách\(hint).")
        }

        self.targetAppRef = confirmed.ref
        sendEncryptedWearPacket(MiWearProtobuf.buildLaunchApp(ref: confirmed.ref), label: "LaunchApp")
        sendEncryptedWearPacket(MiWearProtobuf.buildPhoneAppStatus(ref: confirmed.ref, status: 1), label: "PhoneAppStatus(1)")
        interconnectOpen = true
        return confirmed
    }

    // MARK: - Interconnect Channel (20/4, 20/6, 20/7, 20/8, 20/9)

    func ensureInterconnectReady(packageName: String = AppConstants.rpkPackageName) async throws -> RpkRef {
        guard isMiWearAuthenticated else { throw MiWearProtocolError.notConnected }

        if targetAppRef == nil || targetAppRef?.packageName != packageName {
            let apps = try await refreshInstalledApps()
            if let found = apps.first(where: { $0.packageName == packageName }) {
                targetAppRef = found.ref
            }
        }

        let ref = targetAppRef ?? RpkRef(packageName: packageName, fingerprint: Data())
        if !interconnectOpen {
            sendEncryptedWearPacket(MiWearProtobuf.buildLaunchApp(ref: ref), label: "LaunchApp(20/4)")
            _ = try? await packetWaiter.wait(
                timeoutSeconds: 2.0,
                description: "AppStatusRequest (20/6)",
                matching: { pkt in
                    pkt.type == MiWearProtobuf.CommandType.thirdPartyApp && pkt.subtype == 6
                }
            )
            sendEncryptedWearPacket(MiWearProtobuf.buildPhoneAppStatus(ref: ref, status: 1), label: "PhoneAppStatus(1)")
            interconnectOpen = true
            try? await Task.sleep(nanoseconds: 350_000_000)
        }
        return ref
    }

    @discardableResult
    func sendInterconnectJSON(
        _ object: [String: Any],
        expectingCmd: String? = nil,
        timeoutSeconds: Double = 3.0
    ) async throws -> [String: Any]? {
        guard isMiWearAuthenticated else { throw MiWearProtocolError.notConnected }
        let ref = targetAppRef ?? RpkRef(packageName: AppConstants.rpkPackageName, fingerprint: Data())
        let payload = try JSONSerialization.data(withJSONObject: object, options: [])
        let pkt = MiWearProtobuf.buildSendInterconnectMessage(ref: ref, payload: payload)

        if let expected = expectingCmd {
            sendEncryptedWearPacket(pkt, label: "IC:\(object["cmd"] ?? "")", logVerbose: true)
            return try await waitForInterconnectJSON(timeoutSeconds: timeoutSeconds) { json in
                (json["cmd"] as? String) == expected
            }
        } else {
            sendEncryptedWearPacket(pkt, label: "IC:\(object["cmd"] ?? "")", logVerbose: false)
            return nil
        }
    }

    private func waitForInterconnectJSON(
        timeoutSeconds: Double,
        matching predicate: @escaping ([String: Any]) -> Bool
    ) async throws -> [String: Any] {
        let waitID = UUID()
        return try await withCheckedThrowingContinuation { cont in
            let timeoutTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                self?.expireInterconnectWaiter(id: waitID)
            }
            interconnectWaiters.append(PendingInterconnectWaiter(
                id: waitID,
                predicate: predicate,
                continuation: cont,
                timeoutTask: timeoutTask
            ))
        }
    }

    private func expireInterconnectWaiter(id: UUID) {
        guard let idx = interconnectWaiters.firstIndex(where: { $0.id == id }) else { return }
        let expired = interconnectWaiters.remove(at: idx)
        expired.continuation.resume(throwing: MiWearProtocolError.timeout("QuickApp chưa phản hồi kịp trên kênh Interconnect."))
    }

    private func cancelAllInterconnectWaiters(error: Error) {
        let active = interconnectWaiters
        interconnectWaiters.removeAll()
        for w in active {
            w.timeoutTask?.cancel()
            w.continuation.resume(throwing: error)
        }
    }

    // MARK: - Low-Level TX Helpers (BLE V1 + BLE V2)

    func sendPlainWearPacket(_ protobuf: Data, label: String = "PlainPB") {
        let frame: Data
        if transportMode == .velaV2L1 {
            frame = txCodec.encodeDataFrame(channel: .protobuf, opcode: .plain, payload: protobuf)
        } else {
            frame = MiWearFrameCodec.encodeBLEV1Frame(encrypted: false, payload: protobuf)
        }
        writeRawFrame(frame, label: label, logVerbose: true)
    }

    func sendEncryptedWearPacket(_ wearPacket: Data, label: String = "EncPB", logVerbose: Bool = true) {
        let mode = activeCipherMode ?? ((transportMode == .bleV1Packet) ? .ccmCounter0 : .velaV5CTR)
        sendWearPacket(wearPacket, mode: mode, label: label, logVerbose: logVerbose)
    }

    private func sendWearPacket(
        _ wearPacket: Data,
        mode: MiWearPostAuthCipherMode,
        label: String,
        logVerbose: Bool = true
    ) {
        guard let keys = sessionKeys else {
            appendPacketLog(direction: .info, charUUID: "CRYPTO", hex: "", note: "Chưa có session key để gửi gói mã hóa.")
            return
        }

        let frameSeq = txCodec.peekNextSequence
        let payload = MiWearCrypto.encryptPostAuth(
            wearPacket,
            keys: keys,
            mode: mode,
            counter: txCounter,
            frameSequence: frameSeq
        )
        let isEncrypted = mode.isEncrypted
        if isEncrypted && mode != .ccmCounter0 && mode != .velaV5CTR {
            txCounter &+= 1
        }

        let frame: Data
        if transportMode == .velaV2L1 {
            frame = txCodec.encodeDataFrame(channel: .protobuf, opcode: isEncrypted ? .encrypted : .plain, payload: payload)
        } else {
            frame = MiWearFrameCodec.encodeBLEV1Frame(encrypted: isEncrypted, payload: payload)
        }
        writeRawFrame(frame, label: label, logVerbose: logVerbose)
    }

    private func writeRawFrame(_ frame: Data, label: String, logVerbose: Bool = true) {
        guard let peripheral = activePeripheral, let writeChar = activeWriteCharacteristic else { return }
        let writeType: CBCharacteristicWriteType = writeChar.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        let mtu = max(20, peripheral.maximumWriteValueLength(for: writeType))
        let slices = MiWearFrameCodec.fragmentForMTU(frame, mtu: mtu)

        if logVerbose {
            appendPacketLog(
                direction: .tx,
                charUUID: normalizedUUIDKey(writeChar.uuid.uuidString),
                hex: AuthKeyExtractor.dataToHexString(frame.prefix(40), spaced: true),
                note: "\(label) (\(frame.count)B, mtu=\(mtu))"
            )
        }

        for slice in slices {
            peripheral.writeValue(slice, for: writeChar, type: writeType)
        }
    }

    func sendEncryptedPing() {
        var wearPacket = ProtobufWireCodec.encodeVarintField(fieldNumber: 1, value: 1)
        wearPacket.append(ProtobufWireCodec.encodeVarintField(fieldNumber: 2, value: 1))
        sendEncryptedWearPacket(wearPacket, label: "Ping(1/1)")
    }

    // MARK: - RX Frame Decoding & Dispatch (BLE V1 + BLE V2)

    private func handleIncomingRawBytes(_ data: Data, on characteristic: CBCharacteristic) {
        let charKey = normalizedUUIDKey(characteristic.uuid.uuidString)

        // Check for V2 L1 magic [0xA5, 0xA5]
        if transportMode == .velaV2L1 || (data.count >= 8 && data[0] == 0xA5 && data[1] == 0xA5) {
            if transportMode != .velaV2L1 {
                transportMode = .velaV2L1
            }
            let codec = rxCodecs[charKey] ?? {
                let c = MiWearFrameCodec()
                rxCodecs[charKey] = c
                return c
            }()
            let frames = codec.appendReceivedBytes(data)
            for frame in frames {
                handleV2L1Frame(frame, charKey: charKey)
            }
            return
        }

        // BLE V1 packet (00 00 02 02 Plain / 00 00 02 01 Encrypted)
        if data.count > 4 && data[0] == 0x00 && data[1] == 0x00 && data[2] == 0x02 {
            let encFlag = data[3]
            let body = Data(data.dropFirst(4))
            if encFlag == 0x02 {
                if let pkt = MiWearProtobuf.parsePacket(body) {
                    appendPacketLog(
                        direction: .rx,
                        charUUID: charKey,
                        hex: AuthKeyExtractor.dataToHexString(data.prefix(32), spaced: true),
                        note: "RX Plain \(MiWearInstallSupport.describe(pkt))"
                    )
                    handleParsedMiWearPacket(pkt)
                }
            } else if encFlag == 0x01 {
                if let pkt = decodeEncryptedPayload(body, frameSequence: 0) {
                    appendPacketLog(
                        direction: .rx,
                        charUUID: charKey,
                        hex: AuthKeyExtractor.dataToHexString(data.prefix(24), spaced: true),
                        note: "RX Decrypted \(MiWearInstallSupport.describe(pkt))"
                    )
                    handleParsedMiWearPacket(pkt)
                } else {
                    appendPacketLog(
                        direction: .rx,
                        charUUID: charKey,
                        hex: AuthKeyExtractor.dataToHexString(data.prefix(24), spaced: true),
                        note: "RX Encrypted (\(body.count)B) [chưa giải mã]"
                    )
                }
            }
            return
        }

        let protoSummary = ProtobufWireCodec.inspectFields(in: data).joined(separator: " | ")
        appendPacketLog(
            direction: .rx,
            charUUID: charKey,
            hex: AuthKeyExtractor.dataToHexString(data.prefix(32), spaced: true),
            note: protoSummary.isEmpty ? "RX \(data.count)B" : "RX \(data.count)B • \(protoSummary)"
        )
    }

    private func handleV2L1Frame(_ frame: MiWearFrame, charKey: String) {
        switch frame.type {
        case .ack:
            return
        case .sessionConfig:
            handshakeGate.markSessionConfigReceived()
            writeRawFrame(MiWearFrameCodec.encodeAck(sequence: frame.sequence), label: "ACK-SessionConfig", logVerbose: false)
            appendPacketLog(direction: .rx, charUUID: charKey, hex: AuthKeyExtractor.dataToHexString(frame.body, spaced: true), note: "RX SessionConfig")
        case .data:
            writeRawFrame(MiWearFrameCodec.encodeAck(sequence: frame.sequence), label: "ACK(\(frame.sequence))", logVerbose: false)
            guard frame.l2Channel == .protobuf else { return }
            let payload = frame.l2Payload
            if frame.l2Opcode == .plain, let pkt = MiWearProtobuf.parsePacket(payload) {
                appendPacketLog(direction: .rx, charUUID: charKey, hex: AuthKeyExtractor.dataToHexString(payload.prefix(24), spaced: true), note: "RX Plain \(MiWearInstallSupport.describe(pkt))")
                handleParsedMiWearPacket(pkt)
            } else if frame.l2Opcode == .encrypted, let pkt = decodeEncryptedPayload(payload, frameSequence: frame.sequence) {
                appendPacketLog(direction: .rx, charUUID: charKey, hex: AuthKeyExtractor.dataToHexString(payload.prefix(24), spaced: true), note: "RX Decrypted \(MiWearInstallSupport.describe(pkt))")
                handleParsedMiWearPacket(pkt)
            }
        }
    }

    private func decodeEncryptedPayload(_ payload: Data, frameSequence: UInt8) -> MiWearParsedPacket? {
        guard let keys = sessionKeys else { return nil }

        let tryModes: [MiWearPostAuthCipherMode] = [
            activeCipherMode ?? .ccmCounter0,
            .ccmCounter0,
            .velaV5CTR,
            .ccmSequenceLE,
            .ccmCounter1,
            .miWearCTRNonceBE,
            .miWearCTRNonceLE
        ]

        var visited = Set<String>()
        for mode in tryModes where mode.isEncrypted && visited.insert(mode.rawValue).inserted {
            let counters: [UInt32] = (mode == .ccmSequenceLE)
                ? [UInt32(frameSequence)]
                : [0, rxCounter, rxCounter &+ 1, 1]

            for ctr in counters {
                if let pt = MiWearCrypto.decryptPostAuth(payload, keys: keys, mode: mode, counter: ctr, frameSequence: frameSequence),
                   let pkt = MiWearProtobuf.parsePacket(pt),
                   pkt.fields.allSatisfy({ $0.number > 0 && $0.number <= 120 }) {
                    if mode == .ccmCounter0 || mode == .velaV5CTR {
                        // lock confirmed mode
                        if activeCipherMode == nil { activeCipherMode = mode }
                    }
                    rxCounter = ctr &+ 1
                    return pkt
                }
            }
        }
        return nil
    }

    private func handleParsedMiWearPacket(_ packet: MiWearParsedPacket) {
        if packet.type == MiWearProtobuf.CommandType.thirdPartyApp && packet.subtype == 2,
           let res = MiWearProtobuf.parseInstallResult(packet) {
            lastRPKInstallResult = res
            appendPacketLog(direction: .info, charUUID: "RPK", hex: "", note: "InstallResult (20/2): pkg=\(res.packageName), status=\(res.status)")
        }

        if packet.type == MiWearProtobuf.CommandType.thirdPartyApp && packet.subtype == 6,
           let ref = MiWearProtobuf.parseAppStatusRequest(packet) {
            if ref.packageName == AppConstants.rpkPackageName {
                targetAppRef = ref
                interconnectOpen = true
                sendEncryptedWearPacket(MiWearProtobuf.buildPhoneAppStatus(ref: ref, status: 1), label: "Auto-PhoneAppStatus(1)")
            }
            rpkManager?.handleDecryptedWearPacket(type: UInt64(packet.type), subtype: UInt64(packet.subtype), rpkId: ref.packageName, rpkSha: ref.fingerprint)
        }

        if packet.type == MiWearProtobuf.CommandType.thirdPartyApp && packet.subtype == 0 {
            let apps = MiWearProtobuf.parseAppList(packet)
            if !apps.isEmpty {
                self.installedApps = apps
                for app in apps {
                    rpkManager?.registerInstalledApp(id: app.packageName, sha: app.fingerprint)
                    if app.packageName == AppConstants.rpkPackageName {
                        self.targetAppRef = app.ref
                    }
                }
            }
        }

        if packet.type == MiWearProtobuf.CommandType.thirdPartyApp && packet.subtype == 9,
           let (ref, payload) = MiWearProtobuf.parseInterconnectMessage(packet) {
            if ref.packageName == AppConstants.rpkPackageName {
                targetAppRef = ref
                interconnectOpen = true
            }
            let textPreview = String(data: payload, encoding: .utf8) ?? AuthKeyExtractor.dataToHexString(payload.prefix(24))
            appendPacketLog(direction: .info, charUUID: "IC", hex: "", note: "RX Interconnect [\(ref.packageName)]: \(textPreview)")
            rpkManager?.handleIncomingInterconnectPayload(payload, fromPackage: ref.packageName)

            if let json = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
               let idx = interconnectWaiters.firstIndex(where: { $0.predicate(json) }) {
                let waiter = interconnectWaiters.remove(at: idx)
                waiter.timeoutTask?.cancel()
                waiter.continuation.resume(returning: json)
                return
            }
        }

        _ = packetWaiter.deliver(packet)
    }

    func clearPacketLogs() {
        packetLogs.removeAll()
    }

    func formattedPacketLogDump() -> String {
        let formatter = ISO8601DateFormatter()
        var lines: [String] = [
            "Device: \(connectedDeviceName ?? "N/A")",
            "Transport: \(transportMode.rawValue)",
            "Auth: \(isMiWearAuthenticated)",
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
        resetMiWearSessionState()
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
            if lhs.isMiBandCandidate != rhs.isMiBandCandidate { return lhs.isMiBandCandidate }
            if lhs.isSystemConnected != rhs.isSystemConnected { return lhs.isSystemConnected }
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

    private func resolveXiaomiTransportEndpoints() {
        let v2Notify = characteristicsByUUID[Self.xiaomiV2NotifyUUIDString]
        let v2Write = characteristicsByUUID[Self.xiaomiV2WriteUUIDString]

        if let n2 = v2Notify, let w2 = v2Write {
            transportMode = .velaV2L1
            activeWriteCharacteristic = w2
            var notifies = [n2]
            if w2.uuid != n2.uuid && (w2.properties.contains(.notify) || w2.properties.contains(.indicate)) {
                notifies.append(w2)
            }
            activeNotifyCharacteristics = notifies
            subscribeToTransportNotifies(notifies)
            return
        }

        let v1Notify = characteristicsByUUID[Self.xiaomiNotifyUUIDString]
        let v1Write = characteristicsByUUID[Self.xiaomiWriteUUIDString]
        if let n1 = v1Notify, let w1 = v1Write {
            transportMode = .bleV1Packet
            activeWriteCharacteristic = w1
            activeNotifyCharacteristics = [n1]
            subscribeToTransportNotifies([n1])
        }
    }

    private func subscribeToTransportNotifies(_ chars: [CBCharacteristic]) {
        guard let peripheral = activePeripheral else { return }
        let ids = chars.map { $0.uuid.uuidString }
        handshakeGate.expectNotifications(ids: ids)
        for c in chars {
            rxCodecs[normalizedUUIDKey(c.uuid.uuidString)] = MiWearFrameCodec()
            if c.isNotifying {
                handshakeGate.markNotificationReady(id: c.uuid.uuidString)
            } else {
                peripheral.setNotifyValue(true, for: c)
            }
        }
        appendPacketLog(direction: .info, charUUID: "GATT", hex: "", note: "Transport: \(transportMode.rawValue) • Notify=\(ids.joined(separator: ", "))")

        // Auto-authenticate if valid AuthKey is already configured
        if !isMiWearAuthenticated && MiBandAuthHelper.parseAuthKeyData(xiaomiAuthKeyHex) != nil && authTask == nil {
            Task { [weak self] in
                try? await self?.handshakeGate.waitForAllNotifications(timeoutSeconds: 4.0)
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard let self, !self.isMiWearAuthenticated else { return }
                self.startMiWearAuthentication()
            }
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
            || normalizedUUID.hasPrefix("00000053")
            || normalizedUUID.hasPrefix("00000054")
            || normalizedUUID.hasPrefix("0000005E")
            || normalizedUUID.hasPrefix("0000005F")
            || normalizedUUID.hasPrefix("0000FD7E")
            || normalizedUUID.hasPrefix("0000FEE0")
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
        if packetLogs.count > 150 {
            packetLogs.removeLast(packetLogs.count - 150)
        }
    }

    private func isLikelyMiBand(name: String) -> Bool {
        let lower = name.lowercased()
        return lower.contains("xiaomi")
            || lower.contains("mi band")
            || lower.contains("smart band")
            || lower.contains("band 8")
            || lower.contains("band 9")
            || lower.contains("band 10")
            || lower.contains("band 11")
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
                ? "Không thấy thiết bị BLE đang quảng bá. Nếu Mi Band đã nối trong Mi Fitness, ANCS vẫn hoạt động bình thường."
                : "Đã quét xong \(discoveredDevices.count) thiết bị. Chọn vòng đeo để kết nối."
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

enum MiBandAuthHelper {
    static func parseAuthKeyData(_ input: String) -> Data? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if let hex = MiWearCrypto.dataFromHex(trimmed), hex.count == 16 {
            return hex
        }
        if let b64 = Data(base64Encoded: trimmed, options: .ignoreUnknownCharacters), b64.count == 16 {
            return b64
        }
        return nil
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
            self.lastEventMessage = "Đã kết nối GATT với \(name). Đang quét Services..."
            self.appendPacketLog(direction: .info, charUUID: "GATT", hex: "", note: "Đã kết nối \(name). discoverServices(nil)...")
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
                self.lastEventMessage = "Mi Fitness đang giữ kết nối độc quyền (\(msg)). ANCS vẫn hoạt động."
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
            self.resetMiWearSessionState()
            self.rpkManager?.onDisconnect()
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
        }

        for service in services {
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let error {
            Task { @MainActor in
                self.appendPacketLog(direction: .info, charUUID: service.uuid.uuidString, hex: "", note: "discoverCharacteristics error: \(error.localizedDescription)")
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
                }
            }

            if service.uuid == self.xiaomiVendorServiceUUID {
                self.resolveXiaomiTransportEndpoints()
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
                if characteristic.isNotifying {
                    self.handshakeGate.markNotificationReady(id: characteristic.uuid.uuidString)
                }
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
        if let error {
            Task { @MainActor in
                let fullUUID = self.normalizedUUIDKey(characteristic.uuid.uuidString)
                self.appendPacketLog(direction: .info, charUUID: fullUUID, hex: "", note: "Write thất bại: \(error.localizedDescription)")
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

            self.handleIncomingRawBytes(data, on: characteristic)
        }
    }
}
