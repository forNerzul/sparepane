import Foundation

/// What the host knows about the connecting tablet's panel (hello, protocol v5). Physical size is landscape (width = long side).
struct ClientPanel: Equatable {
    let width: Int, height: Int
    let widthMM: Double?, heightMM: Double?

    init(width: Int, height: Int, widthMM: Double? = nil, heightMM: Double? = nil) {
        self.width = width; self.height = height; self.widthMM = widthMM; self.heightMM = heightMM
    }

    /// Both sizes are valid only when each is within 10 mm...2 m (100...20000 tenths of a mm); otherwise both are nil.
    init(width: Int, height: Int, widthMM10: UInt16, heightMM10: UInt16) {
        let range: ClosedRange<UInt16> = 100...20000
        if range.contains(widthMM10) && range.contains(heightMM10) {
            self.init(width: width, height: height, widthMM: Double(widthMM10) / 10, heightMM: Double(heightMM10) / 10)
        } else {
            self.init(width: width, height: height)
        }
    }
}
