import AppKit

/// The arrow keys scroll a page when no screen reader is running, even after
/// another app has turned on this one's "enhanced user interface".
///
/// AXEnhancedUserInterface is the switch VoiceOver turns on in an app it
/// reads. Computer-use tools that walk an app's accessibility tree turn it on
/// as well, to wake Chromium's and Electron's trees, and leave it on: one
/// snapshot of a Search window from cua-driver did it. WebKit hears the
/// switch (NSApplicationDidChangeAccessibilityEnhancedUserInterfaceNotification,
/// WebProcessPoolCocoa.mm) and from then on gives ↑ ↓ ← → in a page to the
/// screen reader's caret (EventHandler::handleKeyboardSelectionMovementForAccessibility,
/// called first in WebPage::performNonEditingBehaviorForSelector). The key
/// counts as used there, so the page never scrolls, while Page Down and
/// Space, which that path doesn't take, still do. The page still hears the
/// keydown, not cancelled, which is why nothing in the page or in the app's
/// key monitor looked wrong (2026-12-04: ↓ dead on every page; the switch
/// put back off, ↓ scrolled again at once).
///
/// So with VoiceOver and Switch Control both off, the switch is put back off
/// whenever something turns it on. WebKit gives such tools its tree either
/// way, so nothing they read goes missing. With either of them on it is left
/// as it is, and so it is when `keepsEnhancedAccessibility` is set.
@MainActor
enum ArrowKeysScroll {
    static let attribute = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
    static let changed = Notification.Name("NSApplicationDidChangeAccessibilityEnhancedUserInterfaceNotification")
    private static var watching: NSObjectProtocol?
    /// How many times the switch was put back off.
    static var restored = 0

    static func start() {
        guard watching == nil else { return }
        watching = NotificationCenter.default.addObserver(forName: changed, object: nil, queue: .main) { note in
            guard (note.userInfo?[attribute.rawValue] as? NSNumber)?.boolValue == true else { return }
            MainActor.assumeIsolated { settle() }
        }
        settle()
    }

    /// Someone who needs the switch: a screen reader or Switch Control is
    /// on, or the setting says to leave it alone.
    static var wanted: Bool {
        NSWorkspace.shared.isVoiceOverEnabled || NSWorkspace.shared.isSwitchControlEnabled
            || Store.settings.bool(forKey: "keepsEnhancedAccessibility")
    }

    static var on: Bool {
        (NSApp.accessibilityAttributeValue(attribute) as? NSNumber)?.boolValue == true
    }

    static func settle() {
        guard on, !wanted else { return }
        // A turn later: the setter that sent the note is still under us.
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard on, !wanted else { return }
                NSApp.accessibilitySetValue(false, forAttribute: attribute)
                // The web processes take the switch from this note, which a
                // set from inside the app need not send.
                NotificationCenter.default.post(name: changed, object: NSApp, userInfo: [attribute.rawValue: false])
                restored += 1
            }
        }
    }
}
