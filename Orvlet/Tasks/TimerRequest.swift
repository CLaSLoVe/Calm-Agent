import Foundation

enum TimerRequest {
    static let range: ClosedRange<Double> = 1...604800

    static var schema: [String: Any] {
        ["type":"number", "minimum":range.lowerBound, "maximum":range.upperBound,
         "description":"Duration in seconds determined from the human request or confirmed proposal. Ask if unclear. Never assume a duration."]
    }

    static func valid(seconds: Double) -> Bool {
        seconds.isFinite && range.contains(seconds)
    }
}
