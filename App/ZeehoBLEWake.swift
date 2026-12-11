import CoreBluetooth
import Foundation
import UserNotifications

/// 车机蓝牙自动唤醒：绑定车机 BLE（CFMOTO-1332 或 ZEEHO-b73faa）后，上车蓝牙一连，
/// iOS 在后台把 App 叫起来，自动切车机 Wi-Fi、启动投屏，不用掏手机。
///
/// 机制（iOS CoreBluetooth 后台状态恢复）：
/// - App 启动时（`AppDelegate.application(_:didFinishLaunchingWithOptions:)`）就建一个
///   带 restore identifier 的 central；系统因蓝牙事件冷启动 App 时，
///   `centralManager(_:willRestoreState:)` 会把恢复的蓝牙对象交回来。
/// - 绑定后保持一个待连接（pending connect）：车子断电蓝牙断开时重发连接请求，
///   车子通电一广播就自动连上，`didConnect` 即唤醒事件。
/// - 强杀后台（用户划掉 App）后 iOS 不再为蓝牙事件拉起 App，这是系统限制，
///   只能靠快捷指令自动化兜底（见 `ZeehoStartIntent.swift` 的 URL Scheme / App Intent）。
/// - 经典蓝牙（系统蓝牙音频/免提）触发没做：iOS 没有干净的系统 API 告诉 App
///   “某台经典蓝牙设备连上了”，只有 AVAudioSession 音频路由变化——那是任何
///   音频设备切换都会触发的信号，分辨不出是不是车机，也唤不醒被结束的 App。
///
/// 只存蓝牙标识（peripheral identifier + 名字），不存任何密码；唤醒时不碰密码，
/// iOS 首次加入后已记住车机 Wi-Fi，唤醒时只查当前 Wi-Fi 名，等自动加入。
final class ZeehoBLEWake: NSObject, CBCentralManagerDelegate {
    static let shared = ZeehoBLEWake()

    /// CoreBluetooth 状态恢复标识：创建 central 时传这个，冷启动才能收到 willRestoreState。
    static let restoreIdentifier = "zeeho-ble-wake"
    /// 车机蓝牙名前缀：CFMOTO- 是加密蓝牙钥匙（1332），ZEEHO- 是音乐蓝牙的 BLE 一侧（b73faa）。
    /// 原作者 App 实测绑的是 ZEEHO-b73faa（日志 19:31:30–31：绑定后连接即触发唤醒）；
    /// 1332 被系统占着、不广播，扫描页经常看不到，b73faa 看得见、连得上，更可靠。
    /// 唤醒只要“连上”这个事件，不读数据，所以两台都能当唤醒源；已绑 1332 的不用重绑。
    static let bikeNamePrefixes = ["CFMOTO-", "ZEEHO-"]
    /// 极核 BLE telemetry service（ZYNPG APK 反编译结论；广播里是否带它尚未真机确认）。
    static let zeehoService = CBUUID(string: "FFE0")
    /// ZEEHO-b73faa 的 BLE 数据服务（nRF 实测连上后可见；广播里是 BCBC）。
    /// 已连上的 b73faa 靠它找回——不广播时扫描看不到。
    static let zeehoMusicService = CBUUID(string: "0000B555-D6D8-C7EC-BDF0-EAB1BFC6BCBC")
    /// 断开多久后的一次重连算“新的一程”（车子断电重开）：短于此时长的重连视为瞬断，
    /// 不清除“用户已退出”抑制。启发值，未真机验证。
    static let freshWakeDisconnectSeconds: TimeInterval = 30

    /// App Intent / 快捷指令要求启动的通知（进程内投递；跨进程时另有 UserDefaults 标记）。
    static let startRequestedNotification = Notification.Name("ZeehoBLEWakeStartRequested")

    // MARK: - UserDefaults（只存标识和开关，不存密码）

    private static let enabledKey = "zeehoBLEWakeEnabled"
    private static let boundIdentifierKey = "zeehoBLEWakePeripheralIdentifier"
    private static let boundNameKey = "zeehoBLEWakePeripheralName"
    private static let userExitedKey = "zeehoUserExitedCasting"
    private static let lastDisconnectKey = "zeehoBLEWakeLastDisconnect"
    private static let externalStartKey = "zeehoExternalStartRequested"

    static var isEnabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }
    static func setEnabled(_ enabled: Bool) { UserDefaults.standard.set(enabled, forKey: enabledKey) }

    static var boundName: String? { UserDefaults.standard.string(forKey: boundNameKey) }
    static var boundIdentifier: UUID? {
        guard let raw = UserDefaults.standard.string(forKey: boundIdentifierKey) else { return nil }
        return UUID(uuidString: raw)
    }

    /// 用户按 `*` 退出投屏后置位：蓝牙唤醒不再自动启动，直到手动点启动 /
    /// 待命模式按 SET / 新的一程的蓝牙唤醒（车子断电重开）。
    static var userExitedCasting: Bool { UserDefaults.standard.bool(forKey: userExitedKey) }
    static func setUserExited() { UserDefaults.standard.set(true, forKey: userExitedKey) }
    static func clearUserExited() { UserDefaults.standard.removeObject(forKey: userExitedKey) }

    /// App Intent / 快捷指令要求启动（跨进程时走这个标记，App 回到前台时消费）。
    static var externalStartRequested: Bool {
        get { UserDefaults.standard.bool(forKey: externalStartKey) }
        set { UserDefaults.standard.set(newValue, forKey: externalStartKey) }
    }

    // MARK: - 回调（界面层接上，主线程调用）

    /// 唤醒事件：车机蓝牙连上。界面还没建好时事件会排队（见 pendingWake）。
    var onWake: (() -> Void)?
    /// 诊断日志出口；未接上时直接写文件日志 + NSLog。
    var onLog: ((String) -> Void)?
    /// 扫描结果变化时调用（扫描页刷新用）。
    var onScanResults: (() -> Void)?

    struct DiscoveredDevice: Equatable {
        let identifier: UUID
        let name: String
        let rssi: Int
        /// 已在系统层连上（如 ZEEHO App 连着），不用等广播。
        let alreadyConnected: Bool
    }
    private(set) var discoveredDevices: [DiscoveredDevice] = []
    private(set) var isScanning = false

    private var central: CBCentralManager?
    private var boundPeripheral: CBPeripheral?
    private var pendingConnect = false
    private var pendingWake = false
    private var scanPeripherals: [UUID: CBPeripheral] = [:]
    private var disconnectingByUs = false

    // MARK: - 启动

    /// App 启动时尽早调用：建 central，系统冷启动恢复时才能收到 willRestoreState。
    func start() {
        guard central == nil else { return }
        central = CBCentralManager(delegate: self, queue: .main,
            options: [CBCentralManagerOptionRestoreIdentifierKey: Self.restoreIdentifier])
    }

    /// 总开关变化时调用：开 = 申请通知权限并开始连接已绑定设备；
    /// 关 = 停扫描、断开本 App 的蓝牙连接（绑定保留，重开不用再扫）。
    func setWakeEnabled(_ enabled: Bool) {
        Self.setEnabled(enabled)
        if enabled {
            requestNotificationAuthorization()
            if central?.state == .poweredOn { connectBound() }
            // central 未就绪时，centralManagerDidUpdateState 里会接上。
        } else {
            stopScan()
            if let peripheral = boundPeripheral, peripheral.state == .connected {
                disconnectingByUs = true
                central?.cancelPeripheralConnection(peripheral)
            }
            pendingConnect = false
            log(CWL("已关闭车机蓝牙自动唤醒"))
        }
    }

    /// 界面建好后调用：把排队中的唤醒事件补发掉。
    func drainPendingWake() {
        guard pendingWake else { return }
        pendingWake = false
        onWake?()
    }

    // MARK: - 绑定 / 扫描

    func startScan() {
        guard let central, central.state == .poweredOn else {
            log(CWL("蓝牙未就绪，无法扫描"))
            return
        }
        discoveredDevices = []
        scanPeripherals = [:]
        // 系统层已连上的（如 ZEEHO App 连着）：车机可能已停广播，用 retrieveConnectedPeripherals 找。
        for peripheral in central.retrieveConnectedPeripherals(withServices: [Self.zeehoService, Self.zeehoMusicService]) {
            addDiscovered(peripheral, rssi: 0, alreadyConnected: true, advertisedName: nil)
        }
        central.scanForPeripherals(withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        isScanning = true
        onScanResults?()
        log(CWL("开始扫描车机蓝牙…"))
    }

    func stopScan() {
        central?.stopScan()
        if isScanning { isScanning = false; onScanResults?() }
    }

    /// 绑定扫描到的设备：只存 identifier + 名字，不存密码；绑完直接连。
    func bind(identifier: UUID) {
        guard let peripheral = scanPeripherals[identifier] else { return }
        let name = discoveredDevices.first(where: { $0.identifier == identifier })?.name
            ?? peripheral.name ?? CWL("车机蓝牙")
        UserDefaults.standard.set(identifier.uuidString, forKey: Self.boundIdentifierKey)
        UserDefaults.standard.set(name, forKey: Self.boundNameKey)
        boundPeripheral = peripheral
        stopScan()
        log(CWL("已绑定车机蓝牙：{1}（只存标识，不存任何密码）", [String(describing: name)]))
        guard Self.isEnabled else { return }
        if peripheral.state == .connected {
            // 绑的就是当前已连上的设备：当作一次新的唤醒事件。
            fireWakeEvent(fresh: true)
        } else {
            pendingConnect = true
            central?.connect(peripheral, options: nil)
        }
    }

    func unbind() {
        if let peripheral = boundPeripheral, peripheral.state == .connected {
            disconnectingByUs = true
            central?.cancelPeripheralConnection(peripheral)
        }
        boundPeripheral = nil
        pendingConnect = false
        UserDefaults.standard.removeObject(forKey: Self.boundIdentifierKey)
        UserDefaults.standard.removeObject(forKey: Self.boundNameKey)
        log(CWL("已解除车机蓝牙绑定"))
    }

    private func addDiscovered(_ peripheral: CBPeripheral, rssi: Int, alreadyConnected: Bool, advertisedName: String?) {
        let name = advertisedName ?? peripheral.name
        guard let name, !name.isEmpty else { return }
        // 只认 CFMOTO-/ZEEHO- 开头的车机蓝牙；系统已连上的 FFE0/B555 设备也列出
        //（ZEEHO App 连着时车机不广播，名字以系统记录为准）。
        guard Self.bikeNamePrefixes.contains(where: name.hasPrefix) || alreadyConnected else { return }
        scanPeripherals[peripheral.identifier] = peripheral
        let device = DiscoveredDevice(identifier: peripheral.identifier, name: name, rssi: rssi,
                                      alreadyConnected: alreadyConnected)
        if let index = discoveredDevices.firstIndex(where: { $0.identifier == peripheral.identifier }) {
            discoveredDevices[index] = device
        } else {
            discoveredDevices.append(device)
            discoveredDevices.sort { $0.rssi > $1.rssi }
        }
        onScanResults?()
    }

    // MARK: - 连接 / 唤醒

    /// 已绑定设备：取回系统已知对象并连上；已连上时当作一次唤醒事件。
    private func connectBound() {
        guard let central, central.state == .poweredOn,
              let identifier = Self.boundIdentifier else { return }
        if let peripheral = boundPeripheral, peripheral.state == .connected {
            fireWakeEvent(fresh: false)
            return
        }
        guard let peripheral = central.retrievePeripherals(withIdentifiers: [identifier]).first else {
            log(CWL("绑定的车机蓝牙不在系统已知设备里，请重新扫描绑定"))
            return
        }
        boundPeripheral = peripheral
        pendingConnect = true
        central.connect(peripheral, options: nil)
    }

    /// 唤醒事件出口：新的一程先清“用户已退出”抑制；被 `*` 退出抑制时不自动启动。
    private func fireWakeEvent(fresh: Bool) {
        guard Self.isEnabled else { return }
        if fresh { Self.clearUserExited() }
        guard !Self.userExitedCasting else {
            log(CWL("用户已按 * 退出投屏，本次唤醒不自动启动（手动点启动 / 仪表上按 SET 重新进入 / 车子断电重开可恢复）"))
            return
        }
        log(CWL("车机蓝牙已连接，唤醒启动投屏"))
        if let onWake { onWake() } else { pendingWake = true }
    }

    /// 这次重连是不是“新的一程”：上次断开至今超过阈值（车子断电重开），
    /// 短于阈值的重连视为瞬断，不清除抑制。
    private static func isFreshWake() -> Bool {
        guard let raw = UserDefaults.standard.object(forKey: lastDisconnectKey) as? Date else { return false }
        return Date().timeIntervalSince(raw) >= freshWakeDisconnectSeconds
    }

    private static func clearLastDisconnect() { UserDefaults.standard.removeObject(forKey: lastDisconnectKey) }

    // MARK: - CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            if Self.isEnabled, Self.boundIdentifier != nil { connectBound() }
        case .poweredOff:
            log(CWL("蓝牙未打开，自动唤醒不可用"))
        case .unauthorized:
            log(CWL("蓝牙未授权：请到系统设置 → 极核 CarPlay → 蓝牙，打开后重试"))
        default:
            break
        }
    }

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        log(CWL("系统恢复蓝牙状态（App 曾被系统结束）"))
        guard let identifier = Self.boundIdentifier else { return }
        let peripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
        guard let peripheral = peripherals.first(where: { $0.identifier == identifier }) else { return }
        boundPeripheral = peripheral
        if peripheral.state == .connected {
            let fresh = Self.isFreshWake()
            Self.clearLastDisconnect()
            fireWakeEvent(fresh: fresh)
        } else {
            pendingConnect = true
            central.connect(peripheral, options: nil)
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                         advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let advertisedName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let services = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? [])
            + (advertisementData[CBAdvertisementDataOverflowServiceUUIDsKey] as? [CBUUID] ?? [])
        let advertisesZeeho = services.contains(Self.zeehoService)
        // 名字是 CFMOTO-/ZEEHO- 开头，或广播里带 FFE0 服务：都算候选（名字以广播名为准）。
        guard let name = advertisedName ?? peripheral.name,
              Self.bikeNamePrefixes.contains(where: name.hasPrefix) || advertisesZeeho else { return }
        addDiscovered(peripheral, rssi: RSSI.intValue, alreadyConnected: false, advertisedName: advertisedName)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard peripheral.identifier == Self.boundIdentifier else { return }
        pendingConnect = false
        boundPeripheral = peripheral
        let fresh = Self.isFreshWake()
        Self.clearLastDisconnect()
        if let name = peripheral.name {
            log(CWL("已连接车机蓝牙（{1}）", [String(describing: name)]))
        } else {
            log(CWL("已连接车机蓝牙"))
        }
        fireWakeEvent(fresh: fresh)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard peripheral.identifier == Self.boundIdentifier else { return }
        pendingConnect = false
        log(CWL("连接车机蓝牙失败：{1}", [String(describing: error?.localizedDescription ?? CWL("未知错误"))]))
        // 失败也保持待连接：车子再通电广播时系统自动连上（connect 本身是挂起等待，不轮询）。
        if Self.isEnabled {
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self, Self.isEnabled, self.boundPeripheral?.state != .connected else { return }
                self.pendingConnect = true
                central.connect(peripheral, options: nil)
            }
        }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard peripheral.identifier == Self.boundIdentifier else { return }
        boundPeripheral = peripheral
        if !disconnectingByUs {
            UserDefaults.standard.set(Date(), forKey: Self.lastDisconnectKey)
            log(CWL("车机蓝牙已断开（车子可能断电），保持待连接，下次通电自动连"))
        }
        disconnectingByUs = false
        pendingConnect = false
        // 保持一个待连接：车子再通电广播时系统自动连上。
        if Self.isEnabled {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let self, Self.isEnabled, self.boundPeripheral?.state != .connected else { return }
                self.pendingConnect = true
                central.connect(peripheral, options: nil)
            }
        }
    }

    // MARK: - 快捷指令 / 通知

    /// App Intent 要求启动：进程内发通知，跨进程时另写 UserDefaults 标记，
    /// App 回到前台时由 ReceiverViewController 消费（两边都兜底）。
    func requestStartFromIntent() {
        Self.externalStartRequested = true
        NotificationCenter.default.post(name: Self.startRequestedNotification, object: nil)
        log(CWL("快捷指令要求启动极核 CarPlay"))
    }

    func requestNotificationAuthorization() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { [weak self] granted, _ in
            self?.log(granted ? CWL("已允许唤醒失败时发通知提醒") : CWL("未允许通知：蓝牙唤醒失败时无法提醒，请手动打开 App"))
        }
    }

    /// 唤醒失败时提醒用户手动打开（例如 15 秒内没等到车机 Wi-Fi）。
    static func postNotification(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: "zeeho-ble-wake-\(Date().timeIntervalSince1970)",
                                            content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    // MARK: - 日志

    private func log(_ message: String) {
        let line = "[蓝牙唤醒] \(message)"
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let onLog = self.onLog { onLog(line) }
            else { LocalDiagnosticLog.append(line); NSLog("[CarWithin] %@", line) }
        }
    }
}
