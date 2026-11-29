import UIKit

extension UIApplication {
    /// The key window of the scene in front, for UIKit work SwiftUI can't do.
    var activeWindow: UIWindow? {
        (connectedScenes.first { $0.activationState == .foregroundActive } as? UIWindowScene)?.keyWindow
    }
}
