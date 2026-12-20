import Foundation
import Combine

/// Manages Xiaomi Vela `.rpk` (`com.mibandmaps.nav`) real-time navigation streaming
/// via the verified MiWear `type = 20` (`Command.field 22`) Interconnect protocol.
@MainActor
final class XiaomiRpkManager: ObservableObject {
    @Published private(set) var installedApps: [String: RpkAppInfo] = [:]
    @Published private(set) var isWatchAppReady: Bool = false
    @Published private(set) var lastAckSeq: Int = 0
    @Published private(set) var totalFramesSent: Int = 0
    @Published private(set) var lastStatus: String = "Chưa kết nối kênh .rpk."

    private var seqCounter: Int = 0
    private var lastNavDispatchDate: Date = .distantPast
    private var lastDispatchedStepIndex: Int = -1
    private var lastDispatchedMeters: Int = -1
    private var pendingLatestPayload: [String: Any]?
    private weak var bleManager: BLEManager?

    init(bleManager: BLEManager? = nil) {
        self.bleManager = bleManager
        bleManager?.rpkManager = self
    }

    func attach(bleManager: BLEManager) {
        self.bleManager = bleManager
        bleManager.rpkManager = self
    }

    func onDisconnect() {
        isWatchAppReady = false
        lastAckSeq = 0
        pendingLatestPayload = nil
        lastDispatchedStepIndex = -1
        lastDispatchedMeters = -1
        lastStatus = "Đã ngắt kênh .rpk."
    }

    func registerInstalledApp(id: String, sha: Data) {
        installedApps[id] = RpkAppInfo(packageName: id, fingerprint: sha, versionCode: 1, canRemove: true, name: id)
        if id == AppConstants.rpkPackageName {
            lastStatus = "Đã nhận diện \(id) trên đồng hồ."
        }
    }

    func requestInstalledAppList() {
        guard let ble = bleManager, ble.isMiWearAuthenticated else {
            lastStatus = "Chưa xác thực MiWear."
            return
        }
        Task {
            do {
                let apps = try await ble.refreshInstalledApps()
                self.lastStatus = "Tìm thấy \(apps.count) QuickApp trên đồng hồ."
            } catch {
                self.lastStatus = error.localizedDescription
            }
        }
    }

    func launchAndPingWatchApp() {
        guard let ble = bleManager, ble.isMiWearAuthenticated else {
            lastStatus = "Chưa xác thực MiWear."
            return
        }
        Task {
            do {
                _ = try await ble.ensureInterconnectReady(packageName: AppConstants.rpkPackageName)
                let reply = try await ble.sendInterconnectJSON(["cmd": "ping"], expectingCmd: "pong", timeoutSeconds: 3.5)
                self.isWatchAppReady = true
                let ver = reply?["version"] as? String ?? "0.9.0"
                self.lastStatus = "Kênh .rpk thông! MiBand Nav v\(ver) đang chạy trên cổ tay."
            } catch {
                self.lastStatus = "Chưa nhận phản hồi pong từ .rpk: \(error.localizedDescription)"
            }
        }
    }

    /// Streams real-time turn-by-turn navigation JSON (`cmd: "nav_update"`) to `com.mibandmaps.nav` on the watch.
    func sendNavigationUpdate(
        step: NavigationStep,
        nextStep: NavigationStep?,
        remainingToTurnMeters: Int,
        remainingToDestinationMeters: Int,
        etaText: String,
        speedKmh: Int,
        sourceTag: String,
        isNewStep: Bool,
        isArrived: Bool,
        vibrateLevel: Int
    ) {
        guard let ble = bleManager, ble.isMiWearAuthenticated else { return }

        let now = Date()
        let distChangedSignificantly = abs(remainingToTurnMeters - lastDispatchedMeters) >= 10
        let intervalElapsed = now.timeIntervalSince(lastNavDispatchDate) >= 1.1
        let mustSend = isNewStep || isArrived || vibrateLevel > 0 || step.index != lastDispatchedStepIndex

        if !mustSend && !(intervalElapsed && (distChangedSignificantly || speedKmh > 0)) {
            return
        }

        lastNavDispatchDate = now
        lastDispatchedStepIndex = step.index
        lastDispatchedMeters = remainingToTurnMeters
        seqCounter += 1

        let cleanedRoad = step.cleanedStreetName
        let nextRoad = nextStep?.cleanedStreetName ?? ""
        let payload: [String: Any] = [
            "cmd": "nav_update",
            "seq": seqCounter,
            "dir": isArrived ? "arrive" : step.maneuver.rpkDirKey,
            "dist": max(0, remainingToTurnMeters),
            "stepDist": max(50, step.distanceMeters),
            "act": isArrived && remainingToTurnMeters <= 15 ? "ĐÃ TỚI ĐÍCH" : step.maneuver.bandActionUppercase,
            "road": cleanedRoad.isEmpty ? step.maneuver.shortActionLabel : cleanedRoad,
            "nextDir": nextStep?.maneuver.rpkDirKey ?? "",
            "nextRoad": nextRoad,
            "eta": etaText.isEmpty ? "--" : etaText,
            "rem": max(0, remainingToDestinationMeters),
            "spd": max(0, speedKmh),
            "src": sourceTag,
            "vib": vibrateLevel
        ]

        pendingLatestPayload = payload
        Task {
            do {
                if !ble.interconnectOpen {
                    _ = try await ble.ensureInterconnectReady(packageName: AppConstants.rpkPackageName)
                }
                _ = try await ble.sendInterconnectJSON(payload, expectingCmd: nil)
                self.totalFramesSent += 1
                self.lastStatus = "Đã đẩy #\(self.seqCounter): \(step.maneuver.bandActionUppercase) \(DistanceFormatter.compact(meters: remainingToTurnMeters))"
            } catch {
                self.lastStatus = "Lỗi gửi .rpk: \(error.localizedDescription)"
            }
        }
    }

    func sendNavigationStop(reason: String = "Đã dừng dẫn đường") {
        guard let ble = bleManager, ble.isMiWearAuthenticated else { return }
        let payload: [String: Any] = [
            "cmd": "nav_stop",
            "reason": reason
        ]
        pendingLatestPayload = nil
        Task {
            _ = try? await ble.sendInterconnectJSON(payload, expectingCmd: nil)
            self.lastStatus = "Đã gửi lệnh dừng tới .rpk."
        }
    }

    func handleDecryptedWearPacket(type: UInt64, subtype: UInt64, rpkId: String?, rpkSha: Data?) {
        guard type == UInt64(MiWearProtobuf.CommandType.thirdPartyApp) else { return }
        if let id = rpkId, let sha = rpkSha, !id.isEmpty {
            registerInstalledApp(id: id, sha: sha)
        }
        if subtype == 6, rpkId == AppConstants.rpkPackageName {
            isWatchAppReady = true
            lastStatus = "Watch vừa mở MiBand Nav (20/6)."
            if let latest = pendingLatestPayload {
                Task {
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    _ = try? await self.bleManager?.sendInterconnectJSON(latest, expectingCmd: nil)
                }
            }
        }
    }

    func handleIncomingInterconnectPayload(_ payload: Data, fromPackage pkg: String) {
        guard pkg == AppConstants.rpkPackageName,
              let json = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let cmd = json["cmd"] as? String else {
            return
        }
        isWatchAppReady = true
        if cmd == "nav_ack", let seq = json["seq"] as? Int {
            lastAckSeq = seq
            lastStatus = "Band xác nhận gói #\(seq)"
        } else if cmd == "pong" {
            let ver = json["version"] as? String ?? "0.9.0"
            lastStatus = "Band phản hồi Pong (v\(ver))"
        }
    }
}
