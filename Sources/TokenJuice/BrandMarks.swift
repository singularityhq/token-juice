import AppKit
import SwiftUI
import TokenJuiceCore

/// Renders exact bundled 128×128 brand PNGs from official vector geometry.
struct BrandMarkView: View {
    let provider: ProviderID
    let badgeTag: String?
    var boxSize: CGFloat = 20
    var muted: Bool = false

    @Environment(\.colorScheme) private var colorScheme

    private var resourceName: String {
        switch provider {
        case .claude: return "logo-claude"
        case .codex: return "logo-openai"
        case .antigravity: return "logo-gemini"
        case .vibe: return "logo-mistral"
        case .openCodeGo: return "logo-opencode"
        case .cursor: return "logo-cursor"
        }
    }

    private var isMonochromeTemplate: Bool {
        switch provider {
        case .codex, .openCodeGo, .cursor: return true
        case .claude, .antigravity, .vibe: return false
        }
    }

    private var tileBackground: Color {
        if muted { return Color.secondary.opacity(0.08) }
        switch provider {
        case .claude: return Color(red: 0.85, green: 0.47, blue: 0.34).opacity(0.14)
        case .codex: return colorScheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.06)
        case .antigravity: return Color(red: 0.03, green: 0.56, blue: 0.98).opacity(0.12)
        case .vibe: return Color(red: 1.0, green: 0.48, blue: 0.0).opacity(0.12)
        case .openCodeGo, .cursor: return colorScheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.06)
        }
    }

    private static let resourceBundle: Bundle = {
        // Inside a signed .app bundle, SwiftPM's resource bundle lives under Contents/Resources/
        // so the bundle root stays clean for strict codesign verification.
        if let resURL = Bundle.main.resourceURL?.appendingPathComponent("TokenJuice_TokenJuice.bundle"),
           let bundle = Bundle(url: resURL) {
            return bundle
        }
        return Bundle.module
    }()

    private func loadLogo() -> NSImage? {
        guard let url = Self.resourceBundle.url(forResource: resourceName, withExtension: "png")
                ?? Bundle.main.url(forResource: resourceName, withExtension: "png"),
              let img = NSImage(contentsOf: url) else { return nil }
        img.isTemplate = isMonochromeTemplate
        return img
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            RoundedRectangle(cornerRadius: boxSize * 0.28, style: .continuous)
                .fill(tileBackground)
                .frame(width: boxSize, height: boxSize)
                .overlay {
                    if let nsImg = loadLogo() {
                        Image(nsImage: nsImg)
                            .resizable()
                            .interpolation(.high)
                            .scaledToFit()
                            .foregroundStyle(isMonochromeTemplate ? (colorScheme == .dark ? Color.white : Color(white: 0.08)) : Color.primary)
                            .frame(width: boxSize * 0.68, height: boxSize * 0.68)
                            .opacity(muted ? 0.45 : 1.0)
                            .saturation(muted ? 0 : 1)
                    }
                }

            if let badgeTag, !badgeTag.isEmpty {
                let badgeFontSize: CGFloat = max(6.5, boxSize * 0.27)
                let badgeMinDim: CGFloat = max(10.5, boxSize * 0.42)
                let badgeFg: Color = colorScheme == .dark ? .black : .white
                let badgeBg: Color = colorScheme == .dark ? Color.white.opacity(0.94) : Color(white: 0.12)
                let ringColor: Color = colorScheme == .dark ? Color(red: 0.082, green: 0.098, blue: 0.114) : .white

                Text(badgeTag)
                    .font(.system(size: badgeFontSize, weight: .bold, design: .monospaced))
                    .foregroundStyle(badgeFg)
                    .frame(minWidth: badgeMinDim, minHeight: badgeMinDim)
                    .padding(.horizontal, 1.5)
                    .background(badgeBg)
                    .clipShape(Capsule())
                    .overlay(Capsule().stroke(ringColor, lineWidth: 1.2))
                    .offset(x: 3, y: 2.5)
            }
        }
        .frame(width: boxSize, height: boxSize)
    }
}
