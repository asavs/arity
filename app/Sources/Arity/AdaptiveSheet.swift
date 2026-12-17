import AppKit
import SwiftUI

/// Sizes a sheet to its preferred dimensions, but never larger than the parent
/// window (minus a margin) so content stays reachable on small windows. Forms
/// and scroll views inside the sheet absorb the reduced height.
private struct AdaptiveSheetFrame: ViewModifier {
    let idealWidth: CGFloat
    let idealHeight: CGFloat
    let minWidth: CGFloat
    let minHeight: CGFloat
    @State private var size: CGSize?

    func body(content: Content) -> some View {
        content
            .frame(width: size?.width ?? idealWidth, height: size?.height ?? idealHeight)
            .onAppear { size = fittedSize() }
    }

    private func fittedSize() -> CGSize {
        let parent = NSApp.keyWindow?.sheetParent
            ?? NSApp.mainWindow
            ?? NSApp.windows.first(where: { $0.isVisible && $0.sheetParent != nil })?.sheetParent
            ?? NSApp.windows.first(where: { $0.isVisible && $0.attachedSheet == nil && $0.canBecomeMain })
        let bounds = parent?.frame ?? NSScreen.main?.visibleFrame
            ?? CGRect(x: 0, y: 0, width: idealWidth, height: idealHeight)
        return CGSize(
            width: min(idealWidth, max(minWidth, bounds.width - 48)),
            height: min(idealHeight, max(minHeight, bounds.height - 48))
        )
    }
}

extension View {
    func adaptiveSheetFrame(
        width: CGFloat,
        height: CGFloat,
        minWidth: CGFloat = 420,
        minHeight: CGFloat = 320
    ) -> some View {
        modifier(AdaptiveSheetFrame(
            idealWidth: width,
            idealHeight: height,
            minWidth: minWidth,
            minHeight: minHeight
        ))
    }
}
