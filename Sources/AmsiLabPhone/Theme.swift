import SwiftUI

/// The look of Amsi Lab on the Mac, in the measures of a phone.
enum Theme {
    /// The Mac app's window background in dark (#181818); the system's own in light.
    static let background = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0x18 / 255, alpha: 1) : .systemBackground })
    static let panel = Color(uiColor: .secondarySystemBackground)
    static let line = Color(uiColor: .separator)
}

/// The name as the Mac's sidebar writes it. Snell Roundhand ships with iOS too.
struct Wordmark: View {
    var size: CGFloat = 24

    var body: some View {
        Text(verbatim: "Amsi Lab").font(.custom("SnellRoundhand-Black", size: size)).accessibilityAddTraits(.isHeader)
    }
}

/// A panel as the Mac app draws them: a soft fill, a hairline, a radius of 12.
struct Panel: ViewModifier {
    func body(content: Content) -> some View {
        content.background(Theme.panel, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.line, lineWidth: 0.5))
    }
}

extension View {
    func panel() -> some View { modifier(Panel()) }
}
