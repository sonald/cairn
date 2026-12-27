import AppKit

extension NSView {
    /// Self-test visibility: in a window, not hidden, non-empty, and at least
    /// partly inside the window's content view.
    var selfTestIsVisibleInWindow: Bool {
        guard let window, let contentView = window.contentView,
              !isHiddenOrHasHiddenAncestor,
              bounds.width > 0, bounds.height > 0
        else { return false }
        let frameInWindow = convert(bounds, to: nil)
        let contentFrameInWindow = contentView.convert(contentView.bounds, to: nil)
        let visibleFrame = frameInWindow.intersection(contentFrameInWindow)
        return visibleFrame.width > 0 && visibleFrame.height > 0
    }

    /// What assistive tools read of the view.
    var selfTestAccessibility: (label: String, value: String, role: String, valueSettable: Bool) {
        (
            accessibilityLabel() ?? "",
            accessibilityValue() as? String ?? "",
            accessibilityRole()?.rawValue ?? "",
            isAccessibilitySelectorAllowed(NSSelectorFromString("setAccessibilityValue:"))
        )
    }
}

extension NSRect {
    /// Both frames have a width and share no point.
    func selfTestIsApart(from other: NSRect) -> Bool {
        width > 0 && other.width > 0 && intersection(other).isEmpty
    }
}

extension NSEvent {
    static func selfTestKeyDown(
        _ characters: String, code: UInt16 = 0, modifiers: ModifierFlags = [], in window: NSWindow?
    ) -> NSEvent? {
        keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
            windowNumber: window?.windowNumber ?? 0, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code
        )
    }
}
