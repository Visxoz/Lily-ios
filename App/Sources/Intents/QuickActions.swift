import UIKit

/// Home Screen quick actions reach a SwiftUI app only through UIKit's delegates
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }

    func applicationWillTerminate(_ application: UIApplication) {
        let group = DispatchGroup()
        AppModel.shared.beginEndingLyricActivityOnTerminate(in: group)
        AppModel.shared.beginEndingDiscordOnTerminate(in: group)
        _ = group.wait(timeout: .now() + 1.5)
    }
}

final class SceneDelegate: NSObject, UIWindowSceneDelegate {
    /// A cold launch's action comes with the connection, a kept session's reconnecting too
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        if let item = connectionOptions.shortcutItem { Task { await Self.perform(item) } }
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        AppModel.shared.endLyricActivityIfPaused()
        AppModel.shared.endDiscordIfPaused()
    }

    func windowScene(_ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem) async -> Bool {
        await Self.perform(shortcutItem)
    }

    @discardableResult
    private static func perform(_ item: UIApplicationShortcutItem) async -> Bool {
        guard let action = AppAction(shortcut: item.type) else { return false }
        let app = AppModel.shared
        if let refusal = await app.perform(action) { app.showToast(refusal) }
        return true
    }
}
