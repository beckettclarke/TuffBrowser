#if canImport(AppKit)
import AppKit

extension NSImage {
    /// The tab icon of a kind of file: a symbol in the middle of a square. Tab icons are drawn into a square wherever they
    /// show, as websites' are, which would stretch a symbol that is wider than it is tall.
    static func fileIcon(_ symbol: String, label: String, color: NSColor) -> NSImage {
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold).applying(.init(paletteColors: [color]))
        guard let image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?.withSymbolConfiguration(config) else { return NSImage() }
        let side = max(image.size.width, image.size.height)
        let icon = NSImage(size: NSSize(width: side, height: side), flipped: false) { square in
            image.draw(in: NSRect(x: (square.width - image.size.width) / 2, y: (square.height - image.size.height) / 2,
                                  width: image.size.width, height: image.size.height))
            return true
        }
        icon.accessibilityDescription = label
        return icon
    }
}
#endif
