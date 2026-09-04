import AppKit

/// Draws the status item's cup (and temperature, when Kelvin is awake) into a
/// non-template NSImage at a given strength.
enum MenuBarIcon {
    private static let symbolPointSize: CGFloat = 15
    private static let height: CGFloat = 18

    static func render(text: String?, fade: Double) -> NSImage {
        let alpha = 0.3 + 0.7 * max(min(fade, 1), 0)
        let font = NSFont.systemFont(ofSize: 13, weight: .regular)
        let colour = (NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                      ? NSColor.white : NSColor.black)

        let config = NSImage.SymbolConfiguration(pointSize: symbolPointSize, weight: .regular)
        let cup = NSImage(systemSymbolName: "cup.and.saucer", accessibilityDescription: "Kelvin")?
            .withSymbolConfiguration(config)
        let cupSize = cup?.size ?? NSSize(width: 18, height: 16)
        let tintedCup = cup.map { symbol -> NSImage in
            NSImage(size: symbol.size, flipped: false) { rect in
                symbol.draw(in: rect)
                colour.set()
                rect.fill(using: .sourceAtop)
                return true
            }
        }

        var attributes: [NSAttributedString.Key: Any] = [:]
        var textSize = NSSize.zero
        if let text {
            attributes = [.font: font, .foregroundColor: colour.withAlphaComponent(alpha)]
            textSize = (text as NSString).size(withAttributes: attributes)
        }

        let gap: CGFloat = text == nil ? 0 : 3
        let width = cupSize.width + gap + textSize.width
        let image = NSImage(size: NSSize(width: width, height: height), flipped: false) { _ in
            tintedCup?.draw(in: NSRect(x: 0, y: (height - cupSize.height) / 2,
                                 width: cupSize.width, height: cupSize.height),
                      from: .zero, operation: .sourceOver, fraction: alpha)
            if let text {
                (text as NSString).draw(at: NSPoint(x: cupSize.width + gap,
                                                    y: (height - textSize.height) / 2),
                                        withAttributes: attributes)
            }
            return true
        }
        // Non-template: the menu bar leaves our alpha alone.
        image.isTemplate = false
        return image
    }
}

