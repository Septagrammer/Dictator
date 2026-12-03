import Foundation

enum AudioAdmission {
    // Live and release must not disagree about whether capture has a signal.
    // Quiet real speech in [0.001, 0.005) used to be blocked for the whole hold.
    static let minimumSignalPeak: Float = 0.001

    static func hasSignal(_ samples: [Float]) -> Bool {
        samples.contains { $0.isFinite && abs($0) >= minimumSignalPeak }
    }
}
