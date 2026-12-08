import AppIntents
import Foundation

/// 快捷指令动作“启动极核 CarPlay”：配好 iOS 快捷指令自动化
///（连接车机蓝牙时 → 运行此 Intent，或打开 URL zeeho-carplay://start）后，
///即使 App 被系统强杀，上车连蓝牙也能前台拉起。
///
/// 执行时 App 会被打开（openAppWhenRun）；真正的启动由 App 前台接手
///（ZeehoBLEWake 的通知 + UserDefaults 标记，ReceiverViewController 消费）。
/// 这层只负责把“启动”这个请求递进 App，不直接碰投屏会话。
struct StartZeehoCarPlayIntent: AppIntent {
    static var title: LocalizedStringResource = "启动极核 CarPlay"
    static var description = IntentDescription("启动极核 CarPlay，连接仪表开始投屏。")
    static var openAppWhenRun: Bool = true

    func perform() async throws -> some IntentResult {
        ZeehoBLEWake.shared.requestStartFromIntent()
        return .result()
    }
}

/// 让 Intent 出现在快捷指令的动作列表里。
struct ZeehoAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: StartZeehoCarPlayIntent(),
                    phrases: ["用 ${applicationName} 启动投屏"],
                    shortTitle: "启动极核 CarPlay",
                    systemImageName: "car.fill")
    }
}
