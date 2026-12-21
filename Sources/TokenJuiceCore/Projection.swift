// CONTRACT — Projection
// GUARANTEES:
//   - Linear projection computes usedPct / (elapsed / durationSec).
//   - Never projects when inputs are non-finite, durationSec is nil, elapsed < 60s, or now >= resetsAt.
//   - Time-to-wall is computed only when projectedPct is finite and > 100 and burnRate > 0.
//   - Pure functions with zero I/O or ambient clock reads.
// EXPECTS:
//   - Caller supplies `now` explicitly.

import Foundation

public enum Projection {
    public static let staleThresholdSeconds: TimeInterval = 12 * 3600
    public static let minimumElapsedForProjectionSec: TimeInterval = 60
    public static let maxDisplayProjectedPct: Double = 999

    public struct Result: Sendable, Equatable {
        public let projectedPct: Double?
        public let paceToWallSec: TimeInterval?
        public let elapsedFraction: Double?
        public let isRolledOver: Bool
    }

    public static func compute(
        usedPct: Double,
        durationSec: TimeInterval?,
        resetsAt: Date?,
        now: Date
    ) -> Result {
        guard usedPct.isFinite, usedPct >= 0 else {
            return Result(projectedPct: nil, paceToWallSec: nil, elapsedFraction: nil, isRolledOver: false)
        }
        guard let resetsAt else {
            return Result(projectedPct: nil, paceToWallSec: nil, elapsedFraction: nil, isRolledOver: false)
        }
        if now >= resetsAt {
            return Result(projectedPct: nil, paceToWallSec: nil, elapsedFraction: nil, isRolledOver: true)
        }
        guard let durationSec, durationSec.isFinite, durationSec > 0 else {
            return Result(projectedPct: nil, paceToWallSec: nil, elapsedFraction: nil, isRolledOver: false)
        }

        let windowStart = resetsAt.addingTimeInterval(-durationSec)
        let elapsed = now.timeIntervalSince(windowStart)
        guard elapsed >= minimumElapsedForProjectionSec else {
            return Result(projectedPct: nil, paceToWallSec: nil, elapsedFraction: max(0, elapsed / durationSec), isRolledOver: false)
        }

        let fraction = elapsed / durationSec
        let rawProjected = usedPct / fraction
        guard rawProjected.isFinite, rawProjected >= 0 else {
            return Result(projectedPct: nil, paceToWallSec: nil, elapsedFraction: fraction, isRolledOver: false)
        }
        let projected = min(rawProjected, maxDisplayProjectedPct)

        var paceToWall: TimeInterval?
        if projected > 100, usedPct > 0 {
            let burnRatePerSec = usedPct / elapsed
            if burnRatePerSec.isFinite, burnRatePerSec > 0 {
                let remaining = max(0, (100 - usedPct) / burnRatePerSec)
                if remaining.isFinite {
                    paceToWall = remaining
                }
            }
        }

        return Result(
            projectedPct: projected,
            paceToWallSec: paceToWall,
            elapsedFraction: fraction,
            isRolledOver: false
        )
    }

    public static func enrich(
        kind: WindowKind,
        label: String,
        usedPct: Double,
        remainingPctOriginal: Double? = nil,
        durationSec: TimeInterval? = nil,
        resetsAt: Date?,
        now: Date,
        spentAmount: Double? = nil,
        budgetAmount: Double? = nil,
        currency: String? = nil
    ) -> WindowReading {
        let effectiveDuration = durationSec ?? kind.defaultDurationSeconds
        let res = compute(usedPct: usedPct, durationSec: effectiveDuration, resetsAt: resetsAt, now: now)
        return WindowReading(
            kind: kind,
            label: label,
            usedPct: usedPct,
            remainingPctOriginal: remainingPctOriginal,
            durationSec: effectiveDuration,
            resetsAt: resetsAt,
            projectedPct: res.projectedPct,
            paceToWallSec: res.paceToWallSec,
            elapsedFraction: res.elapsedFraction,
            isRolledOver: res.isRolledOver,
            spentAmount: spentAmount,
            budgetAmount: budgetAmount,
            currency: currency
        )
    }

    public static func calendarMonthDuration(endingAt resetsAt: Date) -> TimeInterval? {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        guard let start = cal.date(byAdding: .month, value: -1, to: resetsAt) else { return nil }
        return resetsAt.timeIntervalSince(start)
    }

    public static func statusForFreshness(fetchedAt: Date, now: Date) -> AccountStatus {
        now.timeIntervalSince(fetchedAt) > staleThresholdSeconds ? .stale : .live
    }

    public static func formatPercent(_ value: Double, decimals: Int = 0) -> String {
        guard value.isFinite else { return "—" }
        let clamped = max(0, min(maxDisplayProjectedPct, value))
        if decimals > 0 {
            return String(format: "%.\(decimals)f%%", clamped)
        }
        return "\(Int(clamped.rounded()))%"
    }

    public static func formatDuration(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite else { return "—" }
        let total = max(0, Int(min(seconds, 3650 * 86_400).rounded()))
        let days = total / 86_400
        let hours = (total % 86_400) / 3_600
        let minutes = (total % 3_600) / 60
        if days > 0 {
            return hours > 0 ? "\(days)d \(hours)h" : "\(days)d"
        }
        if hours > 0 {
            return minutes > 0 && hours < 12 ? "\(hours)h \(minutes)m" : "\(hours)h"
        }
        return "\(max(1, minutes))m"
    }
}
