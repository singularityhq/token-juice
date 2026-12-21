// CONTRACT — DateParsing
// GUARANTEES:
//   - Parses ISO-8601 strings with or without fractional seconds and timezone offsets.
//   - Parses Unix epoch seconds (Double).
//   - Returns nil on unrecognized or non-finite input without crashing.

import Foundation

public enum DateParsing {
    public static func iso8601(_ value: String?) -> Date? {
        guard let value, !value.isEmpty else { return nil }
        if let d = try? Date(value, strategy: .iso8601.year().month().day().time(includingFractionalSeconds: true).timeZone(separator: .colon)) {
            return d
        }
        if let d = try? Date(value, strategy: .iso8601) {
            return d
        }
        // Fallback for "+00:00" without fractional seconds across older format variants
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = formatter.date(from: value) { return d }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: value)
    }

    public static func unixSeconds(_ value: Double?) -> Date? {
        guard let value, value.isFinite, value > 0 else { return nil }
        return Date(timeIntervalSince1970: value)
    }
}
