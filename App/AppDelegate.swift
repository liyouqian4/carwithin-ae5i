import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        // 蓝牙唤醒的 central 必须在启动时尽早建好：系统因蓝牙事件冷启动 App 时，
        // 只有这样才能收到 willRestoreState，把恢复的蓝牙对象交回来。
        // 界面还没建好时到的唤醒事件会排队，SceneDelegate 接上后补发。
        ZeehoBLEWake.shared.start()
        return true
    }

    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: "Receiver", sessionRole: connectingSceneSession.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private weak var receiverViewController: ReceiverViewController?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        let receiverViewController = ReceiverViewController()
        let navigation = UINavigationController(rootViewController: receiverViewController)
        let appearance = UINavigationBarAppearance()
        appearance.configureWithDefaultBackground()
        appearance.titleTextAttributes = [.foregroundColor: UIColor.label]
        navigation.navigationBar.standardAppearance = appearance
        navigation.navigationBar.scrollEdgeAppearance = appearance
        navigation.navigationBar.tintColor = .systemBlue
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        self.window = window
        self.receiverViewController = receiverViewController
        // 蓝牙唤醒回调：App 在后台被蓝牙叫起来、界面刚建好时接上；
        // 冷启动恢复时先到的唤醒事件已在 ZeehoBLEWake 里排队，这里补发。
        ZeehoBLEWake.shared.onLog = { [weak receiverViewController] message in
            receiverViewController?.logExternal(message)
        }
        ZeehoBLEWake.shared.onWake = { [weak receiverViewController] in
            receiverViewController?.handleBLEWake()
        }
        ZeehoBLEWake.shared.drainPendingWake()
        // 快捷指令 URL 冷启动：zeeho-carplay://start。等启动流程走完再执行。
        if connectionOptions.urlContexts.contains(where: { $0.url.scheme == "zeeho-carplay" }) {
            DispatchQueue.main.async { [weak receiverViewController] in
                receiverViewController?.requestStartFromURL()
            }
        }
    }

    /// 快捷指令“打开 URL”动作：zeeho-carplay://start。
    /// 只认本 App 的 scheme 和 start 路径，其他 URL 一律忽略。
    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        guard URLContexts.contains(where: { $0.url.scheme == "zeeho-carplay" && $0.url.host == "start" }) else { return }
        receiverViewController?.requestStartFromURL()
    }
}
