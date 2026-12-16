import Foundation

/// A color parsed from a CSS computed-style string, components in 0…1.
public struct CSSColor: Equatable {
    public var red: Double
    public var green: Double
    public var blue: Double
    public var alpha: Double

    public init(red: Double, green: Double, blue: Double, alpha: Double = 1) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    /// Relative luminance (WCAG), used to pick a light or dark window appearance.
    public var luminance: Double {
        func lin(_ c: Double) -> Double { c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        return 0.2126 * lin(red) + 0.7152 * lin(green) + 0.0722 * lin(blue)
    }

    public var isDark: Bool { luminance < 0.18 }

    /// Parses `rgb(1, 2, 3)`, `rgba(1, 2, 3, 0.5)`, `rgb(1 2 3 / 50%)` and `#rgb` / `#rrggbb`.
    public static func parse(_ string: String) -> CSSColor? {
        let s = string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if s.hasPrefix("#") { return parseHex(String(s.dropFirst())) }
        guard s.hasPrefix("rgb"), let open = s.firstIndex(of: "("), let close = s.lastIndex(of: ")") else { return nil }
        let body = s[s.index(after: open)..<close]
        let tokens = body
            .replacingOccurrences(of: "/", with: " ")
            .replacingOccurrences(of: ",", with: " ")
            .split(separator: " ")
            .map(String.init)
        guard tokens.count == 3 || tokens.count == 4 else { return nil }

        func channel(_ t: String) -> Double? {
            if t.hasSuffix("%"), let v = Double(t.dropLast()) { return min(max(v / 100, 0), 1) }
            guard let v = Double(t) else { return nil }
            return min(max(v / 255, 0), 1)
        }
        func alpha(_ t: String) -> Double? {
            if t.hasSuffix("%"), let v = Double(t.dropLast()) { return min(max(v / 100, 0), 1) }
            guard let v = Double(t) else { return nil }
            return min(max(v, 0), 1)
        }
        guard let r = channel(tokens[0]), let g = channel(tokens[1]), let b = channel(tokens[2]) else { return nil }
        let a = tokens.count == 4 ? alpha(tokens[3]) : 1
        guard let a else { return nil }
        return CSSColor(red: r, green: g, blue: b, alpha: a)
    }

    static func parseHex(_ hex: String) -> CSSColor? {
        var h = hex
        if h.count == 3 { h = h.map { "\($0)\($0)" }.joined() }
        guard h.count == 6, let v = UInt32(h, radix: 16) else { return nil }
        return CSSColor(
            red: Double((v >> 16) & 0xFF) / 255,
            green: Double((v >> 8) & 0xFF) / 255,
            blue: Double(v & 0xFF) / 255
        )
    }
}
