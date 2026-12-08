import Foundation

/// 车把按键翻译器：ZYNPG_JH 安卓版 `ZeehoKeyTranslator` 的 Swift 移植。
///
/// 来源：`~/workspace/zynpg-key-decoding/KEY_DECODING.md`（APK `com.zynpg.jh` 1.0.3 静态分析）。
/// 常量、code 值、默认映射全部照搬安卓版；只有注入目标不同——安卓注入 CarLife 硬键码，
/// 这里输出 `CarPlayControl`，由调用方接到现有的 `NativeReceiver.press()`（HID / Siri）。
///
/// 关键纠正：按键**不是**走 BLE OBD。BLE FFE0 只传车辆遥测；按键走 Wi-Fi PXC：
/// 控制通道命令 0x10350（JSON `{"code","type"}`）、辅通道 0x20（eventType 4）、0x10490。
/// 输入接在 `TailingConnection`（极核 AE5i 的 PXC 会话，端口 10922 控制 / 10711 辅助 / 10710 视频），
/// **不是** `PxcConnection`（那是春风 CFMOTO 的会话）。
///
/// 实测适配（2026-12-07，固件 AE5_i 1.0.1，日志 CarWithin-diagnostics-db067bfa.txt）：
/// 固件**只发 type 2 按下帧，不发 type 0 松开帧**（整个会话两条 0x10350 都是
/// `{"code":4177,"type":2}`，无 0x10490、无 0x20）。所以：
/// 2026-12-08 补充：连按 3 次只收到第 1 帧——原因是 App 没回 0x10351 收件确认，
/// 仪表在等确认才发松开帧/下一帧。`TailingConnection` 现已回确认，松开帧可能开始出现；
/// 下面的松开路径（type 0）本来就按安卓逻辑写好了，收到即生效。
/// - 每条按下帧就是一次完整按键：上/下/SET/BACK 按帧触发一次，**不启动计时器连发**——
///   否则一次点按会在 400ms 后开始连发、最多多发 30 次。按住连发靠固件重复发按下帧实现。
/// - `*` 键的短按/双击/长按全部按超时兜底：单击动作在 280ms 双击窗口结束时触发，
///   长按动作在 450ms 超时触发；如果固件某天开始发松开帧，松开路径仍按安卓逻辑处理。
/// - 已知局限：固件不发松开帧时，无法区分“点按”和“按住”——按住 `*` 超过 450ms 时，
///   短按动作会在 280ms 先触发，长按动作不再重复触发（一次手势只发一个动作）。
///   默认映射下短按是退出投屏，所以按住 `*` 超过 280ms 也会退出投屏，长按 Siri 只有
///   在 280ms 内没触发短按时才可能——实测中 `*` 要么点一下退出，要么按住 450ms 出 Siri，
///   两者靠按住时长区分，按住超过 280ms 仍会先退出（见下）。
/// - `*` 短按默认是退出投屏（`.exitCasting`）：280ms 双击窗口一过就触发；
///   想按 Siri 要按住 450ms——但 280ms 时短按已先触发退出，所以默认映射下
///   长按 Siri 实际上很难触发（除非先双击再按住）。这是单帧超时兜底的固有限制，
///   不是 bug；要 Siri 请点控制栏的 Siri 按钮或用 CarPlay 里的 Siri。
enum ZeehoKeyEvent {
    /// PXC 控制通道 0x10350：type 0 = 松开，1 或 2 = 按下（两者等同处理）。
    case pxcButton(code: Int, type: Int)
    /// PXC 辅助通道 0x20，eventType == 4 时的 keyValue。
    case systemKey(Int)
    /// PXC 控制通道 0x10490（SwitchFront）。
    case switchFront
}

/// 按键映射配置：与安卓 `ZeehoKeyMapConfig` 的 7 个字段一一对应。
/// `nil` = 无动作（安卓的 NONE，以及 iOS 上没有对应项的 OPEN_APP_MARKET / TOGGLE_ULTRA_CLUSTER）。
struct ZeehoKeyMapConfig: Codable, Equatable {
    /// `*` 键短按。安卓默认 OPEN_APP_MARKET（应用内市场，iOS 无对应项）；
    /// fork 默认改为退出投屏（`.exitCasting`，大退回仪表原生界面）。
    var customShort: CarPlayControl?
    /// `*` 键双击。默认 PLAY_PAUSE。
    var customDouble: CarPlayControl?
    /// `*` 键长按。安卓默认 VOICE_ASSISTANT → fork 的 `.siri`。
    var customLong: CarPlayControl?
    /// ▲ 上键。默认 KNOB_PREVIOUS。
    var upAction: CarPlayControl?
    /// ▼ 下键。默认 KNOB_NEXT。
    var downAction: CarPlayControl?
    /// SET 确认键。默认 SELECT。
    var setAction: CarPlayControl?
    /// BACK 返回键。默认 BACK。
    var backAction: CarPlayControl?

    static let `default` = ZeehoKeyMapConfig(
        customShort: .exitCasting, customDouble: .playPause, customLong: .siri,
        upAction: .knobPrevious, downAction: .knobNext,
        setAction: .select, backAction: .back)

    /// 与安卓相同的持久化键名（安卓存在 SharedPreferences `"zynpg_keymap_prefs"`）。
    static let userDefaultsKey = "zeehoKeyMapConfigV2"

    static func load() -> ZeehoKeyMapConfig {
        guard let data = UserDefaults.standard.data(forKey: userDefaultsKey),
              let decoded = try? JSONDecoder().decode(ZeehoKeyMapConfig.self, from: data) else {
            return .default
        }
        return decoded
    }

    func save() {
        guard let data = try? JSONEncoder().encode(self) else { return }
        UserDefaults.standard.set(data, forKey: Self.userDefaultsKey)
    }
}

final class ZeehoKeyTranslator {
    // MARK: - 常量（全部照搬安卓版，单位见名）

    /// `*` 键长按判定时间。
    private static let customLeftLongDelay: TimeInterval = 0.450
    /// `*` 键双击等待窗口。
    private static let doubleTapWindow: TimeInterval = 0.280
    /// SystemKey / SwitchFront 回声抑制窗口（秒）。
    private static let echoWindow: TimeInterval = 0.55

    // MARK: - PXC code（字节码已核对；见 KEY_DECODING.md §2）

    private enum Code {
        static let customStar = 0x1030   // 4144 `*` 自定义键
        static let up = 0x1050           // 4176 ▲
        static let down = 0x1051         // 4177 ▼
        static let back = 0x0414         // 1044 BACK
        static let set = 0x1070          // 4208 SET
        static let knobPrevious = 0x1090 // 4240 旋钮上一项
        static let knobNext = 0x1091     // 4241 旋钮下一项
    }

    private let queue = DispatchQueue(label: "com.carwithin.zeeho.keys")
    private var keyMap: ZeehoKeyMapConfig
    /// 翻译结果的出口：调用方接到 `NativeReceiver.press()`。
    private let onControl: (CarPlayControl) -> Void
    private let log: (String) -> Void

    private var longPressWork: DispatchWorkItem?
    private var singleTapWork: DispatchWorkItem?
    private var longPressFired = false
    private var singleTapPending = false
    /// 280ms 窗口内短按动作已触发。固件不发松开帧时，一次手势只发一个动作：
    /// 短按先触发后，长按不再重复触发。
    private var shortFired = false
    private var lastEchoValue: Int?
    private var lastEchoAt: Date?

    /// - Parameters:
    ///   - keyMap: 映射配置，默认用安卓的默认值（`*` 短按退出投屏，见 `ZeehoKeyMapConfig.default`）。
    ///   - onControl: 翻译出的动作，调用方直接转给 `NativeReceiver.press()`。
    ///   - log: 诊断日志（未知键、回声抑制等），建议接到现有的 onLog。
    init(keyMap: ZeehoKeyMapConfig = .load(),
         onControl: @escaping (CarPlayControl) -> Void,
         log: @escaping (String) -> Void = { _ in }) {
        self.keyMap = keyMap
        self.onControl = onControl
        self.log = log
    }

    func updateKeyMap(_ keyMap: ZeehoKeyMapConfig) {
        queue.async { [self] in self.keyMap = keyMap }
    }

    // MARK: - 入口

    func handle(_ event: ZeehoKeyEvent) {
        queue.async { [self] in
            switch event {
            case .pxcButton(let code, let type):
                handlePXCButton(code: code, type: type)
            case .systemKey(let value):
                // 辅助通道常把一次按键发成“按下 + 松开”两帧，同值 0.55 秒内再到视为回声，丢弃。
                if suppressEchoIfDuplicate(value: value) { return }
                if let action = mapSystemKey(value) { emit(action) }
                else { log("未知 SystemKey \(value)，已忽略") }
            case .switchFront:
                if suppressEchoIfDuplicate(value: -1) { return }
                emit(.home)
            }
        }
    }

    // MARK: - PXC 按键

    private func handlePXCButton(code: Int, type: Int) {
        if code == Code.customStar { handleCustomLeftButton(type: type); return }
        if type == 0 {
            // 松开：固件 AE5_i 1.0.1 实测不发这一帧；收到时无需处理
            // （上/下键不启动计时器连发，见下）。
            return
        }
        // type == 1 或 2：按下。两者在安卓代码里完全等同处理，区别未确认（须实车抓包）。
        // 固件只发单帧按下、无松开帧，所以每帧只发一次动作，不启动计时器连发——
        // 否则一次点按会在 400ms 后开始连发、最多多发 30 次。
        // 按住连发靠固件重复发按下帧实现（每帧一次，与安卓的连发效果一致）。
        if let action = mapPXCButton(code: code) { emit(action); return }
        if let knob = repeatableDirection(code: code) { emit(knob); return }
        log(String(format: "未知 PXC 按键 code 0x%04x，已忽略", code))
    }

    /// `*` 键三态：短按 / 双击 / 长按。
    ///
    /// 固件 AE5_i 1.0.1 只发按下帧、无松开帧，所以短按/长按全部按超时兜底：
    /// - 按下后 280ms 内再按一次 → 双击，立即触发；
    /// - 按下后 280ms 无第二按 → 短按动作触发（默认无动作）；
    /// - 按下后 450ms 无第二按 → 长按动作触发（默认 Siri）。
    /// 如果固件某天开始发松开帧，松开路径仍按安卓逻辑处理（松开时立即结算短按）。
    private func handleCustomLeftButton(type: Int) {
        if type != 0 { // 按下
            if singleTapPending, keyMap.customDouble != nil {
                // 已有待执行的单击、且配了双击：立即触发双击，不等窗口。
                cancelSingleTap()
                cancelLongPress()
                longPressFired = false
                shortFired = false
                if let action = keyMap.customDouble { emit(action) }
            } else {
                // 新的一按：先取消上一按残留的长按计时（否则它会在 450ms 误触发），
                // 再按超时兜底重新布防。
                cancelLongPress()
                longPressFired = false
                shortFired = false
                singleTapPending = true
                let single = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.singleTapPending = false
                    if !self.longPressFired, let short = self.keyMap.customShort {
                        self.shortFired = true
                        self.emit(short)
                    }
                }
                singleTapWork = single
                queue.asyncAfter(deadline: .now() + Self.doubleTapWindow, execute: single)
                let long = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    // 一次手势只发一个动作：短按已触发时，不再发长按。
                    guard !self.shortFired else { return }
                    self.longPressFired = true
                    if let action = self.keyMap.customLong { self.emit(action) }
                }
                longPressWork = long
                queue.asyncAfter(deadline: .now() + Self.customLeftLongDelay, execute: long)
            }
            return
        }
        // 松开（type 0）：固件 1.0.1 实测不发；收到时按安卓逻辑处理。
        if longPressFired { singleTapPending = false; return }
        cancelLongPress()
        cancelSingleTap()
        shortFired = false
        guard let short = keyMap.customShort else {
            // 短按无动作（默认：安卓的 OPEN_APP_MARKET 在 iOS 无对应项）。
            // 但若配了双击，仍需等窗口来判断是不是双击——无短按动作时直接不等。
            if keyMap.customDouble == nil { return }
            scheduleSingleTapIfNeeded()
            return
        }
        if keyMap.customDouble != nil {
            singleTapPending = true
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.singleTapPending = false
                self.emit(short)
            }
            singleTapWork = work
            queue.asyncAfter(deadline: .now() + Self.doubleTapWindow, execute: work)
        } else {
            emit(short)
        }
    }

    private func scheduleSingleTapIfNeeded() {
        // 短按无动作、但配了双击：等窗口只是为了消耗掉这次单击，避免它被误判为双击的一半。
        singleTapPending = true
        let work = DispatchWorkItem { [weak self] in self?.singleTapPending = false }
        singleTapWork = work
        queue.asyncAfter(deadline: .now() + Self.doubleTapWindow, execute: work)
    }

    private func cancelSingleTap() {
        singleTapWork?.cancel(); singleTapWork = nil
        singleTapPending = false
    }

    private func cancelLongPress() {
        longPressWork?.cancel(); longPressWork = nil
    }

    // MARK: - 回声抑制（只用于 SystemKey / SwitchFront）

    private func suppressEchoIfDuplicate(value: Int) -> Bool {
        let now = Date()
        defer { lastEchoValue = value; lastEchoAt = now }
        guard let lastValue = lastEchoValue, let lastAt = lastEchoAt,
              lastValue == value, now.timeIntervalSince(lastAt) < Self.echoWindow else { return false }
        log("已抑制配对松开回声（值 \(value)）")
        return true
    }

    // MARK: - 映射表（PXC code → CarPlayControl）

    /// 上/下/返回/确认走可配置的映射；其余 code 走固定映射；未知 code 返回 nil。
    private func mapPXCButton(code: Int) -> CarPlayControl? {
        switch code {
        case Code.up: return keyMap.upAction
        case Code.down: return keyMap.downAction
        case Code.back: return keyMap.backAction
        case Code.set: return keyMap.setAction
        case 0x0412, 0x1010, 0x1040, 0x1080: return .home   // 1042 / 4112 / 4160 / 4224
        case 0x1020: return .back                          // 4128
        case 0x1060: return .select                         // 4192
        case 0x1041: return .next                           // 4161 下一曲
        case 0x1042: return .previous                       // 4162 上一曲
        case 0x1043, 0x1047: return .playPause              // 4163 / 4167
        case 0x1092, 0x10A2: return .hookSwitch             // 4242 / 4258 摘挂机
        default: return nil
        }
    }

    /// 旋钮方向键（不在 mapPXCButton 内）：4240 → 上一项，4241 → 下一项。
    /// 固件只发单帧按下，不做计时器连发（与上/下键同理）。
    private func repeatableDirection(code: Int) -> CarPlayControl? {
        switch code {
        case Code.knobPrevious: return .knobPrevious
        case Code.knobNext: return .knobNext
        default: return nil
        }
    }

    /// SystemKey 通道只认这两个值。
    private func mapSystemKey(_ value: Int) -> CarPlayControl? {
        switch value {
        case 0x0412: return .home       // 1042
        case 0x0414: return keyMap.backAction // 1044
        default: return nil
        }
    }

    private func emit(_ action: CarPlayControl) {
        // onControl 由调用方接到 NativeReceiver.press()；press() 自己会切到它的队列。
        onControl(action)
    }
}
