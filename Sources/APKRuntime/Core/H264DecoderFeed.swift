import AVFoundation
import CoreMedia
import Foundation

public enum AnnexBScanner {
    /// Zero-copy NALU range scanner over raw bytes (relative to 0..<data.count).
    public static func naluRanges(in data: Data) -> [Range<Int>] {
        let n = data.count
        guard n >= 4 else { return [] }
        return data.withUnsafeBytes { raw in
            guard let bytes = raw.bindMemory(to: UInt8.self).baseAddress else { return [] }
            var starts: [(prefix: Int, body: Int)] = []
            starts.reserveCapacity(4)
            var i = 0
            while i + 2 < n {
                if bytes[i] == 0 && bytes[i + 1] == 0 {
                    if bytes[i + 2] == 1 {
                        starts.append((3, i + 3))
                        i += 3
                        continue
                    } else if i + 3 < n && bytes[i + 2] == 0 && bytes[i + 3] == 1 {
                        starts.append((4, i + 4))
                        i += 4
                        continue
                    }
                }
                i += 1
            }
            guard !starts.isEmpty else { return [] }
            var ranges: [Range<Int>] = []
            ranges.reserveCapacity(starts.count)
            for idx in 0..<starts.count {
                let s = starts[idx].body
                let e = (idx + 1 < starts.count) ? (starts[idx + 1].body - starts[idx + 1].prefix) : n
                if e > s { ranges.append(s..<e) }
            }
            return ranges
        }
    }

    public static func splitNALUs(_ data: Data) -> [Data] {
        let base = data.startIndex
        return naluRanges(in: data).map { r in
            Data(data[(base + r.lowerBound)..<(base + r.upperBound)])
        }
    }

    public static func unitType(_ nalu: Data) -> UInt8 {
        (nalu.first ?? 0) & 0x1F
    }
}

public final class H264DecoderFeed: @unchecked Sendable {
    private let lock = NSLock()
    private weak var layer: AVSampleBufferDisplayLayer?
    private var sps: Data?
    private var pps: Data?
    private var formatDesc: CMVideoFormatDescription?
    private var awaitingIDR = true

    public var onNeedSyncFrame: (() -> Void)?

    public init(displayLayer: AVSampleBufferDisplayLayer) {
        self.layer = displayLayer
    }

    public func prepareForResize() {
        let target: AVSampleBufferDisplayLayer? = lock.withLock {
            sps = nil
            pps = nil
            formatDesc = nil
            awaitingIDR = true
            return layer
        }
        DispatchQueue.main.async {
            target?.sampleBufferRenderer.flush()
        }
    }

    public func pushConfig(_ annexB: Data) {
        let units = AnnexBScanner.splitNALUs(annexB)
        lock.withLock {
            var changed = false
            for u in units {
                let t = AnnexBScanner.unitType(u)
                if t == 7 && u != sps { sps = u; changed = true }
                else if t == 8 && u != pps { pps = u; changed = true }
            }
            if changed {
                rebuildFormatLocked()
                awaitingIDR = true
            }
        }
    }

    public func pushFrame(_ annexB: Data, ptsUs: Int64, isKeyframe: Bool) {
        let ranges = AnnexBScanner.naluRanges(in: annexB)
        guard !ranges.isEmpty else { return }

        let base = annexB.startIndex
        let decision: (format: CMVideoFormatDescription, slices: [Range<Int>], hasIDR: Bool, target: AVSampleBufferDisplayLayer?)? = lock.withLock {
            var slices: [Range<Int>] = []
            slices.reserveCapacity(ranges.count)
            var configChanged = false
            var hasIDR = isKeyframe

            for r in ranges {
                let naluType = annexB[base + r.lowerBound] & 0x1F
                switch naluType {
                case 7:
                    let u = Data(annexB[(base + r.lowerBound)..<(base + r.upperBound)])
                    if u != sps { sps = u; configChanged = true }
                case 8:
                    let u = Data(annexB[(base + r.lowerBound)..<(base + r.upperBound)])
                    if u != pps { pps = u; configChanged = true }
                case 5:
                    hasIDR = true
                    slices.append(r)
                case 1, 6:
                    slices.append(r)
                default:
                    break
                }
            }
            if configChanged { rebuildFormatLocked() }
            guard let fmt = formatDesc, !slices.isEmpty else { return nil }
            if awaitingIDR {
                guard hasIDR else { return nil }
                awaitingIDR = false
            }
            return (fmt, slices, hasIDR, layer)
        }

        guard let decision, let target = decision.target else { return }
        guard let sb = makeSampleBufferDirect(
            source: annexB,
            sliceRanges: decision.slices,
            format: decision.format,
            ptsUs: ptsUs,
            keyframe: decision.hasIDR
        ) else { return }

        DispatchQueue.main.async { [weak self] in
            let renderer = target.sampleBufferRenderer
            if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
                renderer.flush()
                self?.flagNeedsIDR()
                self?.onNeedSyncFrame?()
                return
            }
            if renderer.isReadyForMoreMediaData {
                renderer.enqueue(sb)
            } else {
                // Dropping a P-frame breaks decoder reference chain; request a clean IDR immediately.
                self?.flagNeedsIDR()
                self?.onNeedSyncFrame?()
            }
        }
    }

    private func flagNeedsIDR() {
        lock.withLock { awaitingIDR = true }
    }

    private func rebuildFormatLocked() {
        guard let sps, let pps else { return }
        var created: CMVideoFormatDescription?
        let status: OSStatus = sps.withUnsafeBytes { sBuf in
            pps.withUnsafeBytes { pBuf in
                guard let sPtr = sBuf.bindMemory(to: UInt8.self).baseAddress,
                      let pPtr = pBuf.bindMemory(to: UInt8.self).baseAddress else { return -1 }
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: [sPtr, pPtr],
                    parameterSetSizes: [sps.count, pps.count],
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &created
                )
            }
        }
        if status == noErr, let created {
            self.formatDesc = created
        }
    }

    /// Writes AVCC 4-byte length headers and NALU payloads directly into VideoToolbox's CMBlockBuffer
    /// in a single copy pass, eliminating intermediate `[UInt8]` and `Data` allocations at 60 FPS.
    private func makeSampleBufferDirect(
        source: Data,
        sliceRanges: [Range<Int>],
        format: CMVideoFormatDescription,
        ptsUs: Int64,
        keyframe: Bool
    ) -> CMSampleBuffer? {
        var total = 0
        for r in sliceRanges { total += 4 + r.count }

        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: total,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
            offsetToData: 0, dataLength: total, flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &block
        ) == kCMBlockBufferNoErr, let block else { return nil }

        var destPtr: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: nil, dataPointerOut: &destPtr) == kCMBlockBufferNoErr,
              let destRaw = destPtr else { return nil }

        source.withUnsafeBytes { srcRaw in
            guard let srcBase = srcRaw.baseAddress else { return }
            var cursor = 0
            for r in sliceRanges {
                var lenBE = UInt32(r.count).bigEndian
                memcpy(destRaw.advanced(by: cursor), &lenBE, 4)
                cursor += 4
                memcpy(destRaw.advanced(by: cursor), srcBase.advanced(by: r.lowerBound), r.count)
                cursor += r.count
            }
        }

        var sampleSize = total
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: ptsUs, timescale: 1_000_000),
            decodeTimeStamp: .invalid
        )
        var sb: CMSampleBuffer?
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize, sampleBufferOut: &sb
        ) == noErr, let sb else { return nil }

        if let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true) as? [NSMutableDictionary],
           let dict = arr.first {
            dict[kCMSampleAttachmentKey_DisplayImmediately as String] = true
            dict[kCMSampleAttachmentKey_NotSync as String] = !keyframe
        }
        return sb
    }
}
