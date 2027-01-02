import Foundation
import CoreMedia
import VideoToolbox
import CoreVideo

// XREAL Eye USB Ethernet. See docs/eye-dictation.md for hardware observations.
enum EyeError: Error { case malformed, unsupported, encoder, noFrame, noDesktop, offline }

struct EyeWire {
    static let maxBody = 4 * 1024 * 1024
    private var pending = Data()
    static func command(start: Bool, sequence: UInt32) -> Data {
        var result = Data([0x27, start ? 0x81 : 0x82, 0, 0, 0, 6])
        var number = (sequence | 0x80000000).bigEndian
        withUnsafeBytes(of: &number) { result.append(contentsOf: $0) }
        result.append(contentsOf: [0x1a, 0])
        return result
    }
    mutating func read(_ chunk: Data, receive: (UInt16, Data) throws -> Void) throws {
        pending.append(chunk)
        while pending.count >= 6 {
            let i = pending.startIndex
            let kind = UInt16(pending[i]) << 8 | UInt16(pending[i+1])
            let n = pending[(i+2)..<(i+6)].reduce(0) { ($0 << 8) | Int($1) }
            guard n <= Self.maxBody else { throw EyeError.malformed }
            guard pending.count >= n+6 else { return }
            let body = pending.subdata(in: (i+6)..<(i+6+n))
            pending.removeFirst(n+6)
            try receive(kind, body)
        }
    }

    // One message can carry the VPS/SPS/PPS or several slices. The metadata
    // prefix belongs to each complete 0x2785 body, never to a TCP read.
    static func nals(_ body: Data) throws -> [Data] {
        guard body.count >= 102, body.count <= maxBody else { throw EyeError.malformed }
        return try body.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> [Data] in
            var out: [Data] = []
            var start: Int?
            var zeros = 0
            func take(_ end: Int) throws {
                guard let p = start else { return }
                guard end >= p+2, out.count < 256 else { throw EyeError.malformed }
                out.append(Data(raw[p..<end]))
            }
            for i in 97..<raw.count {
                if raw[i] == 0 { zeros += 1; continue }
                if raw[i] == 1 && zeros >= 2 {
                    try take(i-zeros)
                    start = i+1
                }
                zeros = 0
            }
            try take(raw.count)
            guard !out.isEmpty else { throw EyeError.malformed }
            return out
        }
    }
}

// Confined to the Eye queue. No asynchronous VT submissions and no retained
// backlog of pixel buffers. Decoder and output are discarded when the user stops.
final class EyeDecoder {
    private var parameters: [Int: Data] = [:]
    private var format: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var requireIntra = true
    private var count: Int64 = 0
    deinit { reset() }

    private func reset() {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        format = nil
        requireIntra = true
    }

    private func configure() throws {
        guard let vps = parameters[32], let sps = parameters[33], let pps = parameters[34] else { return }
        var desc: CMVideoFormatDescription?
        let status = vps.withUnsafeBytes { v in sps.withUnsafeBytes { s in pps.withUnsafeBytes { p in
            let buffers = [v, s, p].map { $0.bindMemory(to: UInt8.self).baseAddress! }
            return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: nil, parameterSetCount: 3, parameterSetPointers: buffers,
                parameterSetSizes: [vps.count, sps.count, pps.count], nalUnitHeaderLength: 4,
                extensions: nil, formatDescriptionOut: &desc)
        } } }
        guard status == noErr, let desc else { throw EyeError.malformed }
        let size = CMVideoFormatDescriptionGetDimensions(desc)
        guard size.width > 0, size.height > 0, Int64(size.width)*Int64(size.height) <= 4096*2160 else {
            throw EyeError.unsupported
        }
        let options: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
            kCVPixelBufferMetalCompatibilityKey: true
        ]
        let code = VTDecompressionSessionCreate(allocator: nil, formatDescription: desc,
            decoderSpecification: nil, imageBufferAttributes: options as CFDictionary,
            outputCallback: nil, decompressionSessionOut: &session)
        guard code == noErr else { throw EyeError.unsupported }
        format = desc
    }

    func decode(_ body: Data, output: (CVPixelBuffer) -> Void) throws {
        var picture = Data()
        var intra = false
        func flush() throws {
            if !picture.isEmpty, let frame = try decompress(picture, intra: intra) { output(frame) }
            picture.removeAll(keepingCapacity: true)
            intra = false
        }
        for nal in try EyeWire.nals(body) {
            let kind = Int(nal[0] >> 1) & 63
            if (32...34).contains(kind) {
                try flush()
                if parameters[kind] != nal {
                    reset()
                    parameters[kind] = nal
                }
            } else if kind < 32 {
                guard nal.count >= 3 else { throw EyeError.malformed }
                if nal[2] & 0x80 != 0 { try flush() }
                intra = intra || (16...23).contains(kind)
                var length = UInt32(nal.count).bigEndian
                withUnsafeBytes(of: &length) { picture.append(contentsOf: $0) }
                picture.append(nal)
            }
        }
        try flush()
    }

    private func decompress(_ data: Data, intra: Bool) throws -> CVPixelBuffer? {
        guard !requireIntra || intra else { return nil }
        if session == nil { try configure() }
        guard let format, let session else { return nil }
        var block: CMBlockBuffer?
        var bytes = data.count
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes,
              blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: bytes,
              flags: 0, blockBufferOut: &block) == noErr, let block else { throw EyeError.malformed }
        let copy = data.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes)
        }
        guard copy == noErr else { throw EyeError.malformed }
        var sample: CMSampleBuffer?
        count += 1
        var time = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(value: count, timescale: 60), decodeTimeStamp: .invalid)
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &time,
            sampleSizeEntryCount: 1, sampleSizeArray: &bytes, sampleBufferOut: &sample) == noErr,
            let sample else { throw EyeError.malformed }
        var decoded: CVPixelBuffer?
        var cbStatus: OSStatus = noErr
        let rc = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) {
            status, _, pixel, _, _ in
            cbStatus = status
            if status == noErr, let pixel {
                decoded = pixel
            }
        }
        if rc != noErr || cbStatus != noErr {
            reset()
            return nil
        }
        guard let decoded else { return nil }
        requireIntra = false
        return decoded
    }
}
