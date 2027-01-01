import CoreGraphics

/// Keeps one pill slot for both hover states. Only the glass within it expands.
struct MiniPlayerStashLayout {
    let scale: CGFloat
    var compactWidth: CGFloat { 36 * scale }
    var height: CGFloat { 70 * scale }
    var width: CGFloat { 58 * scale }
    var size: CGSize { CGSize(width: width, height: height) }
    let gap: CGFloat = 8
    let inset: CGFloat = 8

    func parkedTab(on screen: CGRect, centeredAt y: CGFloat, edge: PopOutStashEdge) -> CGRect {
        let x = edge == .left ? screen.minX + inset : screen.maxX - inset - width
        let minY = screen.minY + inset
        let maxY = max(minY, screen.maxY - inset - height)
        return CGRect(x: x, y: min(maxY, max(minY, y - height / 2)), width: width, height: height)
    }

    /// Pull the hidden card out one-to-one at either edge. Across the middle the
    /// card follows the grip, so the pill can change sides without a visible jump.
    func pull(from tab: CGRect, edge: PopOutStashEdge, delta: CGPoint, on screen: CGRect,
              bodySize: CGSize) -> (stage: CGRect, edge: PopOutStashEdge, progress: CGFloat) {
        let margin = inset + compactWidth / 2
        let startX = edge == .left ? tab.minX + compactWidth / 2 : tab.maxX - compactWidth / 2
        let x = min(screen.maxX - margin, max(screen.minX + margin, startX + delta.x))
        let side: PopOutStashEdge = x < screen.midX ? .left : .right
        let distance = min(x - screen.minX, screen.maxX - x) - margin
        let fadeEnd = min(bodySize.width * 1.5, screen.width / 2 - margin)
        let fadeStart = min(bodySize.width / 2, fadeEnd / 2)
        let t = min(1, max(0, (fadeEnd - distance) / max(1, fadeEnd - fadeStart)))
        let progress = t * t * (3 - 2 * t)
        let offset = (bodySize.width / 2 + gap + compactWidth / 2) * progress
        let y = parkedTab(on: screen, centeredAt: tab.midY + delta.y, edge: side).midY
        let centerX = x + (side == .left ? -offset : offset)
        let body = CGRect(x: centerX - bodySize.width / 2, y: y - bodySize.height / 2,
                          width: bodySize.width, height: bodySize.height)
        return (stage(aroundBody: body, edge: side), side, progress)
    }

    /// A fixed-size canvas shared by both endpoints of a stash or restore spring.
    func stage(aroundBody body: CGRect, edge: PopOutStashEdge) -> CGRect {
        let stageHeight = max(height, body.height)
        let x = edge == .left ? body.minX : body.minX - width - gap
        return CGRect(x: x, y: body.midY - stageHeight / 2, width: body.width + width + gap, height: stageHeight)
    }

    func stage(aroundTab tab: CGRect, bodySize: CGSize, edge: PopOutStashEdge) -> CGRect {
        let stageHeight = max(height, bodySize.height)
        let x = edge == .left ? tab.minX - bodySize.width - gap : tab.minX
        return CGRect(x: x, y: tab.midY - stageHeight / 2, width: bodySize.width + width + gap, height: stageHeight)
    }
}
