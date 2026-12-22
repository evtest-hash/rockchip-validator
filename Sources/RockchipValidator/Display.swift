import SwiftUI
import ValidationSession

/// How a conclusion looks. Derived from what was concluded rather than from which case it is, so a
/// new case cannot land on a colour that misstates it.
extension Conclusion {
    var glyphName: String {
        switch self {
        case .passed:     return "checkmark.circle.fill"
        case .notPassed:  return "xmark.circle.fill"
        // Measured, not judged: its own glyph, deliberately neither a tick nor a cross.
        case .recordOnly: return "square.text.square"
        case .skipped:    return "slash.circle"
        case .noResult:   return "exclamationmark.triangle.fill"
        }
    }

    var tint: Color {
        switch self {
        case .passed:     return .green
        case .notPassed:  return .red
        case .recordOnly: return .blue
        case .skipped:    return .secondary
        case .noResult:   return .orange
        }
    }
}
