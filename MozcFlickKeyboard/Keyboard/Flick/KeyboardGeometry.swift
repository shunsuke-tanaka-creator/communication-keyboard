// The keyboard's coordinate space is the extension's safe content area.
// Keep these measurements independent of UIKit so they can be tested off-device.
import Foundation

enum KeyboardGeometry {
    /// Neighbouring controls share edges. Only their painted caps are inset.
    static func cap(in bounds: CGRect, compact: Bool) -> CGRect {
        let dx: CGFloat = compact ? 2.5 : 3
        let dy: CGFloat = bounds.height < 46 ? 2.5 : (compact ? 4 : 3)
        return bounds.insetBy(dx: min(bounds.width / 4, dx), dy: min(bounds.height / 4, dy))
    }

    /// A preview must remain in the extension, including for Q/P and in landscape.
    static func preview(key: CGRect, in host: CGRect) -> CGRect {
        let margin = min(2, host.width / 2, host.height / 2)
        let width = min(host.width - margin * 2, min(72, max(50, key.width + 14)))
        let height = min(host.height - margin * 2, min(57, max(42, key.height + 4)))
        let x = min(max(host.minX + margin, key.midX - width / 2), host.maxX - width - margin)
        let y = max(host.minY + margin, key.minY - height + 3)
        return CGRect(x: x, y: min(y, host.maxY - height - margin), width: width, height: height)
    }

    static func guide(key: CGRect, in host: CGRect) -> CGRect {
        let size = min(key.width, key.height * 0.82, 45, host.width / 3, host.height / 3) * 3
        let x = min(max(host.minX, key.midX - size / 2), host.maxX - size)
        let y = min(max(host.minY, key.midY - size / 2), host.maxY - size)
        return CGRect(x: x, y: y, width: size, height: size)
    }

    /// Measured text widths, not character counts: kana, Latin and emoji differ.
    /// Keep one row in the strip; in the expanded list pack rows from the left.
    static func candidateFrames(textWidths: [CGFloat], viewport: CGSize, expanded: Bool)
        -> (frames: [CGRect], contentSize: CGSize) {
        guard !textWidths.isEmpty, viewport.width > 0, viewport.height > 0 else { return ([], .zero) }
        let margin = min(expanded ? 8 : 3, viewport.width / 4)
        let available = viewport.width - 2 * margin
        let slot = expanded ? 52 : floor(available / CGFloat(min(3, textWidths.count)))
        let height: CGFloat = expanded ? 44 : viewport.height
        let spacing: CGFloat = expanded ? 8 : 0
        var x: CGFloat = margin
        var y: CGFloat = expanded ? margin : 0
        var frames: [CGRect] = []
        frames.reserveCapacity(textWidths.count)
        for textWidth in textWidths {
            let width = min(available, max(slot, 44, ceil(textWidth) + 24))
            if expanded && x > margin && x + width > viewport.width - margin {
                x = margin
                y += height + spacing
            }
            frames.append(CGRect(x: x, y: y, width: width, height: height))
            x += width + spacing
        }
        let content = expanded ? CGSize(width: viewport.width, height: y + height + margin)
                               : CGSize(width: max(viewport.width, x + margin), height: height)
        return (frames, content)
    }

    /// Preserve a manual scroll on a redraw. When the focused candidate changes,
    /// move only as far as necessary to show it and clamp after a resize.
    static func candidateOffset(_ offset: CGFloat, viewport: CGFloat, content: CGFloat,
                                revealing range: ClosedRange<CGFloat>? = nil) -> CGFloat {
        var result = offset
        if let range {
            if range.lowerBound < result {
                result = range.lowerBound
            } else if range.upperBound > result + viewport {
                result = min(range.lowerBound, range.upperBound - viewport)
            }
        }
        return min(max(0, result), max(0, content - viewport))
    }
}
