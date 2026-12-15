import AppKit

/// The author chooses a symbol explicitly. The host supplies only its alpha
/// mask, leaving color, theme, layout and actions in the normal card renderer.
@MainActor
enum CardSymbols {
    private static let names = try! NSRegularExpression(
        pattern: #"\bdata-symbol\s*=\s*["']([a-zA-Z0-9][a-zA-Z0-9.-]{0,79})["']"#)

    static let titles = """
        for(const button of document.querySelectorAll('button[data-symbol][aria-label]:not([title])')){
          button.title=button.getAttribute('aria-label');
        }
        """

    static func css(for fragment: String) -> String {
        guard fragment.contains("data-symbol") else { return "" }
        var seen = Set<String>()
        var rules = """
            button[data-symbol][aria-label]:empty{min-width:32px;min-height:32px;padding:6px;vertical-align:middle}
            button[data-symbol][aria-label]:empty::before{content:attr(aria-label)}
            """
        names.enumerateMatches(in: fragment, range: NSRange(fragment.startIndex..., in: fragment)) { match, _, stop in
            guard let match, let range = Range(match.range(at:1), in:fragment) else { return }
            let name = String(fragment[range])
            guard seen.insert(name).inserted else { return }
            if seen.count >= 32 { stop.pointee = true }
            guard let symbol = NSImage(systemSymbolName:name,accessibilityDescription:nil)?
                .withSymbolConfiguration(.init(pointSize:32,weight:.medium)),
                  let data = symbol.tiffRepresentation, let pixels = NSBitmapImageRep(data:data),
                  let png = pixels.representation(using:.png,properties:[:]) else { return }
            rules += """
                button[data-symbol="\(name)"][aria-label]:empty::before{
                  content:'';display:inline-block;width:16px;height:16px;vertical-align:middle;
                  background:currentColor;mask:url(data:image/png;base64,\(png.base64EncodedString())) center/contain no-repeat;
                }
                """
        }
        return rules
    }
}
