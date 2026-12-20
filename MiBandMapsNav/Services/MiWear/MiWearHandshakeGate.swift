import Foundation

public final class MiWearHandshakeGate {
    private let lock = NSLock()
    private var expectedNotifyIDs: Set<String> = []
    private var confirmedNotifyIDs: Set<String> = []
    private var sessionConfigReceived = false

    public init() {}

    public func reset() {
        lock.lock()
        expectedNotifyIDs.removeAll()
        confirmedNotifyIDs.removeAll()
        sessionConfigReceived = false
        lock.unlock()
    }

    public func expectNotifications(ids: [String]) {
        lock.lock()
        expectedNotifyIDs = Set(ids.map { $0.uppercased() })
        confirmedNotifyIDs.removeAll()
        lock.unlock()
    }

    public func markNotificationReady(id: String) {
        let key = id.uppercased()
        lock.lock()
        confirmedNotifyIDs.insert(key)
        lock.unlock()
    }

    public var areAllNotificationsReady: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !expectedNotifyIDs.isEmpty && expectedNotifyIDs.isSubset(of: confirmedNotifyIDs)
    }

    public func waitForAllNotifications(timeoutSeconds: Double = 6.0) async throws {
        let steps = max(1, Int((timeoutSeconds / 0.05).rounded(.up)))
        for _ in 0..<steps {
            if areAllNotificationsReady { return }
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        if areAllNotificationsReady { return }
        throw MiWearProtocolError.timeout("Chờ bật Notify GATT quá thời gian.")
    }

    public func markSessionConfigReceived() {
        lock.lock()
        sessionConfigReceived = true
        lock.unlock()
    }

    public var isSessionConfigReceived: Bool {
        lock.lock()
        defer { lock.unlock() }
        return sessionConfigReceived
    }

    public func waitForSessionConfig(timeoutSeconds: Double) async -> Bool {
        let steps = max(1, Int((timeoutSeconds / 0.05).rounded(.up)))
        for _ in 0..<steps {
            if isSessionConfigReceived { return true }
            if Task.isCancelled { return false }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return isSessionConfigReceived
    }
}

public enum MiWearProtocolError: LocalizedError {
    case notConnected
    case invalidAuthKey
    case handshakeFailed(String)
    case authFailed(String)
    case thirdPartyUnsupported
    case installFailed(String)
    case interconnectFailed(String)
    case timeout(String)

    public var errorDescription: String? {
        switch self {
        case .notConnected: return "Chưa kết nối với Mi Band."
        case .invalidAuthKey: return "AuthKey phải dài đúng 32 ký tự hex (16 bytes)."
        case .handshakeFailed(let m): return "Mở phiên BLE thất bại: \(m)"
        case .authFailed(let m): return "Xác thực miwear-auth thất bại: \(m)"
        case .thirdPartyUnsupported: return "Firmware đồng hồ này chưa mở dịch vụ ThirdPartyApp (type=20) qua BLE."
        case .installFailed(let m): return "Cài đặt .rpk thất bại: \(m)"
        case .interconnectFailed(let m): return "Lỗi kênh Interconnect: \(m)"
        case .timeout(let m): return m
        }
    }
}
