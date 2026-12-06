import AppKit
import SwiftUI

/// The menu bar icon. Normally the plain drive symbol. While Disk Alert keeps the Mac awake it gets a
/// small blue dot; while it keeps it awake even with the lid closed, a closed laptop under the drive
/// with a small green dot.
enum MenuBarIcon {
    enum State: String { case normal, paused, awake, lidClosed = "lid" }

    @ViewBuilder
    static func view(_ state: State) -> some View {
        switch state {
        case .normal: Image(systemName: "externaldrive.fill")
        case .paused: Image(systemName: "externaldrive")
        case .awake: Image(nsImage: awakeImage)
        case .lidClosed: Image(nsImage: lidImage)
        }
    }

    static let dotBlue = NSColor.systemBlue
    static let dotGreen = NSColor.systemGreen

    /// The same drive symbol the menu bar shows by default, at menu bar size.
    private static func drive(_ pointSize: CGFloat) -> NSImage {
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .regular)
        return NSImage(systemSymbolName: "externaldrive.fill", accessibilityDescription: nil)!
            .withSymbolConfiguration(config)!
    }

    /// Draws a symbol in the menu bar's text colour. Called at drawing time, so it follows the menu
    /// bar's light or dark look (which on newer macOS follows the wallpaper, not just Dark Mode).
    private static func fill(_ symbol: NSImage, in rect: NSRect) {
        let tinted = NSImage(size: symbol.size, flipped: false) { r in
            symbol.draw(in: r)
            NSColor.labelColor.withAlphaComponent(1).set()
            r.fill(using: .sourceAtop)
            return true
        }
        tinted.draw(in: rect)
    }

    /// A coloured dot with a thin gap cut around it, so it reads clearly on top of the symbol.
    private static func dot(_ color: NSColor, center: NSPoint, diameter: CGFloat) {
        let gap: CGFloat = 1.5
        let cut = NSRect(x: center.x - diameter / 2 - gap, y: center.y - diameter / 2 - gap,
                         width: diameter + gap * 2, height: diameter + gap * 2)
        NSGraphicsContext.current?.compositingOperation = .destinationOut
        NSBezierPath(ovalIn: cut).fill()
        NSGraphicsContext.current?.compositingOperation = .sourceOver
        color.setFill()
        NSBezierPath(ovalIn: cut.insetBy(dx: gap, dy: gap)).fill()
    }

    /// Drive with a blue dot on its bottom-right corner.
    static let awakeImage: NSImage = {
        let symbol = drive(14)
        let size = NSSize(width: ceil(symbol.size.width) + 3, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            let y = (size.height - symbol.size.height) / 2
            fill(symbol, in: NSRect(x: 0, y: y, width: symbol.size.width, height: symbol.size.height))
            dot(dotBlue, center: NSPoint(x: size.width - 3.5, y: y + 2.5), diameter: 6)
            return true
        }
        image.isTemplate = false
        image.accessibilityDescription = "Disk Alert, keeping the Mac awake"
        return image
    }()

    /// Drive above a closed laptop, with a green dot on the laptop.
    static let lidImage: NSImage = {
        let symbol = drive(11)
        let width = max(ceil(symbol.size.width) + 6, 20)
        let size = NSSize(width: width, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            NSColor.labelColor.withAlphaComponent(1).setFill()
            // Closed laptop seen from the front: the lid, and the base a little wider under it.
            NSBezierPath(roundedRect: NSRect(x: 2, y: 2.5, width: width - 4, height: 2.5), xRadius: 1, yRadius: 1).fill()
            NSBezierPath(roundedRect: NSRect(x: 0, y: 0.5, width: width, height: 1.5), xRadius: 0.75, yRadius: 0.75).fill()
            let x = (width - symbol.size.width) / 2
            fill(symbol, in: NSRect(x: x, y: 6.5, width: symbol.size.width, height: symbol.size.height))
            dot(dotGreen, center: NSPoint(x: width - 3.5, y: 3), diameter: 5.5)
            return true
        }
        image.isTemplate = false
        image.accessibilityDescription = "Disk Alert, keeping the Mac awake with the lid closed"
        return image
    }()
}
