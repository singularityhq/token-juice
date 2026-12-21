import SwiftUI
import TokenJuiceCore

/// Bullet-chart capsule meter: solid fill = usedPct, crisp vertical pace tick = elapsedFraction (constant rate to 100%).
struct CapsuleMeterView: View {
    let usedPct: Double
    let elapsedFraction: Double?
    let status: AccountStatus
    let severity: Severity
    var height: CGFloat = 9

    @Environment(\.colorScheme) private var colorScheme

    private var fillColor: Color {
        if status == .stale { return Color(red: 0.84, green: 0.65, blue: 0.30) }
        switch severity {
        case .critical: return Color(red: 0.93, green: 0.43, blue: 0.35) // coral
        case .warning: return Color(red: 0.92, green: 0.68, blue: 0.25)  // amber (fast pace)
        case .watch, .ok: return Color(red: 0.24, green: 0.78, blue: 0.56) // emerald
        }
    }

    var body: some View {
        let safeUsed = usedPct.isFinite ? max(0, min(100, usedPct)) : 0
        let trackColor = colorScheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.08)
        let tickColor = colorScheme == .dark ? Color.white.opacity(0.88) : Color.black.opacity(0.75)

        GeometryReader { geo in
            let w = geo.size.width
            let usedW = max(safeUsed > 0 ? 4 : 0, (safeUsed / 100.0) * w)

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(trackColor)
                    .frame(height: height)

                if usedW > 0 {
                    Capsule()
                        .fill(fillColor.opacity(status == .stale ? 0.68 : 1.0))
                        .frame(width: min(w, usedW), height: height)
                }

                // Vertical pace marker showing where constant burn to 100% at reset sits right now.
                if let frac = elapsedFraction, frac.isFinite, frac > 0.0, frac <= 1.0 {
                    let tickX = max(2, min(w - 2, CGFloat(frac) * w))
                    RoundedRectangle(cornerRadius: 1)
                        .fill(tickColor)
                        .frame(width: 2, height: height + 4)
                        .offset(x: tickX - 1)
                }
            }
            .frame(height: height)
        }
        .frame(height: height)
        .accessibilityLabel(Text("\(Projection.formatPercent(usedPct)) used"))
    }
}
