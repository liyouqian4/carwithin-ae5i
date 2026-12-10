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
/// 仪表在等确认才发松开帧/下一帧。`TailingConnection` 现已回确认，松开帧已开始出现
/// （日志 a8f663b1/327fb5e1：上/下/SET/BACK 都是按下+松开成对到）；
/// 下面的松开路径按安卓逻辑处理，收到即生效。
/// - 上/下键：每条按下帧发一次动作；按住不放时 App 自己连发（400ms 后开始，
///   每 150ms 一次，最多 30 次，松开即停），可以快速翻页。
/// - `*` 键：短按/双击/长按靠松开帧区分——按下后 450ms 还按着就发长按（Siri），
///   450ms 内松开是点按（配了双击就等 280ms 看第二按）。按住 450ms 出 Siri，
///   点一下是接听/挂断电话（构建 48 起短按改成接听/挂断，退出投屏已由长按 BACK 接管）。
///   依赖松开帧；固件不发松开帧时，点按不发短按、按住 450ms 发长按。
/// - `*` 短按默认是接听/挂断（`.hookSwitch`）；长按是 Siri（`.siri`），双击是播放/暂停。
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
    /// fork 原先默认退出投屏（`.exitCasting`）；构建 48 起改为接听/挂断（`.hookSwitch`）——
    /// 长按 BACK 已能回原生，`*` 退出不再需要；骑车时手机在口袋里，短按接听/挂断最实用。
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
        customShort: .hookSwitch, customDouble: .playPause, customLong: .siri,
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
    /// 上/下键按住连发：首次延迟（点按后按住多久开始连发）。
    private static let repeatInitialDelay: TimeInterval = 0.400
    /// 上/下键按住连发：连发间隔。
    private static let repeatInterval: TimeInterval = 0.150
    /// 上/下键按住连发：单次按住最多连发次数（防失控）。
    private static let repeatMaxCount = 30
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
    /// `*` 键当前是否按着（按下帧到松开帧之间）。固件 1.0.1 在 0x10351 回执后
    /// 会发松开帧，靠它区分“点按”和“按住”，长按 Siri 才有机会触发。
    private var customStarHeld = false
    /// 双击刚触发，紧接着的松开不要再排一次短按。
    private var doubleJustFired = false
    /// 上/下键按住连发的待发任务（松开即取消）。
    private var repeatWork: DispatchWorkItem?
    /// 正在连发的按键 code（只认上/下键）。
    private var repeatCode: Int?
    /// 正在连发的动作。
    private var repeatAction: CarPlayControl?
    /// 本次按住已连发次数。
    private var repeatCount = 0
    private var lastEchoValue: Int?
    private var lastEchoAt: Date?

    /// - Parameters:
    ///   - keyMap: 映射配置，默认 `ZeehoKeyMapConfig.default`（`*` 短按接听/挂断）。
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
            // 松开：上/下键取消按住连发。
            if code == Code.up || code == Code.down { cancelRepeat() }
            return
        }
        // type == 1 或 2：按下。两者在安卓代码里完全等同处理，区别未确认（须实车抓包）。
        // 上/下键：先发一次动作，再启动按住连发（400ms 后开始，每 150ms 一次，
        // 最多 30 次，松开即停）——长按住不放可以快速翻页。其他键每帧只发一次动作。
        if let action = mapPXCButton(code: code) {
            emit(action)
            if code == Code.up || code == Code.down {
                cancelRepeat()
                repeatCode = code
                repeatAction = action
                repeatCount = 0
                scheduleRepeatTick(code: code, action: action, delay: Self.repeatInitialDelay)
            }
            return
        }
        if let knob = repeatableDirection(code: code) { emit(knob); return }
        log(String(format: "未知 PXC 按键 code 0x%04x，已忽略", code))
    }

    /// 上/下键按住连发的下一跳：到时还按着就再发一次动作，并排下一跳；
    /// 松开（cancelRepeat）或满 30 次即停。
    private func scheduleRepeatTick(code: Int, action: CarPlayControl, delay: TimeInterval) {
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard self.repeatCode == code else { return }
            self.repeatCount += 1
            guard self.repeatCount <= Self.repeatMaxCount else { return }
            self.emit(action)
            self.scheduleRepeatTick(code: code, action: action, delay: Self.repeatInterval)
        }
        repeatWork = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func cancelRepeat() {
        repeatWork?.cancel()
        repeatWork = nil
        repeatCode = nil
        repeatAction = nil
        repeatCount = 0
    }

    /// `*` 键三态：短按 / 双击 / 长按。
    ///
    /// 固件 1.0.1 在 0x10351 回执后会发松开帧（type 0），所以短按/长按靠松开帧区分，
    /// 不再靠 280ms 超时先发短按：
    /// - 按下后 450ms 还按着 → 长按动作触发（默认 Siri），松开时不再发短按；
    /// - 450ms 内松开 → 点按：配了双击就等 280ms 看有没有第二按（有则双击，无则短按），
    ///   没配双击就松开即发短按（默认接听/挂断）。
    /// 之前短按在 280ms 先触发、长按永远抢不到，所以长按 Siri 实际不可用；现在按住
    /// 450ms 就出 Siri，点一下是接听/挂断。依赖松开帧：固件不发松开帧时，点按不会发
    /// 短按、按住 450ms 会发长按（兜底）。
    private func handleCustomLeftButton(type: Int) {
        if type != 0 { // 按下
            if singleTapPending, keyMap.customDouble != nil {
                // 已有待执行的单击、且配了双击：立即触发双击，不等窗口。
                cancelSingleTap()
                cancelLongPress()
                longPressFired = false
                customStarHeld = true
                doubleJustFired = true
                if let action = keyMap.customDouble { emit(action) }
            } else {
                // 新的一按：先取消上一按残留的长按计时，再按住计时重新布防。
                cancelLongPress()
                longPressFired = false
                customStarHeld = true
                doubleJustFired = false
                let long = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    // 450ms 时还按着才是长按；已松开（松开时已取消本任务）不会走到这里。
                    guard self.customStarHeld else { return }
                    self.longPressFired = true
                    if let action = self.keyMap.customLong { self.emit(action) }
                }
                longPressWork = long
                queue.asyncAfter(deadline: .now() + Self.customLeftLongDelay, execute: long)
            }
            return
        }
        // 松开（type 0）。
        customStarHeld = false
        cancelLongPress()
        if doubleJustFired {
            // 双击刚触发，紧接着的松开不要再排一次短按。
            doubleJustFired = false
            singleTapPending = false
            return
        }
        if longPressFired {
            // 长按已触发，松开不再发短按。
            longPressFired = false
            singleTapPending = false
            return
        }
        // 450ms 内松开 = 点按。配了双击就等 280ms 看有没有第二按；
        // 没配双击就松开即发短按。
        guard let short = keyMap.customShort else {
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
