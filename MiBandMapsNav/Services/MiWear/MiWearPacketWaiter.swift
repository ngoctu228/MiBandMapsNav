import Foundation

public final class MiWearPacketWaiter {
    private struct PendingWait {
        let id: UUID
        let predicate: (MiWearParsedPacket) -> Bool
        let continuation: CheckedContinuation<MiWearParsedPacket, Error>
        var timeoutTask: Task<Void, Never>?
    }

    private let lock = NSLock()
    private var waiters: [PendingWait] = []

    public init() {}

    public func wait(
        timeoutSeconds: Double,
        description: String = "Gói phản hồi từ Band",
        matching predicate: @escaping (MiWearParsedPacket) -> Bool
    ) async throws -> MiWearParsedPacket {
        let waitID = UUID()
        return try await withCheckedThrowingContinuation { continuation in
            let timeoutTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                self?.expire(waitID: waitID, description: description)
            }
            let pending = PendingWait(
                id: waitID,
                predicate: predicate,
                continuation: continuation,
                timeoutTask: timeoutTask
            )
            lock.lock()
            waiters.append(pending)
            lock.unlock()
        }
    }

    public func deliver(_ packet: MiWearParsedPacket) -> Bool {
        lock.lock()
        guard let idx = waiters.firstIndex(where: { $0.predicate(packet) }) else {
            lock.unlock()
            return false
        }
        let matched = waiters.remove(at: idx)
        lock.unlock()

        matched.timeoutTask?.cancel()
        matched.continuation.resume(returning: packet)
        return true
    }

    private func expire(waitID: UUID, description: String) {
        lock.lock()
        guard let idx = waiters.firstIndex(where: { $0.id == waitID }) else {
            lock.unlock()
            return
        }
        let expired = waiters.remove(at: idx)
        lock.unlock()

        expired.continuation.resume(throwing: MiWearProtocolError.timeout("Quá thời gian chờ: \(description)"))
    }

    public func cancelAll(error: Error = CancellationError()) {
        lock.lock()
        let active = waiters
        waiters.removeAll()
        lock.unlock()

        for item in active {
            item.timeoutTask?.cancel()
            item.continuation.resume(throwing: error)
        }
    }
}
