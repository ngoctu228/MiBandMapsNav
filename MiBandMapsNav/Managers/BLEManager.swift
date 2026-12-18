import Foundation
import CoreBluetooth
import Combine
import CryptoKit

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
    @Published private(set) var isMiWearAuthenticated: Bool = false
    @Published private(set) var isProbingSystemCommands: Bool = false
    @Published private(set) var isRunningMatrixProbe: Bool = false

    enum NonceLayout: String, CaseIterable {
        case offset8LE = "off8_LE"
        case offset8BE = "off8_BE"
        case offset4LE = "off4_LE"
        case offset4BE = "off4_BE"
        case fixedZero = "fixed_0"
    }
    let rpkManager = XiaomiRpkManager()
    @Published private(set) var selectedRpkFileName: String?
    @Published private(set) var selectedRpkFileSize: Int = 0
    @Published private(set) var selectedRpkSha256Hex: String?
    @Published private(set) var selectedRpkData: Data?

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
        self.rpkManager.attach(bleManager: self)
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
        txCounter = 0
        rxCounter = 0
        isMiWearAuthenticated = false
        rpkManager.onDisconnect()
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

    private var pendingPhoneNonce: Data?
    private var derivedEncryptionKey: Data?
    private var derivedDecryptionKey: Data?
    private var derivedEncryptionNoncePrefix: Data?
    private var derivedDecryptionNoncePrefix: Data?
    private var txCounter: UInt32 = 0
    private var rxCounter: UInt32 = 0

    private func makeCCMNonce(prefix: Data, counter: UInt32, layout: NonceLayout = .offset8LE) -> Data {
        var nonce = Data()
        nonce.append(prefix) // 4 bytes
        switch layout {
        case .offset8LE:
            nonce.append(contentsOf: [0x00, 0x00, 0x00, 0x00])
            var v = counter.littleEndian
            withUnsafeBytes(of: &v) { nonce.append(contentsOf: $0) }
        case .offset8BE:
            nonce.append(contentsOf: [0x00, 0x00, 0x00, 0x00])
            var v = counter.bigEndian
            withUnsafeBytes(of: &v) { nonce.append(contentsOf: $0) }
        case .offset4LE:
            var v = counter.littleEndian
            withUnsafeBytes(of: &v) { nonce.append(contentsOf: $0) }
            nonce.append(contentsOf: [0x00, 0x00, 0x00, 0x00])
        case .offset4BE:
            var v = counter.bigEndian
            withUnsafeBytes(of: &v) { nonce.append(contentsOf: $0) }
            nonce.append(contentsOf: [0x00, 0x00, 0x00, 0x00])
        case .fixedZero:
            nonce.append(contentsOf: [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        }
        return nonce // Total 12 bytes
    }

    func sendEncryptedWearPacket(_ wearPacket: Data) {
        guard let writeChar = characteristicsByUUID[Self.xiaomiWriteUUIDString],
              let encKey = derivedEncryptionKey,
              let noncePrefix = derivedEncryptionNoncePrefix else {
            appendPacketLog(direction: .info, charUUID: "CRYPTO", hex: "", note: "Chưa có session key để gửi gói mã hóa.")
            return
        }

        // Increment txCounter sequentially to avoid replay protection dropping subsequent 00 00 02 01 packets
        let currentSeq = txCounter
        txCounter &+= 1
        let nonce = makeCCMNonce(prefix: noncePrefix, counter: currentSeq)
        guard let (ciphertext, tag) = XiaomiVelaCrypto.aes128CCMEncrypt(
            key: encKey,
            nonce: nonce,
            plaintext: wearPacket,
            tagLength: 4
        ) else {
            appendPacketLog(direction: .info, charUUID: "CRYPTO", hex: "", note: "Mã hóa AES-CCM thất bại.")
            return
        }

        // Header 00 00 02 01 + ciphertext + tag(4B)
        var frame = Data([0x00, 0x00, 0x02, 0x01])
        frame.append(ciphertext)
        frame.append(tag)
        let writeType: CBCharacteristicWriteType = writeChar.properties.contains(.write) ? .withResponse : .withoutResponse
        activePeripheral?.writeValue(frame, for: writeChar, type: writeType)
        appendPacketLog(
            direction: .tx,
            charUUID: Self.xiaomiWriteUUIDString,
            hex: AuthKeyExtractor.dataToHexString(frame, spaced: true),
            note: "TX Encrypted #\(currentSeq) (\(frame.count)B)"
        )
    }

    /// Sends Xiaomi Wear `{type=1, id=26}` AppVerify frame (`00 00 02 02 ...`) to `00000052`
    /// and logs any `DeviceVerify` response on `00000051`.
    func sendXiaomiEndpointProbe() {
        let normalizedKey = AuthKeyExtractor.normalizeHexKey(xiaomiAuthKeyHex)
        guard let keyData = AuthKeyExtractor.hexStringToData(normalizedKey), keyData.count == 16 else {
            appendPacketLog(direction: .info, charUUID: "CRYPTO", hex: "", note: "Auth Key chưa hợp lệ (cần đúng 32 ký tự hex = 16 bytes).")
            return
        }

        isMiWearAuthenticated = false

        let phoneNonce = XiaomiVelaCrypto.randomBytes(count: 16)
        self.pendingPhoneNonce = phoneNonce
        self.txCounter = 0
        self.rxCounter = 0

        if let writeChar = characteristicsByUUID[Self.xiaomiWriteUUIDString] {
            // Wire format observed on Xiaomi Smart Band 8 Pro E254:
            // Header: 00 00 02 02 (unencrypted auth packet)
            // WearPacket: #1(type)=1 (Account), #2(id)=26 (AppVerify), #3(payload)={ #30(appVerify)={ #1(phoneNonce)=16B } }
            let appVerifyMsg = ProtobufWireCodec.encodeBytesField(fieldNumber: 1, bytes: phoneNonce)
            let accountMsg = ProtobufWireCodec.encodeBytesField(fieldNumber: 30, bytes: appVerifyMsg)

            var wearPacket = ProtobufWireCodec.encodeVarintField(fieldNumber: 1, value: 1)
            wearPacket.append(ProtobufWireCodec.encodeVarintField(fieldNumber: 2, value: 26))
            wearPacket.append(ProtobufWireCodec.encodeBytesField(fieldNumber: 3, bytes: accountMsg))

            var frame = Data([0x00, 0x00, 0x02, 0x02])
            frame.append(wearPacket)

            let writeType: CBCharacteristicWriteType = writeChar.properties.contains(.write) ? .withResponse : .withoutResponse
            activePeripheral?.writeValue(frame, for: writeChar, type: writeType)
            appendPacketLog(
                direction: .tx,
                charUUID: Self.xiaomiWriteUUIDString,
                hex: AuthKeyExtractor.dataToHexString(frame, spaced: true),
                note: "Gửi AppVerify {1, 26} (\(frame.count)B) với phoneNonce=\(AuthKeyExtractor.dataToHexString(phoneNonce))"
            )
        } else {
            appendPacketLog(
                direction: .info,
                charUUID: "GATT",
                hex: "",
                note: "Chưa thấy endpoint 00000052. Hãy bấm \"Quét toàn bộ GATT\" trước."
            )
        }
    }

    private func inspectIncomingXiaomiFrame(_ data: Data) -> (note: String?, postAction: (() -> Void)?) {
        guard data.count > 6, data[0] == 0x00, data[1] == 0x00, data[2] == 0x02 else {
            return (nil, nil)
        }
        let encFlag = data[3]
        let body = Data(data.dropFirst(4))

        if encFlag == 0x02 {
            let fields = ProtobufWireCodec.inspectFields(in: body).joined(separator: " | ")
            // Detect DeviceVerify response: `08 01 10 1a 1a ... fa 01 ... 0a 10 <watchNonce> 12 20 <watchHmac>`
            if let (watchNonce, watchHmac) = extractDeviceVerifyPayload(from: body) {
                let note = "Auth DeviceVerify {00 00 02 02} • watchNonce=\(AuthKeyExtractor.dataToHexString(watchNonce)) • \(fields)"
                return (note, { [weak self] in
                    self?.deriveMiWearSessionKeysIfReady(watchNonce: watchNonce, watchHmac: watchHmac)
                })
            }
            // 1. Check Account ERROR FIRST so `08 01 10 1b 1a 02 18 07` is NEVER mislabeled as OK!
            if body.count >= 8 && body[0] == 0x08 && body[1] == 0x01 && body[2] == 0x10 && body[4] == 0x1A && body[5] == 0x02 && body[6] == 0x18 {
                let errCode = body[7]
                return ("Account ERROR (id=\(body[3]), code=\(errCode)) {00 00 02 02} • \(fields) [KHÔNG gửi Ping]", nil)
            }
            // 2. Real AuthConfirm response: WearPacket #1=1, #2=27 with non-error payload (e.g. #33 / 8a 02)
            if body.count >= 4 && body[0] == 0x08 && body[1] == 0x01 && body[2] == 0x10 && body[3] == 0x1B {
                isMiWearAuthenticated = true
                let note = "AuthConfirm REPLY OK {00 00 02 02} • \(fields) [v10: Sẵn sàng chạy Matrix Probe]"
                return (note, nil)
            }
            return ("Auth/Plain {00 00 02 02} • \(fields)", nil)
        } else if encFlag == 0x01 {
            if let decKey = derivedDecryptionKey,
               let noncePrefix = derivedDecryptionNoncePrefix,
               body.count > 4 {
                let ciphertext = Data(body.dropLast(4))
                let tag = Data(body.suffix(4))
                // Try all nonce layouts with counter=0, rxCounter, and rxCounter+1
                let candidateCounters: [UInt32] = Array(Set([0, rxCounter, rxCounter &+ 1])).sorted()
                for layout in NonceLayout.allCases {
                    for candidateCounter in candidateCounters {
                        let candidateNonce = makeCCMNonce(prefix: noncePrefix, counter: candidateCounter, layout: layout)
                        if let plaintext = XiaomiVelaCrypto.aes128CCMDecrypt(
                            key: decKey,
                            nonce: candidateNonce,
                            ciphertext: ciphertext,
                            tag: tag
                        ) {
                            rxCounter = candidateCounter &+ 1
                            let fields = ProtobufWireCodec.inspectFields(in: plaintext).joined(separator: " | ")
                            return ("Decrypted Frame [\(layout.rawValue)#\(candidateCounter)] {00 00 02 01} • \(fields)", { [weak self] in
                                self?.forwardDecryptedPacketToRpkManager(plaintext)
                            })
                        }
                    }
                }
            }
            return ("Encrypted Frame {00 00 02 01} (\(body.count)B) [chưa giải mã được]", nil)
        }
        return (nil, nil)
    }

    private func forwardDecryptedPacketToRpkManager(_ plaintext: Data) {
        let top = parseMinimalProtobuf(plaintext)
        guard let type = top.varints[1], let subtype = top.varints[2] else {
            return
        }
        guard type == XiaomiRpkManager.rpkCommandType else {
            return
        }

        // Extract optional RpkInfoList id/sha from field #3 or #20 if present
        var rpkId: String?
        var rpkSha: Data?
        let containerData = top.bytes[XiaomiRpkManager.ProtoFields.wearPacketRpkPayload]
            ?? top.bytes[XiaomiRpkManager.ProtoFields.wearPacketGenericPayload]
        if let containerData {
            let rpkMsg = parseMinimalProtobuf(containerData)
            let infoData = rpkMsg.bytes[XiaomiRpkManager.ProtoFields.rpkDelField] ?? containerData
            let infoMsg = parseMinimalProtobuf(infoData)
            if let idBytes = infoMsg.bytes[XiaomiRpkManager.ProtoFields.rpkInfoId],
               let decodedId = String(data: idBytes, encoding: .utf8) {
                rpkId = decodedId
            }
            if let shaBytes = infoMsg.bytes[XiaomiRpkManager.ProtoFields.rpkInfoSha] {
                rpkSha = shaBytes
            }
        }

        appendPacketLog(
            direction: .info,
            charUUID: "RPK",
            hex: AuthKeyExtractor.dataToHexString(plaintext, spaced: true),
            note: "RX RPK (\(type)/\(subtype)) id=\(rpkId ?? "-") sha=\(rpkSha.map { "\($0.count)B" } ?? "-")"
        )
        rpkManager.handleDecryptedWearPacket(type: type, subtype: subtype, rpkId: rpkId, rpkSha: rpkSha)
    }

    private func parseMinimalProtobuf(_ data: Data) -> (varints: [Int: UInt64], bytes: [Int: Data]) {
        var varints: [Int: UInt64] = [:]
        var bytes: [Int: Data] = [:]
        let raw = [UInt8](data)
        var i = 0

        func readVarint() -> UInt64? {
            var result: UInt64 = 0
            var shift: UInt64 = 0
            while i < raw.count && shift <= 63 {
                let b = raw[i]
                i += 1
                result |= UInt64(b & 0x7F) << shift
                if (b & 0x80) == 0 {
                    return result
                }
                shift += 7
            }
            return nil
        }

        while i < raw.count {
            guard let tag = readVarint() else { break }
            let fieldNumber = Int(tag >> 3)
            let wireType = Int(tag & 0x07)
            if fieldNumber == 0 { break }

            switch wireType {
            case 0: // varint
                guard let value = readVarint() else { return (varints, bytes) }
                varints[fieldNumber] = value
            case 1: // 64-bit
                guard i + 8 <= raw.count else { return (varints, bytes) }
                i += 8
            case 2: // length-delimited
                guard let len = readVarint() else { return (varints, bytes) }
                let count = Int(len)
                guard count >= 0, i + count <= raw.count else { return (varints, bytes) }
                bytes[fieldNumber] = Data(raw[i..<(i + count)])
                i += count
            case 5: // 32-bit
                guard i + 4 <= raw.count else { return (varints, bytes) }
                i += 4
            default:
                return (varints, bytes)
            }
        }
        return (varints, bytes)
    }

    private func extractDeviceVerifyPayload(from body: Data) -> (watchNonce: Data, watchHmac: Data?)? {
        guard body.count >= 20,
              let faRange = body.range(of: Data([0xFA, 0x01])),
              let nonceMarker = body.range(of: Data([0x0A, 0x10]), options: [], in: faRange.upperBound..<body.endIndex),
              nonceMarker.upperBound + 16 <= body.endIndex else {
            return nil
        }
        let watchNonce = Data(body[nonceMarker.upperBound..<(nonceMarker.upperBound + 16)])
        var watchHmac: Data?
        if let hmacMarker = body.range(of: Data([0x12, 0x20]), options: [], in: nonceMarker.upperBound..<body.endIndex),
           hmacMarker.upperBound + 32 <= body.endIndex {
            watchHmac = Data(body[hmacMarker.upperBound..<(hmacMarker.upperBound + 32)])
        }
        return (watchNonce, watchHmac)
    }

    private func deriveMiWearSessionKeysIfReady(watchNonce: Data, watchHmac: Data?) {
        guard let phoneNonce = pendingPhoneNonce,
              let authKey = AuthKeyExtractor.hexStringToData(xiaomiAuthKeyHex),
              authKey.count == 16 else {
            return
        }
        var salt = Data()
        salt.append(phoneNonce)
        salt.append(watchNonce)

        let info = Data("miwear-auth".utf8)
        let okm = XiaomiVelaCrypto.hkdfSHA256(ikm: authKey, salt: salt, info: info, outputByteCount: 64)
        let decKey = Data(okm[0..<16])
        let encKey = Data(okm[16..<32])
        derivedDecryptionKey = decKey
        derivedEncryptionKey = encKey
        derivedDecryptionNoncePrefix = Data(okm[32..<36])
        derivedEncryptionNoncePrefix = Data(okm[36..<40])
        txCounter = 0
        rxCounter = 0

        appendPacketLog(
            direction: .info,
            charUUID: "HKDF",
            hex: AuthKeyExtractor.dataToHexString(okm.prefix(40), spaced: true),
            note: "Derived miwear-auth keys OK! encKey=\(AuthKeyExtractor.dataToHexString(encKey)) decKey=\(AuthKeyExtractor.dataToHexString(decKey))"
        )

        // Confirmed on Xiaomi Smart Band 8 Pro E254:
        // watchHmac = HMAC-SHA256(key: decKey, data: watchNonce + phoneNonce)
        // phoneHmac = HMAC-SHA256(key: encKey, data: phoneNonce + watchNonce)
        if let watchHmac {
            let expectedWatchHmac = XiaomiVelaCrypto.hmacSHA256(key: decKey, data: watchNonce + phoneNonce)
            let isMatch = (expectedWatchHmac == watchHmac)
            appendPacketLog(
                direction: .info,
                charUUID: "HMAC",
                hex: AuthKeyExtractor.dataToHexString(watchHmac, spaced: true),
                note: "watchHmac check (decKey, watchNonce+phoneNonce): \(isMatch ? "OK" : "MISMATCH")"
            )
            guard isMatch else { return }
        }

        // Confirmed AuthConfirm formula on Xiaomi Smart Band 8 Pro E254:
        // Header: 00 00 02 02 (PLAIN)
        // WearPacket: #1=1 (Account), #2=27 (AuthConfirm), #3={ #32={ #1=phoneHmac, #2=encryptedDeviceInfo } }
        // #1 (32B): HMAC-SHA256(key: encKey, data: phoneNonce + watchNonce)
        // #2 (6B):  AES-128-CCM(key: encKey, nonce: encNoncePrefix + 0x00*8, plaintext: {#1=2}, tagLength: 4)
        let phoneHmac = XiaomiVelaCrypto.hmacSHA256(key: encKey, data: phoneNonce + watchNonce)
        let encPrefix = Data(okm[36..<40])
        let deviceInfoPlain = ProtobufWireCodec.encodeVarintField(fieldNumber: 1, value: 2) // iOS
        let ccmNonce = makeCCMNonce(prefix: encPrefix, counter: 0)

        guard let (ct, tag) = XiaomiVelaCrypto.aes128CCMEncrypt(
            key: encKey,
            nonce: ccmNonce,
            plaintext: deviceInfoPlain,
            tagLength: 4
        ) else {
            appendPacketLog(direction: .info, charUUID: "CRYPTO", hex: "", note: "Mã hóa encryptedDeviceInfo (AES-128-CCM) thất bại.")
            return
        }
        var encryptedDeviceInfo = Data()
        encryptedDeviceInfo.append(ct)
        encryptedDeviceInfo.append(tag)

        var confirmMsg = Data()
        confirmMsg.append(ProtobufWireCodec.encodeBytesField(fieldNumber: 1, bytes: phoneHmac))
        confirmMsg.append(ProtobufWireCodec.encodeBytesField(fieldNumber: 2, bytes: encryptedDeviceInfo))
        let accountMsg = ProtobufWireCodec.encodeBytesField(fieldNumber: 32, bytes: confirmMsg)

        var wearPacket = ProtobufWireCodec.encodeVarintField(fieldNumber: 1, value: 1)
        wearPacket.append(ProtobufWireCodec.encodeVarintField(fieldNumber: 2, value: 27))
        wearPacket.append(ProtobufWireCodec.encodeBytesField(fieldNumber: 3, bytes: accountMsg))

        guard let writeChar = characteristicsByUUID[Self.xiaomiWriteUUIDString] else {
            appendPacketLog(direction: .info, charUUID: "GATT", hex: "", note: "Không tìm thấy 00000052 để gửi AuthConfirm.")
            return
        }

        var frame = Data([0x00, 0x00, 0x02, 0x02])
        frame.append(wearPacket)

        let writeType: CBCharacteristicWriteType = writeChar.properties.contains(.write) ? .withResponse : .withoutResponse
        activePeripheral?.writeValue(frame, for: writeChar, type: writeType)
        appendPacketLog(
            direction: .tx,
            charUUID: Self.xiaomiWriteUUIDString,
            hex: AuthKeyExtractor.dataToHexString(frame, spaced: true),
            note: "Gửi AuthConfirm {1, 27} chuẩn (\(frame.count)B) • phoneHmac=\(AuthKeyExtractor.dataToHexString(phoneHmac))"
        )
    }

    /// Sends Step 2 `AuthConfirm` to `00000052` (supports both plain `00 00 02 02` and encrypted `00 00 02 01`).
    func sendAuthConfirm(
        phoneHmac: Data,
        packetID: UInt64 = 27,
        accountField: Int = 32,
        hmacField: Int = 1,
        encrypted: Bool = false,
        formula: String = ""
    ) {
        let confirmMsg = ProtobufWireCodec.encodeBytesField(fieldNumber: hmacField, bytes: phoneHmac)
        let accountMsg = ProtobufWireCodec.encodeBytesField(fieldNumber: accountField, bytes: confirmMsg)

        var wearPacket = ProtobufWireCodec.encodeVarintField(fieldNumber: 1, value: 1)
        wearPacket.append(ProtobufWireCodec.encodeVarintField(fieldNumber: 2, value: packetID))
        wearPacket.append(ProtobufWireCodec.encodeBytesField(fieldNumber: 3, bytes: accountMsg))

        if encrypted {
            appendPacketLog(
                direction: .info,
                charUUID: "AUTH",
                hex: "",
                note: "Thử gửi AuthConfirm mã hóa [\(formula)]"
            )
            sendEncryptedWearPacket(wearPacket)
            return
        }

        guard let writeChar = characteristicsByUUID[Self.xiaomiWriteUUIDString] else {
            appendPacketLog(direction: .info, charUUID: "GATT", hex: "", note: "Không tìm thấy 00000052 để gửi AuthConfirm.")
            return
        }
        var frame = Data([0x00, 0x00, 0x02, 0x02])
        frame.append(wearPacket)

        let writeType: CBCharacteristicWriteType = writeChar.properties.contains(.write) ? .withResponse : .withoutResponse
        activePeripheral?.writeValue(frame, for: writeChar, type: writeType)
        appendPacketLog(
            direction: .tx,
            charUUID: Self.xiaomiWriteUUIDString,
            hex: AuthKeyExtractor.dataToHexString(frame, spaced: true),
            note: "Gửi AuthConfirm {1, \(packetID)} (\(frame.count)B) [\(formula)] • phoneHmac=\(AuthKeyExtractor.dataToHexString(phoneHmac))"
        )
    }

    /// Sends a minimal encrypted ping (`{type=1, id=1}`) over AES-128-CCM (`00 00 02 01`).
    func sendEncryptedPing() {
        var wearPacket = ProtobufWireCodec.encodeVarintField(fieldNumber: 1, value: 1)
        wearPacket.append(ProtobufWireCodec.encodeVarintField(fieldNumber: 2, value: 1))
        sendEncryptedWearPacket(wearPacket)
    }

    /// Sends RPK list request (`type = 20, subtype = 1`) via `XiaomiRpkManager`.
    func testRequestRpkList() {
        guard isMiWearAuthenticated else {
            appendPacketLog(
                direction: .info,
                charUUID: "RPK",
                hex: "",
                note: "Chưa xác thực MiWear. Hãy bấm AppVerify trước khi test RPK."
            )
            return
        }
        appendPacketLog(
            direction: .info,
            charUUID: "RPK",
            hex: "",
            note: "Gửi Test RPK (20/1) yêu cầu danh sách app .rpk..."
        )
        rpkManager.requestInstalledAppList()
    }

    /// Sequentially sends encrypted System commands (`type = 2, id = 0..5`) to verify which ones Band 8 Pro replies to.
    func probeSystemCommands() {
        guard isMiWearAuthenticated else {
            appendPacketLog(
                direction: .info,
                charUUID: "SYS",
                hex: "",
                note: "Chưa xác thực MiWear. Hãy bấm Test Auth Probe trước khi dò System (2/0..5)."
            )
            return
        }
        guard !isProbingSystemCommands else { return }

        isProbingSystemCommands = true
        appendPacketLog(
            direction: .info,
            charUUID: "SYS",
            hex: "",
            note: "Bắt đầu dò lệnh System (type=2, id=0..5)..."
        )

        Task { [weak self] in
            defer {
                self?.isProbingSystemCommands = false
            }
            for cmdID in UInt64(0)...UInt64(5) {
                guard let self, self.isMiWearAuthenticated, !Task.isCancelled else { return }
                var wearPacket = ProtobufWireCodec.encodeVarintField(fieldNumber: 1, value: 2)
                wearPacket.append(ProtobufWireCodec.encodeVarintField(fieldNumber: 2, value: cmdID))
                self.appendPacketLog(
                    direction: .info,
                    charUUID: "SYS",
                    hex: "",
                    note: "Gửi System (2/\(cmdID))..."
                )
                self.sendEncryptedWearPacket(wearPacket)
                try? await Task.sleep(nanoseconds: 450_000_000)
            }
            self?.appendPacketLog(
                direction: .info,
                charUUID: "SYS",
                hex: "",
                note: "Đã gửi xong System (2/0..5). Kiểm tra phản hồi RX 00 00 02 01 từ Band 8 Pro."
            )
        }
    }

    /// Sends a single WearPacket using an explicit nonce layout, counter, and header flag for BLEManagerv10 diagnostics.
    private func sendWearPacketVariant(
        _ wearPacket: Data,
        layout: NonceLayout,
        counter: UInt32,
        encrypted: Bool,
        label: String
    ) {
        guard let writeChar = characteristicsByUUID[Self.xiaomiWriteUUIDString] else {
            appendPacketLog(direction: .info, charUUID: "V10", hex: "", note: "Không thấy 00000052.")
            return
        }
        let writeType: CBCharacteristicWriteType = writeChar.properties.contains(.write) ? .withResponse : .withoutResponse

        if !encrypted {
            var frame = Data([0x00, 0x00, 0x02, 0x02])
            frame.append(wearPacket)
            activePeripheral?.writeValue(frame, for: writeChar, type: writeType)
            appendPacketLog(
                direction: .tx,
                charUUID: Self.xiaomiWriteUUIDString,
                hex: AuthKeyExtractor.dataToHexString(frame, spaced: true),
                note: "V10 [PLAIN 0202] \(label) (\(frame.count)B)"
            )
            return
        }

        guard let encKey = derivedEncryptionKey,
              let noncePrefix = derivedEncryptionNoncePrefix else {
            appendPacketLog(direction: .info, charUUID: "V10", hex: "", note: "Chưa có session key.")
            return
        }

        let nonce = makeCCMNonce(prefix: noncePrefix, counter: counter, layout: layout)
        guard let (ciphertext, tag) = XiaomiVelaCrypto.aes128CCMEncrypt(
            key: encKey,
            nonce: nonce,
            plaintext: wearPacket,
            tagLength: 4
        ) else {
            appendPacketLog(direction: .info, charUUID: "V10", hex: "", note: "AES-CCM lỗi cho \(label)")
            return
        }

        var frame = Data([0x00, 0x00, 0x02, 0x01])
        frame.append(ciphertext)
        frame.append(tag)
        activePeripheral?.writeValue(frame, for: writeChar, type: writeType)
        appendPacketLog(
            direction: .tx,
            charUUID: Self.xiaomiWriteUUIDString,
            hex: AuthKeyExtractor.dataToHexString(frame, spaced: true),
            note: "V10 [\(layout.rawValue) c=\(counter)] \(label) (\(frame.count)B)"
        )
    }

    private func buildWearPacket(type: UInt64, id: UInt64, emptyPayloadField3: Bool) -> Data {
        var packet = ProtobufWireCodec.encodeVarintField(fieldNumber: 1, value: type)
        packet.append(ProtobufWireCodec.encodeVarintField(fieldNumber: 2, value: id))
        if emptyPayloadField3 {
            packet.append(ProtobufWireCodec.encodeBytesField(fieldNumber: 3, bytes: Data()))
        }
        return packet
    }

    /// BLEManagerv10 All-in-One probe:
    /// Tests all possible nonce layouts (off8/off4, LE/BE, fixed 0), counter 0 & 1,
    /// empty #3 payload vs no #3, plain 00 00 02 02 vs encrypted 00 00 02 01,
    /// and opcodes System (2/1, 2/2) + RPK (20/1).
    func runV10AllCasesMatrixProbe() {
        guard isMiWearAuthenticated else {
            appendPacketLog(
                direction: .info,
                charUUID: "V10",
                hex: "",
                note: "Chưa xác thực MiWear. Hãy bấm Test Auth Probe trước."
            )
            return
        }
        guard !isRunningMatrixProbe else { return }

        isRunningMatrixProbe = true
        appendPacketLog(
            direction: .info,
            charUUID: "V10",
            hex: "",
            note: "=== BẮT ĐẦU V10 MATRIX PROBE (14 trường hợp) ==="
        )

        struct ProbeCase {
            let label: String
            let type: UInt64
            let id: UInt64
            let emptyField3: Bool
            let encrypted: Bool
            let layout: NonceLayout
            let counter: UInt32
        }

        let cases: [ProbeCase] = [
            // A. Plain header 00 00 02 02 sanity checks (see if firmware replies or returns error code)
            .init(label: "Sys 2/1", type: 2, id: 1, emptyField3: false, encrypted: false, layout: .fixedZero, counter: 0),
            .init(label: "RPK 20/1", type: 20, id: 1, emptyField3: false, encrypted: false, layout: .fixedZero, counter: 0),

            // B. Encrypted 00 00 02 01 — System 2/1 across all nonce layouts & counter 0/1
            .init(label: "Sys 2/1", type: 2, id: 1, emptyField3: false, encrypted: true, layout: .fixedZero, counter: 0),
            .init(label: "Sys 2/1", type: 2, id: 1, emptyField3: false, encrypted: true, layout: .offset8LE, counter: 1),
            .init(label: "Sys 2/1", type: 2, id: 1, emptyField3: false, encrypted: true, layout: .offset8BE, counter: 1),
            .init(label: "Sys 2/1", type: 2, id: 1, emptyField3: false, encrypted: true, layout: .offset4LE, counter: 1),
            .init(label: "Sys 2/1", type: 2, id: 1, emptyField3: false, encrypted: true, layout: .offset4BE, counter: 1),

            // C. Encrypted 00 00 02 01 — With empty payload field #3 (1a 00)
            .init(label: "Sys 2/1 #3={}", type: 2, id: 1, emptyField3: true, encrypted: true, layout: .fixedZero, counter: 0),
            .init(label: "Sys 2/1 #3={}", type: 2, id: 1, emptyField3: true, encrypted: true, layout: .offset8LE, counter: 1),
            .init(label: "Sys 2/1 #3={}", type: 2, id: 1, emptyField3: true, encrypted: true, layout: .offset4LE, counter: 1),

            // D. Encrypted 00 00 02 01 — RPK 20/1 across key nonce layouts
            .init(label: "RPK 20/1", type: 20, id: 1, emptyField3: false, encrypted: true, layout: .fixedZero, counter: 0),
            .init(label: "RPK 20/1", type: 20, id: 1, emptyField3: false, encrypted: true, layout: .offset8LE, counter: 1),
            .init(label: "RPK 20/1 #3={}", type: 20, id: 1, emptyField3: true, encrypted: true, layout: .fixedZero, counter: 0),
            .init(label: "RPK 20/1 #3={}", type: 20, id: 1, emptyField3: true, encrypted: true, layout: .offset4LE, counter: 1),
        ]

        Task { [weak self] in
            defer {
                self?.isRunningMatrixProbe = false
            }
            for item in cases {
                guard let self, self.isMiWearAuthenticated, !Task.isCancelled else { return }
                let packet = self.buildWearPacket(type: item.type, id: item.id, emptyPayloadField3: item.emptyField3)
                self.sendWearPacketVariant(
                    packet,
                    layout: item.layout,
                    counter: item.counter,
                    encrypted: item.encrypted,
                    label: item.label
                )
                try? await Task.sleep(nanoseconds: 550_000_000)
            }
            self?.appendPacketLog(
                direction: .info,
                charUUID: "V10",
                hex: "",
                note: "=== HOÀN TẤT V10 MATRIX PROBE (14/14). Copy Log gửi để chốt format ==="
            )
        }
    }

    /// Reads an `.rpk` package from disk (Files app), computes SHA-256, and caches it for future chunked transfer.
    func importRpkFile(from url: URL) throws {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                url.stopAccessingSecurityScopedResource()
            }
        }
        let data = try Data(contentsOf: url)
        let digest = SHA256.hash(data: data)
        let shaHex = digest.map { String(format: "%02x", $0) }.joined()

        selectedRpkData = data
        selectedRpkFileName = url.lastPathComponent
        selectedRpkFileSize = data.count
        selectedRpkSha256Hex = shaHex

        appendPacketLog(
            direction: .info,
            charUUID: "RPK",
            hex: "",
            note: "Đã chọn file .rpk: \(url.lastPathComponent) (\(data.count)B) • SHA-256: \(shaHex.prefix(16))..."
        )
    }

    func clearSelectedRpkFile() {
        selectedRpkData = nil
        selectedRpkFileName = nil
        selectedRpkFileSize = 0
        selectedRpkSha256Hex = nil
        appendPacketLog(direction: .info, charUUID: "RPK", hex: "", note: "Đã bỏ chọn file .rpk.")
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
            self.txCounter = 0
            self.rxCounter = 0
            self.isMiWearAuthenticated = false
            self.rpkManager.onDisconnect()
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
                } else if (service.uuid == self.xiaomiVendorServiceUUID || fullUUID == Self.xiaomiNotifyUUIDString)
                            && (char.properties.contains(.notify) || char.properties.contains(.indicate)) {
                    peripheral.setNotifyValue(true, for: char)
                    self.appendPacketLog(
                        direction: .info,
                        charUUID: fullUUID,
                        hex: "",
                        note: "Tự động bật Notify cho FE95 endpoint \(char.uuid.uuidString)"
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

            let (xiaomiFrameNote, postAction) = self.inspectIncomingXiaomiFrame(data)
            let protoSummary = xiaomiFrameNote ?? ProtobufWireCodec.inspectFields(in: data).joined(separator: " | ")
            let note = protoSummary.isEmpty ? "Nhận \(data.count) bytes" : "RX \(data.count)B • \(protoSummary)"
            self.appendPacketLog(direction: .rx, charUUID: fullUUID, hex: hex, note: note)
            postAction?()
        }
    }
}
