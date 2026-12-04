import Foundation

enum H264 {
    /// Annex-B access unit delimiter (primary_pic_type 7). Appended after each frame (S9): the MSM8226 hardware decoder
    /// otherwise only recognises the end of an access unit when the next frame's first slice arrives
    /// (measured: ~17 ms / one frame less delay at 60 fps).
    static let accessUnitDelimiter: [UInt8] = [0, 0, 0, 1, 0x09, 0xF0]
}
