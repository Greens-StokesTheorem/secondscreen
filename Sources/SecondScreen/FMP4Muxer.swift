import Foundation

/// Minimal fragmented-MP4 muxer for a single H.264 or HEVC video track.
///
/// The encoder gives us AVCC-style samples (4-byte big-endian NAL lengths) plus the
/// avcC/hvcC decoder record. `initSegment` produces ftyp+moov with an avc1 or hvc1
/// sample entry and a trex; every encoded frame becomes one moof+mdat pair with a
/// single sample. That lets the browser feed a MediaSource with tiny low-latency
/// chunks instead of waiting for multi-second segments.
///
/// Layout follows ISO/IEC 14496-12; works with Safari/Chrome MSE in sequence mode.
final class FMP4Muxer {
    private let width: Int
    private let height: Int
    private let codec: VideoCodec
    private var sampleDuration: UInt32
    private let timescale: UInt32 = 90_000
    private var sequence: UInt32 = 0
    private var decodeTime: UInt64 = 0

    init(width: Int, height: Int, fps: Int, codec: VideoCodec = .h264) {
        self.width = width
        self.height = height
        self.codec = codec
        self.sampleDuration = UInt32(90_000 / max(fps, 1))
    }

    /// Changes the per-sample duration for subsequent fragments without resetting
    /// sequence numbers or decodeTime, so the media timeline continues seamlessly
    /// across an in-process frame-rate change.
    func setFPS(_ fps: Int) {
        sampleDuration = UInt32(90_000 / max(fps, 1))
    }

    /// Timeline diagnostics used by pure-logic tests.
    var timelineState: (sequence: UInt32, decodeTime: UInt64, sampleDuration: UInt32) {
        (sequence, decodeTime, sampleDuration)
    }

    /// `config` is the avcC (H.264) or hvcC (HEVC) payload without its box header.
    func initSegment(config: Data) -> Data {
        sequence = 0
        decodeTime = 0

        let ftyp = box("ftyp") { d in
            d.ascii("isom")
            d.appendBE(UInt32(0x200))
            d.ascii("isom"); d.ascii("iso6")
            d.ascii(codec == .hevc ? "hvc1" : "avc1"); d.ascii("mp41")
        }

        let mvhd = fullBox("mvhd", version: 0, flags: 0) { d in
            d.appendBE(UInt32(0)); d.appendBE(UInt32(0))            // creation, modification
            d.appendBE(UInt32(1000)); d.appendBE(UInt32(0))         // timescale, duration
            d.appendBE(UInt32(0x0001_0000)); d.appendBE(UInt16(0x0100)) // rate, volume
            d.zeros(10)                                             // reserved
            d.matrix()
            d.zeros(24)                                             // pre_defined
            d.appendBE(UInt32(2))                                   // next_track_ID
        }

        let tkhd = fullBox("tkhd", version: 0, flags: 0x000003) { d in
            d.appendBE(UInt32(0)); d.appendBE(UInt32(0))            // creation, modification
            d.appendBE(UInt32(1)); d.appendBE(UInt32(0))            // track_ID, reserved
            d.appendBE(UInt32(0))                                   // duration
            d.zeros(8)                                              // reserved
            d.appendBE(UInt16(0)); d.appendBE(UInt16(0))            // layer, alternate_group
            d.appendBE(UInt16(0)); d.appendBE(UInt16(0))            // volume, reserved
            d.matrix()
            d.appendBE(UInt32(width << 16)); d.appendBE(UInt32(height << 16))
        }

        let mdhd = fullBox("mdhd", version: 0, flags: 0) { d in
            d.appendBE(UInt32(0)); d.appendBE(UInt32(0))
            d.appendBE(timescale); d.appendBE(UInt32(0))
            d.appendBE(UInt16(0x55C4)); d.appendBE(UInt16(0))       // language "und"
        }

        let hdlr = fullBox("hdlr", version: 0, flags: 0) { d in
            d.appendBE(UInt32(0)); d.ascii("vide"); d.zeros(12)
            d.ascii("VideoHandler"); d.zeros(1)
        }

        let visualEntry = box(codec.sampleEntry) { d in
            d.zeros(6); d.appendBE(UInt16(1))                       // reserved, data_reference_index
            d.zeros(16)                                             // pre_defined, reserved
            d.appendBE(UInt16(width)); d.appendBE(UInt16(height))
            d.appendBE(UInt32(0x0048_0000)); d.appendBE(UInt32(0x0048_0000)) // 72 dpi
            d.appendBE(UInt32(0)); d.appendBE(UInt16(1))            // reserved, frame_count
            d.zeros(32)                                             // compressorname
            d.appendBE(UInt16(0x0018)); d.appendBE(UInt16(0xFFFF))  // depth, pre_defined
            d.append(box(codec.configBox) { $0.append(config) })
        }

        let stsd = fullBox("stsd", version: 0, flags: 0) { d in
            d.appendBE(UInt32(1)); d.append(visualEntry)
        }
        let stts = fullBox("stts", version: 0, flags: 0) { $0.appendBE(UInt32(0)) }
        let stsc = fullBox("stsc", version: 0, flags: 0) { $0.appendBE(UInt32(0)) }
        let stsz = fullBox("stsz", version: 0, flags: 0) { d in
            d.appendBE(UInt32(0)); d.appendBE(UInt32(0))
        }
        let stco = fullBox("stco", version: 0, flags: 0) { $0.appendBE(UInt32(0)) }
        let stbl = box("stbl") { d in
            d.append(stsd); d.append(stts); d.append(stsc); d.append(stsz); d.append(stco)
        }

        let url = fullBox("url ", version: 0, flags: 1) { _ in }
        let dref = fullBox("dref", version: 0, flags: 0) { d in
            d.appendBE(UInt32(1)); d.append(url)
        }
        let dinf = box("dinf") { $0.append(dref) }
        let vmhd = fullBox("vmhd", version: 0, flags: 1) { $0.zeros(8) }
        let minf = box("minf") { d in
            d.append(vmhd); d.append(dinf); d.append(stbl)
        }
        let mdia = box("mdia") { d in
            d.append(mdhd); d.append(hdlr); d.append(minf)
        }
        let trak = box("trak") { d in
            d.append(tkhd); d.append(mdia)
        }

        let trex = fullBox("trex", version: 0, flags: 0) { d in
            d.appendBE(UInt32(1)); d.appendBE(UInt32(1))            // track_ID, sample_description_index
            d.appendBE(UInt32(0)); d.appendBE(UInt32(0)); d.appendBE(UInt32(0))
        }
        let mvex = box("mvex") { $0.append(trex) }
        let moov = box("moov") { d in
            d.append(mvhd); d.append(trak); d.append(mvex)
        }

        var result = ftyp
        result.append(moov)
        return result
    }

    /// One AVCC sample (length-prefixed NALUs) -> one moof+mdat fragment.
    func mediaSegment(sample: Data, isKey: Bool) -> Data {
        sequence &+= 1
        let seq = sequence
        let time = decodeTime
        let duration = sampleDuration
        let flags: UInt32 = isKey ? 0x0200_0000 : 0x0101_0000

        let mfhd = fullBox("mfhd", version: 0, flags: 0) { $0.appendBE(seq) }
        let tfhd = fullBox("tfhd", version: 0, flags: 0x020000) { $0.appendBE(UInt32(1)) } // default-base-is-moof
        let tfdt = fullBox("tfdt", version: 1, flags: 0) { $0.appendBE(time) }

        func makeMoof(dataOffset: Int32) -> Data {
            // trun flags: data-offset | sample-duration | sample-size | sample-flags
            let trun = fullBox("trun", version: 0, flags: 0x000701) { d in
                d.appendBE(UInt32(1))
                d.appendBE(UInt32(bitPattern: dataOffset))
                d.appendBE(duration)
                d.appendBE(UInt32(sample.count))
                d.appendBE(flags)
            }
            let traf = box("traf") { d in
                d.append(tfhd); d.append(tfdt); d.append(trun)
            }
            return box("moof") { d in
                d.append(mfhd); d.append(traf)
            }
        }

        let moofSize = makeMoof(dataOffset: 0).count
        var result = makeMoof(dataOffset: Int32(moofSize + 8))
        result.append(box("mdat") { $0.append(sample) })
        decodeTime += UInt64(sampleDuration)
        return result
    }

    // MARK: - Box helpers

    private func box(_ type: String, _ build: (inout Data) -> Void) -> Data {
        var payload = Data()
        build(&payload)
        var data = Data()
        data.appendBE(UInt32(8 + payload.count))
        data.ascii(type)
        data.append(payload)
        return data
    }

    private func fullBox(_ type: String, version: UInt8, flags: UInt32, _ build: (inout Data) -> Void) -> Data {
        box(type) { d in
            d.append(version)
            d.append(UInt8((flags >> 16) & 0xFF))
            d.append(UInt8((flags >> 8) & 0xFF))
            d.append(UInt8(flags & 0xFF))
            build(&d)
        }
    }
}

extension Data {
    mutating func appendBE<T: FixedWidthInteger>(_ value: T) {
        var big = value.bigEndian
        Swift.withUnsafeBytes(of: &big) { append(contentsOf: $0) }
    }

    mutating func ascii(_ string: String) {
        append(contentsOf: Array(string.utf8))
    }

    mutating func zeros(_ count: Int) {
        append(contentsOf: [UInt8](repeating: 0, count: count))
    }

    mutating func matrix() {
        for value: UInt32 in [0x0001_0000, 0, 0, 0, 0x0001_0000, 0, 0, 0, 0x4000_0000] {
            appendBE(value)
        }
    }
}
