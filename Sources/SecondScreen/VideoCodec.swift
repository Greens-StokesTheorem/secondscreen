import Foundation

/// CLI codec policy. `.auto` prefers HEVC and allows the page to request a live
/// H.264 fallback; `.h264` is the compatible default; `.hevc` forces HEVC.
enum CodecMode: String {
    case auto
    case h264
    case hevc
}

/// Concrete encoded video codec used by the encoder, muxer and client codec string.
enum VideoCodec: String {
    case h264
    case hevc

    var displayName: String { self == .hevc ? "HEVC" : "H.264" }
    var sampleEntry: String { self == .hevc ? "hvc1" : "avc1" }
    var configBox: String { self == .hevc ? "hvcC" : "avcC" }
}
