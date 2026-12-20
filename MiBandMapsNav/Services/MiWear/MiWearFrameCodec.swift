import Foundation

public enum MiWearFrameType: UInt8, Sendable {
    case ack = 1
    case sessionConfig = 2
    case data = 3
}

public enum MiWearChannel: UInt8, Sendable {
    case control = 0
    case protobuf = 1
    case mass = 2
}

public enum MiWearOpcode: UInt8, Sendable {
    case none = 0
    case plain = 1
    case encrypted = 2
}

public struct MiWearFrame: Equatable, Sendable {
    public let type: MiWearFrameType
    public let sequence: UInt8
    public let body: Data

    public init(type: MiWearFrameType, sequence: UInt8, body: Data) {
        self.type = type
        self.sequence = sequence
        self.body = body
    }

    public var l2Channel: MiWearChannel? {
        guard type == .data, body.count >= 2 else { return nil }
        return MiWearChannel(rawValue: body[body.startIndex])
    }

    public var l2Opcode: MiWearOpcode? {
        guard type == .data, body.count >= 2 else { return nil }
        return MiWearOpcode(rawValue: body[body.startIndex + 1])
    }

    public var l2Payload: Data {
        guard type == .data, body.count >= 2 else { return Data() }
        return Data(body.dropFirst(2))
    }
}

public final class MiWearFrameCodec {
    public static let magic: [UInt8] = [0xA5, 0xA5]
    public static let maxBodyLength = 32768

    public static let sessionConfigRequestBody = Data([
        0x01,
        0x01, 0x03, 0x00, 0x03, 0x02, 0x12,
        0x02, 0x02, 0x00, 0x00, 0x80,
        0x03, 0x02, 0x00, 0x03, 0x00,
        0x04, 0x02, 0x00, 0x70, 0x17
    ])

    private var rxBuffer: [UInt8] = []
    private var txSequence: UInt8 = 0

    public init() {}

    public func reset() {
        rxBuffer.removeAll(keepingCapacity: false)
        txSequence = 0
    }

    public var peekNextSequence: UInt8 {
        txSequence
    }

    public func nextSequence() -> UInt8 {
        let current = txSequence
        txSequence &+= 1
        return current
    }

    // MARK: - V2 L1 Framing (0xA5A5)
    public static func encodeFrame(type: MiWearFrameType, sequence: UInt8, body: Data) -> Data {
        let bodyBytes = [UInt8](body)
        let bodyLen = UInt16(bodyBytes.count)
        let crc: UInt16 = bodyBytes.isEmpty ? 0x0000 : MiWearCrypto.crc16ARC(body)

        var out = Data(capacity: 8 + bodyBytes.count)
        out.append(contentsOf: magic)
        out.append(type.rawValue)
        out.append(sequence)
        out.append(UInt8(bodyLen & 0xFF))
        out.append(UInt8((bodyLen >> 8) & 0xFF))
        out.append(UInt8(crc & 0xFF))
        out.append(UInt8((crc >> 8) & 0xFF))
        out.append(contentsOf: bodyBytes)
        return out
    }

    public static func encodeAck(sequence: UInt8) -> Data {
        encodeFrame(type: .ack, sequence: sequence, body: Data())
    }

    public static func encodeSessionConfigRequest(sequence: UInt8 = 0) -> Data {
        encodeFrame(type: .sessionConfig, sequence: sequence, body: sessionConfigRequestBody)
    }

    public func encodeDataFrame(channel: MiWearChannel, opcode: MiWearOpcode, payload: Data) -> Data {
        var body = Data(capacity: 2 + payload.count)
        body.append(channel.rawValue)
        body.append(opcode.rawValue)
        body.append(payload)
        return Self.encodeFrame(type: .data, sequence: nextSequence(), body: body)
    }

    // MARK: - V1 Framing (00 00 02 02 Plain / 00 00 02 01 Encrypted — confirmed on Band 8 Pro)
    public static func encodeBLEV1Frame(encrypted: Bool, payload: Data) -> Data {
        var frame = Data([0x00, 0x00, 0x02, encrypted ? 0x01 : 0x02])
        frame.append(payload)
        return frame
    }

    public static func fragmentForMTU(_ frame: Data, mtu: Int) -> [Data] {
        let step = max(20, mtu)
        let bytes = [UInt8](frame)
        guard !bytes.isEmpty else { return [] }
        var chunks: [Data] = []
        var offset = 0
        while offset < bytes.count {
            let end = min(offset + step, bytes.count)
            chunks.append(Data(bytes[offset..<end]))
            offset = end
        }
        return chunks
    }

    // MARK: - RX Stream Reassembly & CRC Recovery
    public func appendReceivedBytes(_ data: Data) -> [MiWearFrame] {
        rxBuffer.append(contentsOf: data)
        var frames: [MiWearFrame] = []

        while rxBuffer.count >= 8 {
            guard let magicIdx = findMagicIndex(in: rxBuffer) else {
                if rxBuffer.last == 0xA5 {
                    rxBuffer = [0xA5]
                } else {
                    rxBuffer.removeAll(keepingCapacity: true)
                }
                break
            }

            if magicIdx > 0 {
                rxBuffer.removeFirst(magicIdx)
            }
            if rxBuffer.count < 8 {
                break
            }

            let typeRaw = rxBuffer[2]
            let seq = rxBuffer[3]
            let bodyLen = Int(UInt16(rxBuffer[4]) | (UInt16(rxBuffer[5]) << 8))
            let expectedCRC = UInt16(rxBuffer[6]) | (UInt16(rxBuffer[7]) << 8)

            guard let frameType = MiWearFrameType(rawValue: typeRaw),
                  bodyLen <= Self.maxBodyLength else {
                rxBuffer.removeFirst(2)
                continue
            }

            if rxBuffer.count < 8 + bodyLen {
                break
            }

            let bodyData = bodyLen > 0 ? Data(rxBuffer[8..<(8 + bodyLen)]) : Data()
            if bodyLen > 0 {
                let actualCRC = MiWearCrypto.crc16ARC(bodyData)
                if actualCRC != expectedCRC {
                    rxBuffer.removeFirst(2)
                    continue
                }
            }

            rxBuffer.removeFirst(8 + bodyLen)
            frames.append(MiWearFrame(type: frameType, sequence: seq, body: bodyData))
        }

        return frames
    }

    private func findMagicIndex(in buffer: [UInt8]) -> Int? {
        guard buffer.count >= 2 else { return nil }
        for i in 0..<(buffer.count - 1) {
            if buffer[i] == 0xA5 && buffer[i + 1] == 0xA5 {
                return i
            }
        }
        return nil
    }
}
