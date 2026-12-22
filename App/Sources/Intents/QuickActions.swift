import UIKit
import YTMCore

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
        AppModel.shared.player.leaveJam(endingIn: group)
        AppModel.shared.beginEndingDiscordOnTerminate(in: group)
        // Flush any debounced cookie rotations off the main thread so force-quit from foreground persists them
        let auth = AppModel.shared.api.auth
        group.enter()
        Task.detached(priority: .high) {
            await auth.flush()
            group.leave()
        }
        // A swipe-kill while playing in the background, so Replay keeps its unsaved plays
        AppModel.shared.player.persistSession()
        FileStore.shared.finishSaves(in: group)
        _ = group.wait(timeout: .now() + 1.5)
    }
}

final class SceneDelegate: NSObject, UIWindowSceneDelegate {
    /// A cold launch's action comes with the connection, a kept session's reconnecting too
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        if let item = connectionOptions.shortcutItem { Task { await Self.perform(item) } }
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        AppModel.shared.endDiscordIfPaused()
    }

    func windowScene(_ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem) async -> Bool {
        await Self.perform(shortcutItem)
    }

    @discardableResult
    private static func perform(_ item: UIApplicationShortcutItem) async -> Bool {
        guard let action = AppAction(shortcut: item.type) else { return false }
        await AppModel.shared.performShowingRefusal(action)
        return true
    }
}
