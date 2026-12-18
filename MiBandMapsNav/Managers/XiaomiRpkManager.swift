import Foundation
import Combine

/// Manages Xiaomi Vela `.rpk` (Quick App / Band App) communication over the
/// authenticated `00 00 02 01` encrypted WearPacket channel.
///
/// Implements the `XiaomiRpkService` direct-send + 4-second fallback strategy:
/// - Tracks `CMD_RPK_LAUNCHED` (type = 20, subtype = 6) per `appId`.
/// - When an app has already reported launched in the current BLE session,
///   sends the launch packet AND immediately flushes the latest payload
///   without waiting for another `20/6` reply (avoiding hangs when the app
///   is already open in the foreground).
/// - When no `20/6` has been seen yet, queues the payload and schedules a
///   4-second fallback flush; keeps `latestPayload` queued so a real `20/6`
///   after an app restart delivers it cleanly.
@MainActor
final class XiaomiRpkManager: ObservableObject {
    // MARK: - Protocol Constants (type = 20 / 0x14)
    static let rpkCommandType: UInt64 = 20

    enum Subtype: UInt64 {
        case list = 1       // Request/receive installed RPK list
        case launch = 5     // Launch wear app (adjust if your firmware differs)
        case launched = 6   // Confirmed from XiaomiRpkService.smali.patch: 20/6
        case message = 7    // Send payload message to wear app (adjust if needed)
    }

    /// Adjust if your decoded `Rpk` proto uses different field numbers.
    struct ProtoFields {
        static let wearPacketType = 1
        static let wearPacketSubtype = 2
        static let wearPacketRpkPayload = 20 // WearPacket.rpk (optional)
        static let wearPacketGenericPayload = 3

        static let rpkInfoId = 1
        static let rpkInfoSha = 2
        static let rpkDelField = 3
        static let rpkMessageDataField = 4
    }

    struct InstalledRpk: Identifiable, Equatable {
        let id: String
        let sha: Data
    }

    // MARK: - Published State
    @Published private(set) var installedApps: [String: InstalledRpk] = [:]
    @Published private(set) var lastStatus: String = "Chưa gửi lệnh .rpk."

    // MARK: - Internal BandNav Patch Caches
    /// Last `CMD_RPK_LAUNCHED` (20/6) seen per `appId` in this connection.
    private var launchedCache: Set<String> = []
    /// Latest payload queued per `appId` (re-queued after a fallback send).
    private var lastPayloadByApp: [String: Data] = [:]
    /// Pending message queue waiting for `20/6` or 4s fallback.
    private var pendingMessages: [String: [Data]] = [:]
    /// Apps waiting for `sha` from the installed RPK list.
    private var awaitingList: Set<String> = []
    /// Active 4-second fallback tasks per `appId`.
    private var fallbackTasks: [String: Task<Void, Never>] = [:]

    private let fallbackDelayNanoseconds: UInt64 = 4_000_000_000 // 4s (0xfa0 ms)
    private weak var bleManager: BLEManager?

    init(bleManager: BLEManager? = nil) {
        self.bleManager = bleManager
    }

    func attach(bleManager: BLEManager) {
        self.bleManager = bleManager
    }

    // MARK: - Lifecycle
    /// Clears all session caches when BLE disconnects (`onDisconnect`).
    func onDisconnect() {
        launchedCache.removeAll()
        pendingMessages.removeAll()
        lastPayloadByApp.removeAll()
        awaitingList.removeAll()
        for task in fallbackTasks.values {
            task.cancel()
        }
        fallbackTasks.removeAll()
        lastStatus = "Đã xóa cache .rpk do ngắt kết nối BLE."
    }

    // MARK: - Public API
    /// Requests the list of installed `.rpk` apps on the band (20/list).
    func requestInstalledAppList() {
        guard let ble = bleManager, ble.isMiWearAuthenticated else {
            lastStatus = "Chưa xác thực MiWear (00 00 02 01)."
            return
        }
        var packet = ProtobufWireCodec.encodeVarintField(fieldNumber: ProtoFields.wearPacketType, value: Self.rpkCommandType)
        packet.append(ProtobufWireCodec.encodeVarintField(fieldNumber: ProtoFields.wearPacketSubtype, value: Subtype.list.rawValue))
        ble.sendEncryptedWearPacket(packet)
        lastStatus = "Đã gửi yêu cầu danh sách .rpk (20/\(Subtype.list.rawValue))."
    }

    /// Sends a UTF-8 navigation payload to the `.rpk` app with BandNav direct-send
    /// and 4-second fallback logic.
    func sendWearAppMessage(appId: String, payloadText: String) {
        sendWearAppMessage(appId: appId, payload: Data(payloadText.utf8))
    }

    /// Sends raw bytes to the `.rpk` app using the `XiaomiRpkService` fallback logic.
    func sendWearAppMessage(appId: String, payload: Data) {
        guard let ble = bleManager, ble.isMiWearAuthenticated else {
            lastStatus = "Chưa xác thực MiWear — không thể gửi message .rpk."
            return
        }

        lastPayloadByApp[appId] = payload

        // Fast path: already saw 20/6 and have the app's SHA.
        if launchedCache.contains(appId), let app = installedApps[appId] {
            lastStatus = "BandNav: gửi trực tiếp tới \(appId)..."
            pendingMessages[appId] = [payload]
            launchWearApp(appId: appId, sha: app.sha)
            flushPendingMessages(for: appId)
            // Keep latest payload queued in case a real 20/6 arrives after restart.
            pendingMessages[appId] = [payload]
            return
        }

        // Slow path: queue payload, request list if SHA missing, launch, and schedule 4s fallback.
        pendingMessages[appId, default: []].append(payload)

        if let app = installedApps[appId] {
            launchWearApp(appId: appId, sha: app.sha)
        } else {
            awaitingList.insert(appId)
            requestInstalledAppList()
        }

        scheduleFallback(for: appId)
        lastStatus = "Đã xếp hàng gửi tới \(appId) (chờ 20/6 hoặc fallback 4s)."
    }

    /// Sends a launch request for the given `.rpk` app.
    func launchWearApp(appId: String, sha: Data) {
        guard let ble = bleManager, ble.isMiWearAuthenticated else { return }

        var infoList = ProtobufWireCodec.encodeBytesField(fieldNumber: ProtoFields.rpkInfoId, bytes: Data(appId.utf8))
        infoList.append(ProtobufWireCodec.encodeBytesField(fieldNumber: ProtoFields.rpkInfoSha, bytes: sha))
        let rpkMsg = ProtobufWireCodec.encodeBytesField(fieldNumber: ProtoFields.rpkDelField, bytes: infoList)

        var packet = ProtobufWireCodec.encodeVarintField(fieldNumber: ProtoFields.wearPacketType, value: Self.rpkCommandType)
        packet.append(ProtobufWireCodec.encodeVarintField(fieldNumber: ProtoFields.wearPacketSubtype, value: Subtype.launch.rawValue))
        packet.append(ProtobufWireCodec.encodeBytesField(fieldNumber: ProtoFields.wearPacketGenericPayload, bytes: rpkMsg))

        ble.sendEncryptedWearPacket(packet)
    }

    /// Feeds a decrypted `WearPacket` plaintext received on `00000051` into the RPK manager.
    func handleDecryptedWearPacket(type: UInt64, subtype: UInt64, rpkId: String?, rpkSha: Data?) {
        guard type == Self.rpkCommandType else { return }

        if let id = rpkId, let sha = rpkSha, !id.isEmpty {
            installedApps[id] = InstalledRpk(id: id, sha: sha)
            awaitingList.remove(id)
        }

        if subtype == Subtype.launched.rawValue, let id = rpkId, !id.isEmpty {
            launchedCache.insert(id)
            fallbackTasks[id]?.cancel()
            fallbackTasks[id] = nil
            lastStatus = "Nhận 20/6 (launched) từ \(id). Đang đẩy payload..."
            flushPendingMessages(for: id)
        }
    }

    /// Registers a known installed `.rpk` app manually (useful while testing before 20/list decoding is finalized).
    func registerInstalledApp(id: String, sha: Data) {
        installedApps[id] = InstalledRpk(id: id, sha: sha)
        awaitingList.remove(id)
    }

    // MARK: - Fallback Timer (4 seconds)
    private func scheduleFallback(for appId: String) {
        fallbackTasks[appId]?.cancel()
        fallbackTasks[appId] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: self?.fallbackDelayNanoseconds ?? 4_000_000_000)
            guard !Task.isCancelled, let self else { return }
            self.runFallback(for: appId)
        }
    }

    private func runFallback(for appId: String) {
        guard pendingMessages[appId]?.isEmpty == false else { return }

        // If SHA is still missing while awaiting the app list, retry after another 4s.
        guard let _ = installedApps[appId] else {
            if awaitingList.contains(appId) {
                scheduleFallback(for: appId)
            }
            return
        }

        lastStatus = "BandNav: không thấy phản hồi 20/6 từ \(appId) sau 4s — gửi thẳng."
        flushPendingMessages(for: appId)

        // Re-queue latest payload so a real 20/6 later still delivers it.
        if let latest = lastPayloadByApp[appId] {
            pendingMessages[appId] = [latest]
        }
    }

    private func flushPendingMessages(for appId: String) {
        guard let ble = bleManager, ble.isMiWearAuthenticated,
              let queue = pendingMessages.removeValue(forKey: appId),
              !queue.isEmpty else {
            return
        }

        for payload in queue {
            var rpkMsg = ProtobufWireCodec.encodeBytesField(fieldNumber: ProtoFields.rpkInfoId, bytes: Data(appId.utf8))
            rpkMsg.append(ProtobufWireCodec.encodeBytesField(fieldNumber: ProtoFields.rpkMessageDataField, bytes: payload))

            var packet = ProtobufWireCodec.encodeVarintField(fieldNumber: ProtoFields.wearPacketType, value: Self.rpkCommandType)
            packet.append(ProtobufWireCodec.encodeVarintField(fieldNumber: ProtoFields.wearPacketSubtype, value: Subtype.message.rawValue))
            packet.append(ProtobufWireCodec.encodeBytesField(fieldNumber: ProtoFields.wearPacketGenericPayload, bytes: rpkMsg))

            ble.sendEncryptedWearPacket(packet)
        }
    }
}
