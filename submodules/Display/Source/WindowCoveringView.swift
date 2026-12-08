import Foundation
import UIKit

open class WindowCoveringView: UIView {
    /// MARK: Swiftgram — when true, this covering view is installed ABOVE
    /// the top presentation context (where the PIN/pattern lock screens
    /// live, via `presentedOverCoveringView`) and hit-tested before it.
    /// The calculator gate sets this: re-gating while a lock screen is
    /// showing must put the calculator over it synchronously, or the
    /// app-switcher snapshot / first foreground frames leak the lock
    /// screen. Default false preserves stock behaviour (AppLock snapshot
    /// below its PIN screen, data-import splash).
    open var coversTopPresentationContext: Bool {
        return false
    }

    open func updateLayout(_ size: CGSize) {
    }
}
