import UIKit

extension UIApplication {
    /// Key window of the scene in front, for UIKit work
    var activeWindow: UIWindow? {
        (connectedScenes.first { $0.activationState == .foregroundActive } as? UIWindowScene)?.keyWindow
    }
}
