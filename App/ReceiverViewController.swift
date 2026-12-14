import UIKit
import SwiftUI
import Combine
import AVKit
import Network
import NetworkExtension
import CoreLocation
import PhotosUI
import ImageIO
import UniformTypeIdentifiers
import Security

final class ReceiverViewController: UIViewController, CLLocationManagerDelegate {
    private let receiver = NativeReceiver()
    private let antBMS = ANTBMSController()
    private let sameDevice = SameDeviceProbe()
    private let transportProbe = DirectAccessoryTransport()
    private let nameField = UITextField()
    private let ipField = UITextField()
    private let ssidField = UITextField()
    private let passwordField = UITextField()
    private var passwordLoadedForSSID: String?
    private let channelField = UITextField()
    private let openNetworkSwitch = UISwitch()
    private enum SoundOutput: Int, CaseIterable {
        // Retain the persisted values so the existing Wi-Fi preference survives this change.
        case carWithin = 0, phone = 1, browser = 2

        var title: String { [CWL("在接收设备上播放"), CWL("由 iPhone 输出"), CWL("随画面传输（Wi-Fi）")][rawValue] }

        var explanation: String {
            switch self {
            case .carWithin: return CWL("声音由当前接收设备播放，例如 iPad 的扬声器。")
            case .phone: return CWL("用 iPhone 当前的声音输出。想让车机出声，请先配对并选中车机蓝牙。")
            case .browser: return CWL("由接收画面的设备播放。画面自动播放后，若网页提示「开启声音」，点一下即可。")
            }
        }
    }
    /// AE5i 私人版：声音永远由 iPhone 输出，没有浏览器伴音 / 接收设备播放。
    private var soundOutput: SoundOutput { .phone }
    private let pictureInPictureButton = UIButton(type: .system)
    private let driveControl = ChoiceMenu(items: [CWL("左舵"), CWL("右舵")])
    private let networkSummary = UILabel()
    private let locationManager = CLLocationManager()
    private var awaitingNetworkPermission = false
    private var activeWiFiForm: UUID?
    private var fetchingNetwork = false
    private var canDetectWiFiName: Bool { (Bundle.main.object(forInfoDictionaryKey: "TDSWiFiNameDetection") as? String) == "YES" }
    /// The settings sheet while it is shown.
    private weak var settingsNavigation: UINavigationController?
    private let transportProbeButton = UIButton(type: .system)
    private let wifiPathMonitor = NWPathMonitor(requiredInterfaceType: .wifi)
    private var networkStartupTask: Task<Void, Never>?
    private var waitingForNetwork = false
    private var networkRestartCount = 0
    private var localStartupID: UUID?
    private let iconSizeControl = ChoiceMenu(items: ReceiverConfiguration.iconSizes.map { "\($0.title)（\($0.widthMM) mm）" })
    private let carButtonSwitch = UISwitch()
    private static let customVehicleIconKey = "customVehicleButtonPNG"
    private var customVehicleIcon: Data? { UserDefaults.standard.data(forKey: Self.customVehicleIconKey) }
    private var importingVehicleIcon = false
    /// 0 = off, 1 = when leaving the app, 2 = as soon as CarPlay shows.
    private let pictureInPictureTiming = ChoiceMenu(items: [CWL("关闭"), CWL("离开 App 时"), CWL("出画面后立即")])
    private var didRequestImmediatePiP = false
    /// What the running session was started with; compared against what the head unit reports.
    private var liveDisplay: DisplayPlan?
    private let appearanceControl = ChoiceMenu(items: ReceiverConfiguration.Appearance.allCases.map(\.title))
    /// CarPlay keys under the inline video.
    private let controlBar = UIStackView()
    private let zeehoCard = UIStackView()
    private let zeehoCardStatus = UILabel()
    private let zeehoStatus = StatusLabel()
    private let zeehoAddressField = UITextField()
    /// AE4i Pro+ 单独可调：帧率、码率、H.264 档位。
    private let zeehoAE5iFrameRateControl = ChoiceMenu(items: ZeehoFrameRate.allCases.map(\.title))
    private let zeehoAE5iBitrateControl = ChoiceMenu(items: ZeehoBitrate.allCases.map(\.title))
    private let zeehoAE5iEncodeProfileControl = ChoiceMenu(items: ZeehoEncodeProfile.allCases.map(\.title))
    private let audioRoutePicker: AVRoutePickerView = {
        let picker = AVRoutePickerView()
        picker.prioritizesVideoDevices = false
        picker.widthAnchor.constraint(equalToConstant: 44).isActive = true
        picker.heightAnchor.constraint(equalToConstant: 36).isActive = true
        return picker
    }()
    /// AE5i 只用兼容转码，不走 SE Plus 的直传。
    private var selectedZeehoVideoMode: ZeehoVideoMode { .transcode }
    private var audioRouteDescription: String {
        AVAudioSession.sharedInstance().currentRoute.outputs.map { "\($0.portName)（\($0.portType.rawValue)）" }.joined(separator: "、")
    }
    private var selectedZeehoFrameRate: ZeehoFrameRate { selectedZeehoAE5iFrameRate }
    private var selectedZeehoAE5iFrameRate: ZeehoFrameRate {
        let rates = ZeehoFrameRate.allCases
        let index = max(0, min(zeehoAE5iFrameRateControl.selectedSegmentIndex, rates.count - 1))
        return rates[index]
    }
    private var selectedZeehoAE5iBitrate: ZeehoBitrate {
        let options = ZeehoBitrate.allCases
        let index = max(0, min(zeehoAE5iBitrateControl.selectedSegmentIndex, options.count - 1))
        return options[index]
    }
    private var selectedZeehoAE5iEncodeProfile: ZeehoEncodeProfile {
        let options = ZeehoEncodeProfile.allCases
        let index = max(0, min(zeehoAE5iEncodeProfileControl.selectedSegmentIndex, options.count - 1))
        return options[index]
    }
    /// 网络自动重连进行中时，不重置重连计数（见 restartNetwork 相关逻辑）。
    private var restartingAutomatically = false
    /// “自动查找仪表 IP”开关（AE5i 仍用它：开 = PXC 自动发现仪表，不填 IP；
    /// 关 = 手动填仪表 IP）。名字带 zeeho62 是历史遗留，别误删。
    private let zeeho62AutomaticSwitch = UISwitch()
    /// 待命模式开关（默认关）：开 = 连上仪表后先不投屏，等仪表按 SET 再开始。
    private let zeehoStandbySwitch = UISwitch()
    /// 车机蓝牙自动唤醒开关（设置页“车机蓝牙自动唤醒”里，默认关）。
    private let bleWakeSwitch = UISwitch()
    /// `*` 退出后的空闲监听：本机 CarPlay 会话留着，只停仪表输出，
    /// 探仪表 10930，等它消失重现（仪表上按 SET）再重连。
    private var exitedIdle = false
    private var exitedIdleTask: Task<Void, Never>?
    /// `*` 软退出后正停放等 SET（会话保持）：停放时会话死了走空闲监听探针回退，
    /// 其它待命失败仍走全停。见 onZeehoStandbyFailure。
    private var softParkedAfterStar = false
    /// `*` 退出后待命重连的尝试次数：仪表刚收 control 0 就重连，偶尔会被拒，
    /// 最多试 3 次，之后回退到空闲监听探针；待命会话一旦等上 SET 就清零。
    private var starStandbyReconnectAttempts = 0
    /// 回家访问状态：true = 已回原生主界面，握手循环维持连接、等仪表按 SET 回 CarPlay。
    private var homeWaitActive = false
    /// 回家访问重连轮数：握手循环每次掐断→重连记一次（诊断用，日志里看得到）。
    private var homeWaitRounds = 0
    /// 上一轮回家访问握手开始的时刻（uptime，startNextHomeWaitRound 里刷新，
    /// handleZeehoHomeWait(true) 里也刷新）：构建 47 修构建 46 的 bug——原来只在
    /// 进入 home-wait 时刷新，没进来的轮次拿旧时间戳算“活了约 10 秒”，退避从没生效。
    /// 构建 47 防空转猛冲用——上轮活不到 2 秒就死时，等满 2 秒再起下一轮。
    private var lastHomeWaitRoundStartedAt = -Double.infinity
    private var exitedAt: Date?
    /// 空闲监听的探测目标（进入监听时在主线程解析好：上次自动发现的仪表 IP，
    /// 没有就用手动填的仪表 IP，默认 192.168.0.1）。
    private var probeTargetIP: String?
    /// 连续探不到的次数：≥2（≥4 秒不可达）才认定仪表是“走开又回来”，
    /// 过滤掉一次瞬断造成的误重连。
    private var probeUnavailableStreak = 0
    /// 上一次裸连 10930 的结果：由断变通时才做一次完整握手。
    private var probeLastUp = true
    /// 上一次完整握手的时刻：监听一直通时每 10 秒才握手一次，
    /// 避免每 2 秒发一次投屏请求打扰仪表。
    private var probeLastHandshakeAt = Date.distantPast
    /// 蓝牙唤醒等 Wi-Fi 的等待任务（主动切回车机 Wi-Fi，失败再等自动加入）。
    private var bleWakeWaitTask: Task<Void, Never>?
    /// 蓝牙唤醒正在进行的切 Wi-Fi 任务（防抖：BLE 抖动时多个唤醒共用一次切网）。
    private var bleWakeJoinTask: Task<Error?, Never>?
    /// 上次切 Wi-Fi 失败的时间（防抖冷却起点）。
    private var bleWakeJoinLastFailedAt: Date?
    /// 扫码连接入口与绑定状态（极核仪表连接卡片上）。
    private let qrScanButton = UIButton(type: .system)
    private let qrBindingLabel = UILabel()
    /// 待命中的操作按钮：直接开始投屏 / 取消待命。
    private let standbyButtons = UIStackView()
    private let startCastingButton = UIButton(type: .system)
    private let cancelStandbyButton = UIButton(type: .system)
    private var usesAutomaticZeehoAddress: Bool { zeeho62AutomaticSwitch.isOn }
    private var activeZeehoAddressField: UITextField { zeehoAddressField }
    private func updateZeehoStatus(_ message: String) {
        zeehoStatus.text = message
        zeehoCardStatus.text = message
    }

    /// AE5i 私人版：永远需要 Wi-Fi 信息。
    private var needsNetworkDetails: Bool { true }
    private let startButton = UIButton(type: .system)
    private let heading = UILabel()
    private let explanation = UILabel()
    private let statusLabel = UILabel()
    private let startupHint = UILabel()
    private var startupHintTask: DispatchWorkItem?
    private var startupHintGeneration = UUID()
    private let connectionHelp = UILabel()
    private let logView = UITextView()
    private let videoSurface = H264Surface()
    private let inlineVideoContainer = UIView()
    private var inlineVideoConstraints: [NSLayoutConstraint] = []
    private lazy var pictureInPicture = CarPlayPictureInPicture(surface: videoSurface)
    private let keepAlive = BackgroundKeepAlive()
    private let keepAliveSwitch = UISwitch()
    /// AE5i 私人版：只留 AE5i 一个输出，不再选车型。
    /// Persisted in headUnitOutputV2（旧值读不到就回落到 AE5i）。
    private enum HeadUnitOutput: Int {
        case zeehoAE5i
        var title: String { CWL("极核 AE5i 6.2 寸") }
        var zeehoProfile: TailingDisplayProfile? { .zeehoAE5i }
        var usesInstrumentWiFi: Bool { true }
    }
    /// AE5i 私人版：输出固定是 AE5i，不再选车型。
    private var outputMode: HeadUnitOutput { .zeehoAE5i }
    /// 仪表自己出画面时，本机预览只是额外负担：离开 App 后暂停解码，也不再开画中画。
    /// 但 AE5i 不走这条路：实测切后台后画中画一停，只剩静音音频一条命，
    /// 音频一断（路由切换、中断）onStopped/onFailure 就会直接停掉 CarPlay，
    /// 仪表 10 秒拉不到帧就断开——朋友实测 1 分 20 秒左右就是这么断的。
    /// AE5i 切后台时画中画留着，和静音音频两条腿保活，费点电但不断线。
    private var pausesLocalPreviewWhenInactive: Bool { false }
    struct DisplayPlan: Equatable {
        var width: Int; var height: Int; var fps: Int; var codec: VideoCodec; var iconWidthMM: Int
    }
    /// Local frames were dropped in the background; the display needs a new keyframe on return.
    private var skippedLocalVideo = false
    /// The session survives backgrounding through PiP or the silent keep-alive audio.
    private var canRunInBackground: Bool { keepAlive.isRunning || pictureInPicture.canKeepSessionInBackground }
    private let fullscreenButton = UIButton(type: .system)
    private let videoActions = UIStackView()
    private let passwordStatus = StatusLabel()
    private var videoHeight: NSLayoutConstraint!
    private var fullscreenContainer: UIView?
    private var fullscreenConstraints: [NSLayoutConstraint] = []
    private var sessionHasVehicleButton = false
    private weak var fullscreenExitButton: UIButton?
    private var fullscreenFadeTimer: Timer?
    override var prefersStatusBarHidden: Bool { fullscreenContainer != nil }
    override var prefersHomeIndicatorAutoHidden: Bool { fullscreenContainer != nil }
    private var displayedVideo = false
    /// Wi-Fi 断开重连自愈（构建 67）：本轮启动失败后只自动做一次，防无限循环；
    /// 手动点启动或成功出画时清零，下一轮失败可再自愈一次。
    private var wifiResetAttempted = false
    private var wifiResetTask: Task<Void, Never>?
    private var identity: AccessoryIdentity?
    private var running = false
    private var checkingForUpdates = false
    private var updateCheckTask: Task<Void, Never>?
    private var updateTimer: Timer?
    private weak var updateSheet: UIViewController?
    private var updateSheetAutomatic = false
    private static let projectURL = URL(string: "https://github.com/liyouqian4/carwithin-ae5i")!
    private static let releasesURL = projectURL.appendingPathComponent("releases")
    private static let authorURL = URL(string: "https://muse.ai")!
    /// 意见反馈直接发到用户的 Gmail。
    private static let feedbackURL: URL = {
        var components = URLComponents(string: "mailto:liyouqian4@gmail.com")!
        components.queryItems = [
            URLQueryItem(name: "subject", value: "极核 CarPlay 意见反馈"),
            URLQueryItem(name: "body", value: "问题描述：\n\n———\n可在「设置 → 诊断与实验」导出诊断日志，随邮件附上。")
        ]
        return components.url!
    }()
    private var lines: [String] = []
    private var launchedTransportTest = false

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if !running { modeChanged() }
        // 冷启动经快捷指令 Intent 拉起时，Intent 可能已把启动请求写进 UserDefaults 标记。
        consumeExternalStartRequest()
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            self?.checkForUpdates(manual: false)
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "极核 CarPlay"
        navigationItem.largeTitleDisplayMode = .never
        view.backgroundColor = Native.Color.canvas
        if let navigationBar = navigationController?.navigationBar { Native.transparentNavigationBar(navigationBar) }
        let settingsButton = Native.toolbarCircleButton(symbol: "gearshape.fill", target: self, action: #selector(toggleSettings))
        settingsButton.accessibilityLabel = CWL("设置")
        navigationItem.rightBarButtonItem = UIBarButtonItem(customView: settingsButton)
        locationManager.delegate = self
        heading.font = Native.Font.largeTitle
        heading.textColor = Native.Color.ink
        heading.numberOfLines = 0

        explanation.font = UIFontMetrics.default.scaledFont(for: Native.Font.subline); explanation.textColor = Native.Color.ink2; explanation.numberOfLines = 0
        [heading, explanation, statusLabel, connectionHelp, networkSummary].forEach { $0.adjustsFontForContentSizeCategory = true; $0.lineBreakMode = .byWordWrapping }
        statusLabel.font = UIFont.systemFont(ofSize: 17, weight: .semibold); statusLabel.numberOfLines = 0
        statusLabel.textColor = Native.Color.ink
        let savedName = UserDefaults.standard.string(forKey: "receiverName")
        // Earlier default names follow the rename; a name the user typed is kept.
        let legacyDefaults: Set<String> = ["TDS Car Kit", "CarPlays"]
        nameField.text = savedName.map { legacyDefaults.contains($0) ? "极核 AE5i" : $0 } ?? "极核 AE5i"
        ipField.text = ReceiverConfiguration.localIPv4Addresses().first
        let selectedPreset = WiFiPresetStore.selected()
        ssidField.text = selectedPreset?.ssid ?? UserDefaults.standard.string(forKey: "wifiSSID")
        ssidField.addTarget(self, action: #selector(networkNameChanged), for: .editingChanged)
        ssidField.addTarget(self, action: #selector(loadWiFiPassword), for: .editingDidEnd)
        UserDefaults.standard.removeObject(forKey: "hotspotModeEnabled")
        channelField.text = String(Int(selectedPreset?.channel ?? UInt8(UserDefaults.standard.object(forKey: "wifiChannel") as? Int ?? 36)))
        openNetworkSwitch.isOn = selectedPreset?.isOpen ?? false
        channelField.keyboardType = .numberPad
        channelField.placeholder = CWL("默认 36，一般无需修改")
        connectionHelp.font = UIFontMetrics.default.scaledFont(for: Native.Font.subline)
        connectionHelp.textColor = Native.Color.ink2; connectionHelp.numberOfLines = 0
        networkSummary.font = UIFontMetrics.default.scaledFont(for: Native.Font.subline)
        networkSummary.textColor = Native.Color.ink2; networkSummary.numberOfLines = 0
        let heroIcon = UIImageView(image: UIImage(systemName: "scooter"))
        heroIcon.tintColor = Native.Color.tint
        heroIcon.contentMode = .scaleAspectFit
        heroIcon.widthAnchor.constraint(equalToConstant: 36).isActive = true
        heroIcon.heightAnchor.constraint(equalToConstant: 36).isActive = true
        let titleStack = UIStackView(arrangedSubviews: [heroIcon, heading])
        titleStack.axis = .horizontal; titleStack.alignment = .center; titleStack.spacing = 14
        let statusIcon = UIImageView(image: UIImage(systemName: "circle.fill"))
        statusIcon.tintColor = Native.Color.tint
        statusIcon.contentMode = .scaleAspectFit
        statusIcon.widthAnchor.constraint(equalToConstant: 9).isActive = true
        statusIcon.heightAnchor.constraint(equalToConstant: 9).isActive = true
        let statusRow = UIStackView(arrangedSubviews: [statusIcon, statusLabel])
        statusRow.axis = .horizontal; statusRow.alignment = .center; statusRow.spacing = 8
        statusRow.isLayoutMarginsRelativeArrangement = true
        statusRow.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12)
        statusRow.backgroundColor = Native.Color.well
        statusRow.layer.cornerRadius = 20; statusRow.layer.cornerCurve = .continuous
        startupHint.font = .preferredFont(forTextStyle: .footnote)
        startupHint.textColor = Native.Color.ink2
        startupHint.numberOfLines = 0
        startupHint.adjustsFontForContentSizeCategory = true
        startupHint.isHidden = true
        let heroStack = UIStackView(arrangedSubviews: [titleStack, explanation, statusRow, startupHint, connectionHelp, networkSummary])
        heroStack.axis = .vertical; heroStack.spacing = 10
        heroStack.isLayoutMarginsRelativeArrangement = true
        heroStack.directionalLayoutMargins = NSDirectionalEdgeInsets(top: Native.Space.panelPad, leading: Native.Space.panelPad, bottom: Native.Space.panelPad, trailing: Native.Space.panelPad)
        Native.glass(heroStack, radius: Native.Radius.panel)
        let stack = UIStackView(arrangedSubviews: [heroStack])
        configureSettingsControls()
        if #available(iOS 17.0, *) {
            registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _: UITraitCollection) in self.applyAppearance() }
        }
        applyAppearance()
        refreshVideoOutputSummary()

        Native.primaryButton(startButton)
        startButton.setTitle(CWL("启动本机 CarPlay"), for: .normal)
        startButton.addTarget(self, action: #selector(toggleReceiver), for: .touchUpInside)
        startButton.configuration?.image = UIImage(systemName: "play.fill")
        startButton.configuration?.imagePadding = 8
        heroStack.addArrangedSubview(startButton)


        configureConnectionCard(zeehoCard, title: "极核仪表连接", symbol: "scooter", color: Native.Color.tint,
            instructions: CWL("若仪表没出画，保持本 App 运行，去极核 APP 打开仪表投屏导航，出画后立刻切回。"), status: zeehoCardStatus)
        stack.addArrangedSubview(zeehoCard)

        // 扫码连接：一次绑定，之后 iOS 靠近车机自动连 Wi-Fi，不用每次扫。
        qrBindingLabel.font = .preferredFont(forTextStyle: .footnote)
        qrBindingLabel.textColor = Native.Color.ink2
        qrBindingLabel.numberOfLines = 0
        qrBindingLabel.adjustsFontForContentSizeCategory = true
        Native.secondaryButton(qrScanButton)
        qrScanButton.setTitle(CWL("扫码连接"), for: .normal)
        qrScanButton.setImage(UIImage(systemName: "qrcode.viewfinder"), for: .normal)
        qrScanButton.addTarget(self, action: #selector(scanQRCode), for: .touchUpInside)
        let qrRow = UIStackView(arrangedSubviews: [qrBindingLabel, qrScanButton])
        qrRow.axis = .horizontal; qrRow.spacing = 12; qrRow.alignment = .center
        zeehoCard.addArrangedSubview(qrRow)
        refreshQRBinding()

        // 待命模式：等 SET 时才出现；平时隐藏。
        Native.primaryButton(startCastingButton)
        startCastingButton.setTitle(CWL("直接开始投屏"), for: .normal)
        startCastingButton.addTarget(self, action: #selector(startCastingNow), for: .touchUpInside)
        Native.secondaryButton(cancelStandbyButton)
        cancelStandbyButton.setTitle(CWL("取消待命"), for: .normal)
        cancelStandbyButton.addTarget(self, action: #selector(cancelStandby), for: .touchUpInside)
        standbyButtons.axis = .horizontal; standbyButtons.spacing = 10; standbyButtons.distribution = .fillEqually
        standbyButtons.addArrangedSubview(startCastingButton)
        standbyButtons.addArrangedSubview(cancelStandbyButton)
        standbyButtons.isHidden = true
        zeehoCard.addArrangedSubview(standbyButtons)




        inlineVideoContainer.isHidden = true
        inlineVideoContainer.clipsToBounds = true
        inlineVideoContainer.layer.cornerRadius = Native.Radius.tile
        inlineVideoContainer.layer.cornerCurve = .continuous
        videoSurface.translatesAutoresizingMaskIntoConstraints = false
        restoreInlineVideoSurface()
        videoHeight = inlineVideoContainer.heightAnchor.constraint(equalTo: inlineVideoContainer.widthAnchor,
                                                                    multiplier: displayAspectHeight)
        videoHeight.priority = .defaultLow
        videoHeight.isActive = true
        stack.addArrangedSubview(inlineVideoContainer)
        videoActions.addArrangedSubview(fullscreenButton)
        videoActions.addArrangedSubview(pictureInPictureButton)
        videoActions.axis = .horizontal; videoActions.distribution = .fillEqually; videoActions.spacing = 10
        Native.primaryButton(fullscreenButton)
        fullscreenButton.setTitle(CWL("全屏显示"), for: .normal)
        fullscreenButton.setImage(UIImage(systemName: "arrow.up.left.and.arrow.down.right"), for: .normal)
        fullscreenButton.addTarget(self, action: #selector(showFullscreen), for: .touchUpInside)
        Native.secondaryButton(pictureInPictureButton)
        pictureInPictureButton.setTitle(CWL("画中画"), for: .normal)
        pictureInPictureButton.setImage(UIImage(systemName: "pip.enter"), for: .normal)
        pictureInPictureButton.addTarget(self, action: #selector(startPictureInPicture), for: .touchUpInside)
        videoActions.isHidden = true
        fullscreenButton.isHidden = false; pictureInPictureButton.isHidden = false
        videoActions.tag = 8801
        stack.addArrangedSubview(videoActions)
        Self.barControls.forEach { controlBar.addArrangedSubview(makeControlButton($0)) }
        controlBar.axis = .horizontal; controlBar.distribution = .fillEqually; controlBar.spacing = 8
        controlBar.isHidden = true
        stack.addArrangedSubview(controlBar)
        logView.isEditable = false; logView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        logView.backgroundColor = Native.Color.well; logView.layer.cornerRadius = Native.Radius.tile
        logView.layer.cornerCurve = .continuous
        logView.heightAnchor.constraint(equalToConstant: 220).isActive = true
        transportProbeButton.addTarget(self, action: #selector(testSameDeviceTransport), for: .touchUpInside)
        stack.axis = .vertical; stack.spacing = 12; stack.translatesAutoresizingMaskIntoConstraints = false
        let scroll = UIScrollView(); scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.keyboardDismissMode = .interactive
        scroll.panGestureRecognizer.require(toFail: videoSurface.touchOwnershipGestureRecognizer)
        let atmosphere = Native.AtmosphereView()
        atmosphere.translatesAutoresizingMaskIntoConstraints = false
        view.insertSubview(atmosphere, at: 0)
        NSLayoutConstraint.activate([
            atmosphere.topAnchor.constraint(equalTo: view.topAnchor),
            atmosphere.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            atmosphere.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            atmosphere.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        view.addSubview(scroll); scroll.addSubview(stack)
        let preferredWidth = stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -48)
        preferredWidth.priority = UILayoutPriority(999)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor), scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 24),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -24),
            stack.centerXAnchor.constraint(equalTo: scroll.frameLayoutGuide.centerXAnchor),
            preferredWidth, stack.widthAnchor.constraint(lessThanOrEqualTo: scroll.frameLayoutGuide.widthAnchor, constant: -48),
            stack.widthAnchor.constraint(lessThanOrEqualToConstant: 720)
        ])
        receiver.onLog = { [weak self] in self?.log($0) }
        receiver.onControlConnected = { [weak self] in self?.sameDevice.didConnectControl() }
        sameDevice.onSelfProbe = { [weak self] in self?.receiver.selfProbe() }
        receiver.onVideo = { [weak self] data, codec in
            guard let self, self.running else { return }
            // Nothing local is visible in the background without PiP: save the decoding work.
            // The browser output is fed before this callback and keeps running.
            if (self.pausesLocalPreviewWhenInactive && UIApplication.shared.applicationState != .active)
                || (UIApplication.shared.applicationState == .background && !self.pictureInPicture.canKeepSessionInBackground) {
                self.skippedLocalVideo = true; return
            }
            do {
                try self.videoSurface.enqueue(accessUnit: data, codec: codec)
                if !self.displayedVideo {
                    self.inlineVideoContainer.isHidden = false
                    self.displayedVideo = true; self.statusLabel.text = CWL("正在显示 CarPlay")
                    self.wifiResetAttempted = false
                    self.clearStartupHint()
                    self.networkStartupTask?.cancel()
                    self.networkStartupTask = nil
                    self.videoActions.isHidden = false; self.controlBar.isHidden = false
                    self.pictureInPictureButton.isHidden = self.pausesLocalPreviewWhenInactive
                    self.log(CWL("视频已送入本机显示层"))
                    if UIDevice.current.userInterfaceIdiom == .pad { self.showFullscreen() }
                    self.updatePictureInPicturePolicy()
                }
                self.pictureInPicture.sourceMayBeReady()
            } catch {
                self.statusLabel.text = CWL("视频显示异常")
                self.log(CWL("视频显示失败：{1}", [String(describing: error.localizedDescription)]))
            }
        }
        antBMS.onLog = { [weak self] in self?.log($0) }
        antBMS.onImage = { [weak self] image, configuration in
            self?.receiver.setBMSOverlay(image, configuration: configuration)
        }
        antBMS.attach(to: videoSurface)
        videoSurface.onLog = { [weak self] in self?.log($0) }
        videoSurface.onKeyframeNeeded = { [weak self] reason in
            guard let self else { return }
            if self.pausesLocalPreviewWhenInactive, UIApplication.shared.applicationState != .active { return }
            // In the background without PiP nothing is drawn locally; asking for keyframes then
            // would only bloat the browser stream with repeated IDRs.
            guard UIApplication.shared.applicationState != .background || self.pictureInPicture.canKeepSessionInBackground else { return }
            self.receiver.requestKeyFrame(reason: reason)
        }
        videoSurface.onTouches = { [weak self] points in
            self?.receiver.touches(source: "local", points)
            self?.refreshFullscreenExitButton()
        }
        receiver.onZeehoState = { [weak self] message in
            guard let self, self.running, !self.exitedIdle, self.outputMode.zeehoProfile != nil else { return }
            self.updateZeehoStatus(message)
        }
        receiver.onExitCastingRequested = { [weak self] in self?.stopFromStarKey() }
        receiver.onZeehoStandby = { [weak self] waiting in
            guard let self else { return }
            if waiting {
                // 待命会话已连上、在等 SET：重连计数清零。
                self.starStandbyReconnectAttempts = 0
            } else {
                // 开始投屏了：`*` 停放状态结束。
                self.softParkedAfterStar = false
            }
            self.setStandbyUI(waiting)
        }
        receiver.onZeehoStandbyFailure = { [weak self] message in
            guard let self, self.running else { return }
            self.log(message)
            if self.softParkedAfterStar {
                // `*` 退出后会话死了（待命画面保活后已很少见：`*` 不再发 control 0，
                // 会话一般死不了；死多半是仪表侧异常或 Wi-Fi 掉了）。
                // 不再等探针“消失重现”（仪表根本没消失，永远等不到），
                // 立刻以后台待命方式重连：新会话同样进待命画面保活（推待命画面、
                // 等 SET）；SET 一到就切回 live。重连被拒时最多试 3 次，之后回退探针。
                if self.starStandbyReconnectAttempts < 3 {
                    self.starStandbyReconnectAttempts += 1
                    self.log(CWL("[* 退出] 会话已断开，正在以后台待命方式重连，等仪表按 SET…"))
                    if self.startReceiver(automatic: true, forceStandby: true) {
                        self.statusLabel.text = CWL("已退出投屏（按 *）：正在待命重连，等仪表按 SET 重新进入")
                        return
                    }
                }
                self.softParkedAfterStar = false
                self.enterExitedIdleListening()
                self.statusLabel.text = message
                return
            }
            self.stop()
            self.statusLabel.text = message
        }
        receiver.onZeehoOutputFailure = { [weak self] message in
            guard let self, self.running else { return }
            // 启动阶段失败（还没出过画，典型是 PXC 握手过但 iOS 不连 7000、仪表
            // 10 秒掐会话，日志 cb9d3802 回环+自连已定性 iOS 没拨号）：重启车机能
            // 好，靠的是 Wi-Fi 断开重连冲掉 iOS 侧卡死状态。App 自己模拟一次：
            // 移除车机 Wi-Fi 配置断开、等几秒、重新加入再启动。只做一次。
            if !self.displayedVideo, !self.softParkedAfterStar, !self.wifiResetAttempted,
               self.attemptWiFiResetRecovery() {
                self.log(message)
                return
            }
            // 正常投屏中会话死了（多半是离车送外卖、Wi-Fi 掉了）：以前只记日志就收尾，
            // 界面还显示“运行中”，回来也不重连（日志 7a2db8df 19:07:28）。
            // 进空闲监听探针：仪表消失重现后自动重连，不用掏手机；
            // 看门狗 20 分钟没 Wi-Fi / 30 分钟没投屏自停仍兜底。
            self.log(message)
            self.enterExitedIdleListening()
            self.statusLabel.text = CWL("连接已断开，回来后自动重连")
        }
        receiver.onGoHomeRequested = { [weak self] in self?.goHomeFromStandby() }
        receiver.onZeehoHomeWait = { [weak self] waiting in self?.handleZeehoHomeWait(waiting) }
        receiver.onZeehoHomeWaitFailure = { [weak self] message in self?.handleZeehoHomeWaitFailure(message) }
        receiver.onCarUIRequested = { [weak self] in
            guard let self else { return }
            self.log(CWL("在 CarPlay 中点按了 CarWithin 车辆按钮"))
            self.hideFullscreen(); self.revealSettings()
        }
        pictureInPicture.onLog = { [weak self] in self?.log($0) }
        pictureInPicture.onFailure = { [weak self] in
            guard let self, self.running else { return }
            if UIApplication.shared.applicationState == .background {
                if !self.keepAlive.isRunning { self.stop() }
            } else {
                self.statusLabel.text = CWL("画中画未开启，可点「画中画」重试")
            }
        }
        pictureInPicture.onStopped = { [weak self] in
            guard let self, self.running else { return }
            if UIApplication.shared.applicationState == .background {
                if !self.keepAlive.isRunning { self.stop() }
            } else {
                self.resumeLocalVideo()
            }
        }
        keepAlive.onLog = { [weak self] in self?.log($0) }
        pictureInPicture.onRestore = { [weak self] in
            self?.hideFullscreen()
        }
        receiver.onFailure = { [weak self] in self?.stop() }
        sameDevice.onStage = { [weak self] message in
            guard let self, self.running, !self.displayedVideo else { return }
            self.statusLabel.text = CWL("正在连接 CarPlay…")
            self.scheduleStartupHint()
        }
        sameDevice.onLog = { [weak self] in self?.log($0) }
        sameDevice.onFinished = { [weak self] message in
            self?.stop()
            self?.statusLabel.text = message
        }
        wifiPathMonitor.pathUpdateHandler = { [weak self] _ in
            DispatchQueue.main.async { self?.refreshNetworkSummary() }
        }
        wifiPathMonitor.start(queue: DispatchQueue(label: "CarWithin.wifiPath"))
        loadIdentity()
        loadWiFiPassword()
        modeChanged()
        #if targetEnvironment(macCatalyst)
        log(CWL("正在 Mac Catalyst 上运行原生 UIKit 接收端"))
        #elseif targetEnvironment(simulator)
        log(CWL("模拟器无法验证蓝牙和 CoreAccessories 真机能力"))
        #else
        log(CWL("正在 iPhone/iPad 真机上运行"))
        #endif
        NotificationCenter.default.addObserver(self, selector: #selector(willResignActive), name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(becameActive), name: UIApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(foregrounded), name: UIApplication.willEnterForegroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(backgrounded), name: UIApplication.didEnterBackgroundNotification, object: nil)
        // 快捷指令 Intent 发来的启动请求（ZeehoBLEWake.requestStartFromIntent 贴的通知）：
        // App 已在运行时直接消费；冷启动时 Intent 可能跑在界面建好之前，
        // 那种情况靠 UserDefaults 标记，见 viewDidAppear / becameActive 里的消费。
        NotificationCenter.default.addObserver(self, selector: #selector(consumeExternalStartRequest), name: ZeehoBLEWake.startRequestedNotification, object: nil)
        updateTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            self?.checkForUpdates(manual: false)
        }
    }
    deinit {
        wifiPathMonitor.cancel()
        networkStartupTask?.cancel()
    }

    /// Presets are listed on their own settings page; refresh it if it is open.
    private func refreshWiFiPresetMenu() { reloadVisibleSettings() }
    private func applyWiFiPreset(_ preset: WiFiPreset) {
        WiFiPresetStore.select(preset.ssid)
        ssidField.text = preset.ssid
        channelField.text = String(preset.channel)
        openNetworkSwitch.isOn = preset.isOpen
        passwordField.text = ""
        passwordLoadedForSSID = nil
        loadWiFiPassword()
        refreshWiFiPresetMenu(); refreshNetworkSummary()
    }
    private func saveCurrentWiFiPreset() -> Bool {
        let ssid = ssidField.text ?? ""
        let channelText = channelField.text ?? ""
        let channel = channelText.isEmpty ? UInt8(36) : UInt8(channelText)
        guard !ssid.isEmpty, ssid.utf8.count <= 32, let channel, (1...196).contains(channel) else {
            passwordStatus.text = CWL("请输入有效的 Wi-Fi 名称和 1–196 的兼容信道。"); return false
        }
        let password = openNetworkSwitch.isOn ? "" : (passwordField.text ?? "")
        guard openNetworkSwitch.isOn || (8...63).contains(password.utf8.count) else {
            passwordStatus.text = CWL("Wi-Fi 密码需要 8–63 字节。"); return false
        }
        do {
            try WiFiCredentials.save(password, for: ssid)
            WiFiPresetStore.upsert(ssid: ssid, channel: channel, isOpen: openNetworkSwitch.isOn)
            passwordStatus.text = WiFiCredentials.isTemporary(for: ssid)
                ? WiFiCredentials.temporaryNotice : CWL("已保存 Wi-Fi 预设“{1}”", [String(describing: ssid)])
            refreshWiFiPresetMenu()
            return true
        } catch { passwordStatus.text = CWL("保存 Wi-Fi 预设失败：{1}", [String(describing: error.localizedDescription)]); return false }
    }
    @objc private func displaySettingChanged() {
        guard !running else { return }
        saveDisplaySettings()
        updateVideoAspect()
        reloadVisibleSettings()
    }
    private func saveDisplaySettings() {
        let defaults = UserDefaults.standard
        defaults.set(ReceiverConfiguration.iconSizes[max(0, iconSizeControl.selectedSegmentIndex)].widthMM, forKey: "widthPhysicalMM")
        defaults.set(carButtonSwitch.isOn, forKey: "carButton")
    }
    private func reloadVisibleSettings() {
        (settingsNavigation?.topViewController as? SettingsPageController)?.reload()
    }
    /// AE5i 私人版：CarPlay 源画面跟上次仪表上报的尺寸走（原厂 1024×488，
    /// 第三方 AE5_i 1.0.1 是 1024×600），满屏出画不留黑边；帧率取 AE5i 设置。
    /// 源尺寸必须在会话开始前定好，仪表本次上报的尺寸要到媒体协商才知道，
    /// 所以第一次仍按上次的出，本次协商完会更新记录，下次会话即满屏。
    private func planDisplay() -> DisplayPlan {
        let icon = ReceiverConfiguration.iconSizes[max(0, iconSizeControl.selectedSegmentIndex)].widthMM
        let size = TailingDisplayProfile.rememberedSize
        return DisplayPlan(width: size.width, height: size.height, fps: selectedZeehoAE5iFrameRate.sourceFPS,
                           codec: .h264, iconWidthMM: icon)
    }
    private func updateVideoAspect() {
        antBMS.recordingVehicleName = "极核 AE5i"
        antBMS.aspectRatio = 1024 / 488
        guard videoHeight != nil else { return }
        let plan = running ? (liveDisplay ?? planDisplay()) : planDisplay()
        let width = plan.width, height = plan.height
        videoHeight.isActive = false
        videoHeight = inlineVideoContainer.heightAnchor.constraint(equalTo: inlineVideoContainer.widthAnchor,
                                                           multiplier: CGFloat(height) / CGFloat(width))
        videoHeight.priority = .defaultLow
        videoHeight.isActive = true
    }
    @objc private func keepAliveChanged() {
        UserDefaults.standard.set(keepAliveSwitch.isOn, forKey: "backgroundKeepAlive")
        if !keepAliveSwitch.isOn { keepAlive.stop() }
        else if running, UIApplication.shared.applicationState == .active { keepAlive.start() }
    }
    @objc private func appearanceChanged() {
        UserDefaults.standard.set(appearanceControl.selectedSegmentIndex, forKey: "carPlayAppearance")
        applyAppearance()
    }
    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if #unavailable(iOS 17.0) { applyAppearance() }
    }
    /// Sends the wanted day/night state; the receiver keeps it for the next session too.
    private func applyAppearance() {
        // iOS flips light/dark while taking the app-switcher snapshot; ignore changes off screen.
        guard UIApplication.shared.applicationState != .background else { return }
        let choice = ReceiverConfiguration.Appearance(rawValue: appearanceControl.selectedSegmentIndex) ?? .system
        let night: Bool
        switch choice {
        case .system: night = traitCollection.userInterfaceStyle == .dark
        case .light: night = false
        case .dark: night = true
        }
        receiver.setNightMode(night)
    }
    private func makeControlButton(_ control: CarPlayControl) -> UIButton {
        var configuration = UIButton.Configuration.filled()
        configuration.baseBackgroundColor = Native.Color.glass
        configuration.baseForegroundColor = Native.Color.ink
        configuration.image = UIImage(systemName: control.symbol)
        configuration.cornerStyle = .capsule
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .body)
        let button = UIButton(configuration: configuration, primaryAction: UIAction { [weak self] _ in
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            self?.receiver.press(control)
        })
        button.accessibilityLabel = control.title
        button.showsLargeContentViewer = true; button.largeContentTitle = control.title
        return button
    }
    /// The keys worth a button on a touch screen; knob up/down/select stay on keyboards.
    private static let barControls: [CarPlayControl] = [.home, .back, .siri, .previous, .playPause, .next, .hookSwitch]
    private func configureOutputCard(_ card: UIStackView) {
        card.axis = .vertical
        card.spacing = 10
        card.isLayoutMarginsRelativeArrangement = true
        card.directionalLayoutMargins = NSDirectionalEdgeInsets(top: Native.Space.panelPad, leading: Native.Space.panelPad, bottom: Native.Space.panelPad, trailing: Native.Space.panelPad)
        Native.glass(card, radius: Native.Radius.panel)
    }

    @discardableResult
    private func configureConnectionCard(_ card: UIStackView, title: String, symbol: String, color: UIColor,
                                         instructions: String, status: UILabel) -> UILabel {
        configureOutputCard(card)
        let icon = UIImageView(image: UIImage(systemName: symbol))
        icon.tintColor = color
        icon.contentMode = .scaleAspectFit
        icon.widthAnchor.constraint(equalToConstant: 22).isActive = true
        let titleLabel = UILabel()
        titleLabel.text = title
        titleLabel.font = Native.Font.panelTitle
        titleLabel.textColor = Native.Color.ink
        titleLabel.adjustsFontForContentSizeCategory = true
        let header = UIStackView(arrangedSubviews: [icon, titleLabel])
        header.spacing = 8; header.alignment = .center
        let help = UILabel()
        help.text = instructions
        help.font = UIFontMetrics.default.scaledFont(for: Native.Font.subline)
        help.textColor = Native.Color.ink2
        status.font = .preferredFont(forTextStyle: .footnote)
        status.textColor = Native.Color.ink2
        for label in [help, status] {
            label.numberOfLines = 0
            label.adjustsFontForContentSizeCategory = true
        }
        card.addArrangedSubview(header)
        card.addArrangedSubview(help)
        card.addArrangedSubview(status)
        return help
    }


    private func refreshVideoOutputSummary() {
        zeehoCard.isHidden = false
        if !running {
            let address = usesAutomaticZeehoAddress ? "自动查找仪表 IP" : "仪表 IP：\(activeZeehoAddressField.text ?? "192.168.0.1")"
            updateZeehoStatus("等待启动 CarPlay · \(address)")
        }
    }
    @objc private func startPictureInPicture() {
        if !pictureInPicture.start() { statusLabel.text = CWL("暂时无法开启画中画") }
    }
    private var displayAspectHeight: CGFloat {
        let plan = planDisplay()
        return CGFloat(plan.height) / CGFloat(plan.width)
    }
    /// 本次构建的标识：版本 + 构建号 · 提交短哈希，例如 1.0.6-ae5i（42 · 6c3b877）。
    /// 提交哈希由 CI 打包时写入 Info.plist 的 AE5iBuildCommit；本地构建没有它时只显示构建号。
    private static func buildIdentity() -> (version: String, build: String) {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "-"
        let build = info["CFBundleVersion"] as? String ?? "-"
        let commit = info["AE5iBuildCommit"] as? String ?? ""
        return (version, commit.isEmpty ? build : "\(build) · \(commit)")
    }

    private func configureDisplay(_ config: inout ReceiverConfiguration) {
        let plan = planDisplay()
        config.rightHandDrive = driveControl.selectedSegmentIndex == 1
        config.width = plan.width; config.height = plan.height
        config.maxFPS = plan.fps; config.videoCodec = plan.codec
        config.widthPhysicalMM = plan.iconWidthMM
        if carButtonSwitch.isOn {
            config.oemIconPNG = customVehicleIcon ?? Self.carButtonIcon
            config.oemIconLabel = String((nameField.text ?? "").prefix(12)).isEmpty ? "极核 AE5i" : String((nameField.text ?? "").prefix(12))
        }
        let identity = Self.buildIdentity()
        log(CWL("版本 {1} 构建 {2}", [identity.version, identity.build]))
        log(CWL("画面计划：{1}×{2} @ {3} FPS {4}（极核 AE5i 6.2 寸）", [String(describing: plan.width), String(describing: plan.height), String(describing: plan.fps), String(describing: plan.codec.displayName)]))
        config.zeehoProfile = .zeehoAE5i
        config.zeehoFrameRate = selectedZeehoAE5iFrameRate
        config.zeehoVideoMode = .transcode
        config.zeehoStandbyMode = zeehoStandbySwitch.isOn
        config.zeehoBitrate = selectedZeehoAE5iBitrate
        config.zeehoEncodeProfile = selectedZeehoAE5iEncodeProfile
        config.zeehoAutomaticAddress = usesAutomaticZeehoAddress
        config.zeehoAddress = (activeZeehoAddressField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let screen = view.window?.screen ?? UIScreen.main
        let orientation = view.window?.windowScene?.interfaceOrientation
        let rotation: Int
        switch orientation {
        case .landscapeLeft: rotation = 1
        case .portraitUpsideDown: rotation = 2
        case .landscapeRight: rotation = 3
        default: rotation = 0
        }
        config.tailingPhoneInfo = TailingPhoneInfo(package: Bundle.main.bundleIdentifier ?? "CarWithin AE5i",
            versionCode: Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0") ?? 0,
            model: UIDevice.current.model, systemVersion: UIDevice.current.systemVersion,
            width: Int(screen.bounds.width * screen.scale), height: Int(screen.bounds.height * screen.scale), rotation: rotation)
    }
    @objc private func toggleSettings() { revealSettings() }
    @objc private func driveChanged() {
        UserDefaults.standard.set(driveControl.selectedSegmentIndex == 1, forKey: "rightHandDrive")
    }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .all }
    @objc private func showFullscreen() {
        guard displayedVideo, fullscreenContainer == nil else { return }
        view.endEditing(true)
        NSLayoutConstraint.deactivate(inlineVideoConstraints)
        videoSurface.removeFromSuperview()
        let container = UIView(); container.backgroundColor = .black; container.translatesAutoresizingMaskIntoConstraints = false
        fullscreenContainer = container; view.addSubview(container); container.addSubview(videoSurface)
        videoSurface.translatesAutoresizingMaskIntoConstraints = false
        fullscreenConstraints = [container.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: view.trailingAnchor), container.topAnchor.constraint(equalTo: view.topAnchor),
            container.bottomAnchor.constraint(equalTo: view.bottomAnchor), videoSurface.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            videoSurface.trailingAnchor.constraint(equalTo: container.trailingAnchor), videoSurface.topAnchor.constraint(equalTo: container.topAnchor),
            videoSurface.bottomAnchor.constraint(equalTo: container.bottomAnchor)]
        NSLayoutConstraint.activate(fullscreenConstraints)
        if !sessionHasVehicleButton { addFullscreenExitButton(to: container) }
        navigationController?.setNavigationBarHidden(true, animated: false)
        setNeedsStatusBarAppearanceUpdate(); setNeedsUpdateOfHomeIndicatorAutoHidden()
        if UIDevice.current.userInterfaceIdiom == .pad {
            setNeedsUpdateOfSupportedInterfaceOrientations()
            view.window?.windowScene?.requestGeometryUpdate(.iOS(interfaceOrientations: supportedInterfaceOrientations)) { [weak self] _ in
                self?.log(CWL("请把 iPad 旋转到所选方向以获得全屏画面"))
            }
        }
    }

    private func addFullscreenExitButton(to container: UIView) {
        let exit = UIButton(type: .system)
        let icon = UIImage(systemName: "arrow.down.right.and.arrow.up.left", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .medium))
        exit.setImage(icon, for: .normal)
        exit.tintColor = .white
        exit.backgroundColor = .clear
        exit.layer.cornerRadius = 22
        exit.layer.borderWidth = 1
        exit.layer.borderColor = UIColor.white.withAlphaComponent(0.35).cgColor
        exit.layer.shadowColor = UIColor.black.cgColor
        exit.layer.shadowOpacity = 0.8
        exit.layer.shadowRadius = 2
        exit.layer.shadowOffset = .zero
        exit.accessibilityLabel = CWL("退出全屏")
        exit.addTarget(self, action: #selector(hideFullscreen), for: .touchUpInside)
        exit.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(exit)
        fullscreenExitButton = exit

        let constraints = [
            exit.widthAnchor.constraint(equalToConstant: 44), exit.heightAnchor.constraint(equalToConstant: 44),
            exit.topAnchor.constraint(equalTo: container.safeAreaLayoutGuide.topAnchor, constant: 8),
            exit.leadingAnchor.constraint(equalTo: container.safeAreaLayoutGuide.leadingAnchor, constant: 8)]
        NSLayoutConstraint.activate(constraints)
        fullscreenConstraints += constraints
        refreshFullscreenExitButton()
    }
    private func refreshFullscreenExitButton() {
        guard let exit = fullscreenExitButton else { return }
        if exit.alpha < 1 {
            UIView.animate(withDuration: 0.18, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                exit.alpha = 1
            }
        }
        if let fullscreenFadeTimer {
            fullscreenFadeTimer.fireDate = Date(timeIntervalSinceNow: 5)
            return
        }
        let timer = Timer(timeInterval: 5, repeats: false) { [weak self, weak exit] _ in
            self?.fullscreenFadeTimer = nil
            UIView.animate(withDuration: 0.3, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                exit?.alpha = 0.3
            }
        }
        fullscreenFadeTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    @objc private func hideFullscreen() {
        guard let container = fullscreenContainer else { return }
        fullscreenFadeTimer?.invalidate()
        fullscreenFadeTimer = nil
        fullscreenExitButton = nil
        UIView.performWithoutAnimation {
            NSLayoutConstraint.deactivate(fullscreenConstraints)
            fullscreenConstraints = []
            videoSurface.removeFromSuperview()
            container.removeFromSuperview()
            fullscreenContainer = nil
            restoreInlineVideoSurface()
            navigationController?.setNavigationBarHidden(false, animated: false)
            setNeedsUpdateOfSupportedInterfaceOrientations()
            setNeedsStatusBarAppearanceUpdate()
            setNeedsUpdateOfHomeIndicatorAutoHidden()
            view.layoutIfNeeded()
        }
        pictureInPicture.sourceMayBeReady()
    }

    private func restoreInlineVideoSurface() {
        inlineVideoContainer.addSubview(videoSurface)
        inlineVideoConstraints = [
            videoSurface.leadingAnchor.constraint(equalTo: inlineVideoContainer.leadingAnchor),
            videoSurface.trailingAnchor.constraint(equalTo: inlineVideoContainer.trailingAnchor),
            videoSurface.topAnchor.constraint(equalTo: inlineVideoContainer.topAnchor),
            videoSurface.bottomAnchor.constraint(equalTo: inlineVideoContainer.bottomAnchor)
        ]
        NSLayoutConstraint.activate(inlineVideoConstraints)
    }

    @objc private func networkNameChanged() {
        passwordLoadedForSSID = nil
        passwordField.text = ""; openNetworkSwitch.isOn = false; passwordStatus.text = ""
        // No table rebuild while the user is typing an SSID or composing Chinese text.
        refreshNetworkSummary()
    }
    @objc private func loadWiFiPassword() {
        let ssid = ssidField.text ?? ""
        // Merely revisiting the name field must not overwrite an edited password with Keychain.
        guard passwordLoadedForSSID != ssid else { return }
        passwordLoadedForSSID = ssid
        do {
            if let saved = try WiFiCredentials.password(for: ssid) {
                passwordField.text = saved; openNetworkSwitch.isOn = saved.isEmpty
                passwordStatus.text = WiFiCredentials.isTemporary(for: ssid)
                    ? WiFiCredentials.temporaryNotice : CWL("已读取保存的 Wi-Fi 配置")
            }
        } catch {
            if (error as NSError).domain == NSOSStatusErrorDomain,
               (error as NSError).code == Int(errSecMissingEntitlement) {
                passwordStatus.text = CWL("当前签名无法读取钥匙串（-34018）。请手动输入 Wi-Fi 密码，密码仅在本次 App 运行期间保留。")
            } else { passwordStatus.text = CWL("无法读取已保存的密码，请重新输入。") }
        }
    }
    private func refreshNetworkSummary() {
        let name = ssidField.text ?? ""
        connectionHelp.isHidden = false
        if needsNetworkDetails, !name.isEmpty {
            networkSummary.text = CWL("CarPlay Wi-Fi 预设：{1}", [String(describing: name)])
        } else if needsNetworkDetails {
            networkSummary.text = CWL("请在设置中添加或选择 Wi-Fi 预设。")
        } else {
            networkSummary.text = CWL("让两台设备连接同一个 Wi-Fi。")
        }
    }
    @objc private func detectNetwork() { refreshCurrentNetwork(requestPermission: true) }
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard awaitingNetworkPermission, manager.authorizationStatus != .notDetermined else { return }
        awaitingNetworkPermission = false
        guard activeWiFiForm != nil else { return }
        refreshCurrentNetwork(requestPermission: true)
    }
    private func refreshCurrentNetwork(requestPermission: Bool) {
        guard canDetectWiFiName, !running, !waitingForNetwork, !fetchingNetwork, needsNetworkDetails,
              requestPermission || (activeWiFiForm == nil && (ssidField.text ?? "").isEmpty) else { return }
        let authorization = locationManager.authorizationStatus
        if authorization == .notDetermined, requestPermission {
            awaitingNetworkPermission = true; locationManager.requestWhenInUseAuthorization(); return
        }
        guard authorization == .authorizedWhenInUse || authorization == .authorizedAlways else {
            if requestPermission {
                passwordStatus.text = CWL("可以手动填写 Wi-Fi 名称，也可允许定位后自动读取。")
                reloadVisibleSettings()
            }
            return
        }
        fetchingNetwork = true
        let previousSSID = ssidField.text
        let form = activeWiFiForm
        NEHotspotNetwork.fetchCurrent { [weak self] network in
            DispatchQueue.main.async {
                guard let self else { return }; self.fetchingNetwork = false
                guard !self.running, !self.ssidField.isFirstResponder, !self.passwordField.isFirstResponder,
                      self.ssidField.text == previousSSID, self.activeWiFiForm == form, !self.waitingForNetwork else { return }
                guard let network else {
                    if requestPermission {
                        self.passwordStatus.text = CWL("无法读取 Wi-Fi 名称，请手动填写。")
                        self.reloadVisibleSettings()
                    }
                    return
                }
                if self.ssidField.text != network.ssid {
                    self.ssidField.text = network.ssid; self.networkNameChanged(); self.loadWiFiPassword()
                }
                self.refreshNetworkSummary()
                if requestPermission { self.reloadVisibleSettings() }
            }
        }
    }
    @objc private func forgetWiFiPassword() {
        let ssid = ssidField.text ?? ""
        guard !ssid.isEmpty else { return }
        do {
            try WiFiCredentials.forget(ssid)
            WiFiPresetStore.remove(ssid)
            if let next = WiFiPresetStore.selected() { applyWiFiPreset(next) }
            else {
                ssidField.text = ""; passwordField.text = ""; channelField.text = "36"; openNetworkSwitch.isOn = false
                passwordLoadedForSSID = nil
                refreshWiFiPresetMenu(); refreshNetworkSummary()
            }
            passwordStatus.text = CWL("已删除 Wi-Fi 预设“{1}”", [String(describing: ssid)])
        } catch { passwordStatus.text = CWL("无法删除 Wi-Fi 预设：{1}", [String(describing: error.localizedDescription)]) }
    }
    // MARK: - 扫码连接与待命模式

    /// 首页扫码入口状态：已绑定显示 SSID，未绑定提示扫码；绑定一次后不再提示扫码。
    private func refreshQRBinding() {
        if let ssid = ZeehoBindingStore.boundSSID {
            qrBindingLabel.text = CWL("已绑定：{1}", [String(describing: ssid)])
            qrScanButton.setTitle(CWL("重新绑定"), for: .normal)
        } else {
            qrBindingLabel.text = CWL("未绑定车机 Wi-Fi：扫一次码，以后自动连")
            qrScanButton.setTitle(CWL("扫码连接"), for: .normal)
        }
    }

    @objc private func scanQRCode() {
        guard !running, !waitingForNetwork else {
            alert(CWL("请先停止 CarPlay"), CWL("扫码绑定请在停止状态下进行。"))
            return
        }
        let scanner = ZeehoQRScannerViewController()
        scanner.onCancelled = { [weak self] in self?.dismiss(animated: true) }
        scanner.onScanned = { [weak self, weak scanner] text in
            guard let self, let scanner else { return }
            // 解析失败：留在扫码页，提示后点“好”可直接重试（再扫或再从相册选），不用重进。
            guard let binding = ZeehoQRBinding.parse(text) else {
                self.log(CWL("扫码未识别：不是极核仪表的二维码") + "（" + ZeehoQRBinding.safeSummary(text) + "）")
                let alert = UIAlertController(title: CWL("不是极核二维码"),
                    message: CWL("请扫描极核仪表上的二维码（“打开 ZEEHO APP 扫码连接”那个）。用相机直接扫、浏览器打开都会报错，那是正常的。如果一直报这个错，可能是拍屏幕的摩尔纹让个别字符读错了，换个角度或距离重拍一张清晰正对的照片，再从相册选它识别。"),
                    preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: CWL("好"), style: .default) { _ in scanner.resetForRetry() })
                scanner.present(alert, animated: true)
                return
            }
            self.dismiss(animated: true) { self.joinScannedWiFi(binding) }
        }
        present(UINavigationController(rootViewController: scanner), animated: true)
    }

    /// 扫码绑定：加入车机 Wi-Fi，验证真的连上后才存 SSID / MAC / 机型。
    /// 验证失败不存绑定、不报成功（2026-12-09 假成功教训）。
    /// 绑定成功后同时把密码存进 Keychain 并建好 Wi-Fi 预设（2026-12-09 用户批准）：
    /// 这样点“启动本机 CarPlay”时密码栏已有内容，直接启动，不再弹 Wi-Fi 密码绑定。
    /// 密码只存进 iOS 钥匙串（钥匙串不可用时只留本次运行内存），不记日志、不存明文。
    private func joinScannedWiFi(_ binding: ZeehoQRBinding) {
        // 只记 Wi-Fi 名，不记二维码原文和密码。
        log(CWL("已扫到极核二维码，正在加入 Wi-Fi“{1}”…", [String(describing: binding.ssid)]))
        statusLabel.text = CWL("正在加入车机 Wi-Fi“{1}”…", [String(describing: binding.ssid)])
        ZeehoWiFiJoiner.join(ssid: binding.ssid, passphrase: binding.passphrase) { [weak self] error in
            guard let self else { return }
            if let error {
                self.log(CWL("加入车机 Wi-Fi 失败：{1}", [String(describing: error.localizedDescription)]))
                self.alert(CWL("加入 Wi-Fi 失败"), CWL("系统返回：{1}\n\n请重扫一次（拿稳手机、正对仪表、光线好一点），在设置 > 无线局域网里确认“{2}”有没有打勾；或在系统设置里手动连这个 Wi-Fi 再启动。", [String(describing: error.localizedDescription), String(describing: binding.ssid)]))
                self.statusLabel.text = CWL("加入 Wi-Fi 失败，未绑定，请重扫或手动连接后重试")
                return
            }
            // 绑定成功：存 SSID / MAC / 机型；同时把密码存进 Keychain 并建好 Wi-Fi 预设，
            // 点“启动本机 CarPlay”直接过，不再弹 Wi-Fi 密码绑定。
            ZeehoBindingStore.save(ssid: binding.ssid, mac: binding.mac, model: binding.model)
            do {
                try WiFiCredentials.save(binding.passphrase, for: binding.ssid)
            } catch {
                self.log(CWL("扫码绑定：保存 Wi-Fi 密码失败：{1}，启动时仍需手动输入", [String(describing: error.localizedDescription)]))
            }
            WiFiPresetStore.upsert(ssid: binding.ssid, channel: 36, isOpen: false)
            self.applyWiFiPreset(WiFiPreset(ssid: binding.ssid, channel: 36, isOpen: false))
            self.refreshQRBinding()
            self.log(CWL("已加入车机 Wi-Fi“{1}”，绑定完成", [String(describing: binding.ssid)]))
            self.statusLabel.text = CWL("已加入车机 Wi-Fi，点“启动本机 CarPlay”开始投屏")
            self.alert(CWL("绑定成功"), CWL("已加入车机 Wi-Fi“{1}”，以后靠近车机 iPhone 会自动连，不用再扫码。点“启动本机 CarPlay”即可投屏。", [String(describing: binding.ssid)]))
        }
    }

    /// 待命 UI：等 SET 时显示“直接开始投屏 / 取消待命”，其余时间隐藏。
    private func setStandbyUI(_ waiting: Bool) {
        standbyButtons.isHidden = !waiting
        if waiting { statusLabel.text = CWL("已连接仪表，等待按 SET 进入投屏") }
    }

    @objc private func startCastingNow() {
        log(CWL("待命模式：手动开始投屏"))
        receiver.beginCasting()
    }

    @objc private func cancelStandby() {
        log(CWL("已取消待命"))
        stop()
    }

    // MARK: - 车机蓝牙自动唤醒 / 快捷指令 / `*` 退出

    /// 蓝牙唤醒入口（ZeehoBLEWake.onWake）：车机蓝牙连上了。
    /// 抑制由管理器侧判断（新一程清掉、非新一程被拦）；这里只处理“切 Wi-Fi 再启动”。
    /// 已在运行就不重起，避免把正在跑的会话掀翻；但输出失败后进空闲监听时 running
    /// 仍是 true（僵尸态），那时唤醒必须能启动，否则蓝牙回来也连不上（日志 7a2db8df）。
    func handleBLEWake() {
        guard ZeehoBLEWake.isEnabled else { return }
        if running && !exitedIdle {
            log(CWL("[蓝牙唤醒] CarPlay 已在运行，不重复启动"))
            return
        }
        bleWakeWaitTask?.cancel()
        bleWakeWaitTask = Task { [weak self] in
            guard let self else { return }
            let boundSSID = ZeehoBindingStore.boundSSID ?? ""
            // 已在车机 Wi-Fi 上：直接启动。
            if !boundSSID.isEmpty, await self.currentWiFiSSID() == boundSSID {
                self.log(CWL("[蓝牙唤醒] 已连上车机 Wi-Fi，认领配置后启动投屏"))
                await self.claimBikeWiFiOwnership()
                guard !Task.isCancelled, !self.running || self.exitedIdle else { return }
                self.startReceiver(automatic: true)
                return
            }
            // 送外卖回来时手机常还连着店里的 Wi-Fi（KFC/奶茶店）：iOS 不会主动从一个
            // 能上网的网络切到没网的车机 AP，等自动加入永远等不到（构建 51 之前就是这么等的）。
            // 所以蓝牙一连上就主动切：用扫码绑定时存好的密码调 NEHotspotConfiguration
            // 强制加入车机 Wi-Fi（和扫码入网同一条路，带 15 秒验证）。
            // 密码存在本机钥匙串（AfterFirstUnlock，锁屏也能读），只用来入网，不上传。
            // 防抖（日志 c5ed4be3）：BLE 一抖会连着来好几个唤醒，扎堆调 apply() 会被 iOS
            // 同秒拒掉（21:32–21:34 四连败）；已有在飞的就等它出结果，30 秒内刚失败过就跳过。
            // 失败原因必须记下来：构建 52 把 apply() 的错误吞了，7 次失败都不知道为什么。
            let savedPassphrase: String? = !boundSSID.isEmpty ? try? WiFiCredentials.password(for: boundSSID) : nil
            var joinAttempted = false
            var joinError: Error?
            if !boundSSID.isEmpty, let passphrase = savedPassphrase {
                if let inFlight = self.bleWakeJoinTask {
                    self.log(CWL("[蓝牙唤醒] 已有切 Wi-Fi 在进行，等它出结果"))
                    _ = await inFlight.value
                    // 不在这里启动：创建方成功会直接启动；这里等下面的 15 秒轮询看到车机 Wi-Fi 再启动。
                } else if let lastFailed = self.bleWakeJoinLastFailedAt, Date().timeIntervalSince(lastFailed) < 30 {
                    self.log(CWL("[蓝牙唤醒] 30 秒内刚切失败过，这次跳过主动切，等自动加入"))
                } else {
                    self.log(CWL("[蓝牙唤醒] 正在切回车机 Wi-Fi…"))
                    let task = Task<Error?, Never> {
                        await withCheckedContinuation { continuation in
                            ZeehoWiFiJoiner.join(ssid: boundSSID, passphrase: passphrase) { error in
                                continuation.resume(returning: error)
                            }
                        }
                    }
                    self.bleWakeJoinTask = task
                    joinError = await task.value
                    self.bleWakeJoinTask = nil
                    joinAttempted = true
                }
            } else if !boundSSID.isEmpty {
                // 绑了 SSID 但没存下密码（重装后没重扫，或钥匙串读不到）：只能等自动加入。
                self.log(CWL("[蓝牙唤醒] 没有保存的车机 Wi-Fi 密码，等自动加入（重装后需重扫二维码绑定）"))
            }
            // 切网结果先记下来，再查取消——新唤醒取消旧任务时不能把旧结果吞掉
            //（日志 c5ed4be3 里 3 次切网没下文，就是取消后直接 return 了）。
            if joinAttempted {
                if let joinError {
                    self.log(CWL("[蓝牙唤醒] 切回车机 Wi-Fi 失败：{1}", [joinError.localizedDescription]))
                    self.log(CWL("[蓝牙唤醒] 切回车机 Wi-Fi 失败，再等 15 秒看 iOS 会不会自己切回来"))
                    self.bleWakeJoinLastFailedAt = Date()
                } else {
                    self.log(CWL("[蓝牙唤醒] 已切回车机 Wi-Fi，启动投屏"))
                }
            }
            guard !Task.isCancelled, !self.running || self.exitedIdle else { return }
            if joinAttempted, joinError == nil {
                // 刚切完网立刻启动必挂（日志 d35b7a40）：等约 4 秒网络稳定再启动。
                // 蓝牙唤醒在后台，等待不长，后台保活/蓝牙事件窗口够用。
                await self.waitForStableBikeNetwork(source: "蓝牙唤醒")
                guard !Task.isCancelled, !self.running || self.exitedIdle else { return }
                self.startReceiver(automatic: true)
                return
            }
            // 没绑过 SSID：只要有了 Wi-Fi 地址就启动（走设置里的 SSID）。
            // 有绑定但主动切失败：再等 15 秒看 iOS 会不会自己切回来。
            for _ in 0..<30 { // 每 0.5 秒查一次，最多 15 秒
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled, !self.running || self.exitedIdle else { return }
                if !boundSSID.isEmpty {
                    if await self.currentWiFiSSID() == boundSSID {
                        // iOS 自己刚切回来同样是新切网，等稳定再启动（日志 d35b7a40）。
                        await self.waitForStableBikeNetwork(source: "蓝牙唤醒")
                        guard !Task.isCancelled, !self.running || self.exitedIdle else { return }
                        self.startReceiver(automatic: true)
                        return
                    }
                } else if self.localCarPlayAddress != nil {
                    self.log(CWL("[蓝牙唤醒] 已获得 Wi-Fi 地址，启动投屏"))
                    self.startReceiver(automatic: true)
                    return
                }
            }
            guard !Task.isCancelled, !self.running || self.exitedIdle else { return }
            self.log(CWL("[蓝牙唤醒] 15 秒内没等到车机 Wi-Fi，请手动打开 App 点「启动本机 CarPlay」"))
            ZeehoBLEWake.postNotification(title: CWL("极核 CarPlay 等待 Wi-Fi"),
                body: CWL("已连上车机蓝牙，但还没连上车机 Wi-Fi。请打开 App 点「启动本机 CarPlay」。"))
        }
    }

    /// 省电自停（2026-12-08）：运行中每 30 秒查一次，两个触发条件任一满足就自动全停接收：
    /// 1）Wi-Fi 丢失：连续 20 分钟没连上车机 Wi-Fi（既不在绑定 SSID 上，也不在 192.168.0.x 子网）；
    /// 2）无投屏：连续 30 分钟没有在投屏（`*` 软退出停放、开局待命等 SET、探针空等、会话一直没连上）。
    /// 时长是按送外卖定的：朋友离车送餐可能 10 分钟，5/10 分钟会在送餐途中就停掉，
    /// 20/30 分钟留一倍余量；相对之前整晚不关，半小时的后台耗电可忽略。
    /// 停掉后回来自动连：自停不设“用户已退出”抑制（抑制只在按 `*` 时设），
    /// 蓝牙唤醒一直留着；回来时车机蓝牙重连，断开超 30 秒算新的一程，
    /// 会清掉 `*` 的抑制并自动启动投屏（前提是开着“车机蓝牙自动唤醒”且绑了车机蓝牙，CFMOTO-1332 或 ZEEHO-b73faa）。
    /// 实测依据（日志 3b83b654）：05:00 `*` 退出后 App 在后台活了 10 多个小时，
    /// 静音保活还自己反复恢复（15:15、15:20 两次），只等探针——必须有断电自停。
    private var autoStopTask: Task<Void, Never>?
    /// 连续没连上车机 Wi-Fi 超过这个秒数就自动停止接收（20 分钟）。
    /// 朋友送外卖时离车可能 10 分钟，5 分钟太短会在送餐途中就停掉——20 分钟留一倍余量。
    private let wifiAbsentTimeoutSeconds: TimeInterval = 1200
    /// 连续没有投屏超过这个秒数就自动停止接收（30 分钟）。
    /// 同上：送外卖离车 10 分钟不能停，30 分钟才停；相对之前整晚不关，30 分钟的后台耗电可忽略。
    private let idleTimeoutSeconds: TimeInterval = 1800

    private func startAutoStopWatchdog() {
        stopAutoStopWatchdog()
        autoStopTask = Task { [weak self] in
            var absentSince: Date?
            var idleSince: Date?
            while let self, !Task.isCancelled, self.running {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                guard !Task.isCancelled, self.running else { return }
                // 触发 1：车机 Wi-Fi 丢失 5 分钟。
                if await self.isOnBikeWiFi() {
                    absentSince = nil
                } else {
                    let now = Date()
                    if let since = absentSince, now.timeIntervalSince(since) >= self.wifiAbsentTimeoutSeconds {
                        self.log(CWL("[省电] 已 20 分钟没连上车机 Wi-Fi，自动停止接收"))
                        DispatchQueue.main.async { [weak self] in self?.stop() }
                        return
                    }
                    if absentSince == nil { absentSince = now }
                }
                // 触发 2：连续 10 分钟没有在投屏（与 Wi-Fi 无关，车机 Wi-Fi 熄火后也不断）。
                if self.receiver.isActivelyCasting() {
                    idleSince = nil
                } else {
                    let now = Date()
                    if let since = idleSince, now.timeIntervalSince(since) >= self.idleTimeoutSeconds {
                        self.log(CWL("[省电] 已 30 分钟没有投屏，自动停止接收"))
                        DispatchQueue.main.async { [weak self] in self?.stop() }
                        return
                    }
                    if idleSince == nil { idleSince = now }
                }
            }
        }
    }

    private func stopAutoStopWatchdog() {
        autoStopTask?.cancel()
        autoStopTask = nil
    }

    /// 是否正连着车机 Wi-Fi。能读到 SSID 且绑过时只信 SSID；
    /// 读不到 SSID（没给定位权限）或没绑过时，退到子网判断——车机永远是 192.168.0.x。
    private func isOnBikeWiFi() async -> Bool {
        if let ssid = await currentWiFiSSID(),
           let bound = ZeehoBindingStore.boundSSID, !bound.isEmpty {
            return ssid == bound
        }
        return localCarPlayAddress?.hasPrefix("192.168.0.") ?? false
    }

    /// 当前 Wi-Fi 名（NEHotspotNetwork）。读不到时返回 nil（没连 Wi-Fi 或没给定位权限）。
    private func currentWiFiSSID() async -> String? {
        await withCheckedContinuation { continuation in
            NEHotspotNetwork.fetchCurrent { network in
                continuation.resume(returning: network?.ssid)
            }
        }
    }

    /// 切回车机 Wi-Fi 后等网络稳定再启动投屏（日志 d35b7a40，构建 63 实测）：
    /// 刚切完网立刻启动必挂——PXC 握手通过但 iOS CarPlay 不连 7000，仪表 10 秒掐会话；
    /// 在车机 Wi-Fi 上待一会儿再启动就秒开。IP/Bonjour/iOS 路由切网后需要几秒稳定。
    /// 等约 4 秒，且本机 IP 是 192.168.0.x 并连续稳定后才返回；超时也返回（不卡死启动，
    /// 后续 startReceiver 自有校验）。已在车机 Wi-Fi 上启动的不走这里，不加等待。
    /// 启动前认领车机 Wi-Fi 配置所有权（构建 68）：已在车机 Wi-Fi 上直接启动的
    /// 路径以前从不 apply，自愈 removeConfiguration 断不掉（日志 29fc8743）。
    /// 没密码就跳过，不挡启动。
    private func claimBikeWiFiOwnership() async {
        let boundSSID = ZeehoBindingStore.boundSSID ?? ""
        let passphrase: String? = !boundSSID.isEmpty ? (try? WiFiCredentials.password(for: boundSSID)) ?? nil : nil
        guard !boundSSID.isEmpty, let passphrase, !passphrase.isEmpty else {
            log(CWL("[Wi-Fi认领] 没绑定或没保存密码，跳过认领"))
            return
        }
        await withCheckedContinuation { continuation in
            ZeehoWiFiJoiner.claimOwnership(ssid: boundSSID, passphrase: passphrase) { continuation.resume() }
        }
    }

    /// Wi-Fi 断开重连自愈（构建 67）：见 onZeehoOutputFailure 注释。
    /// 返回 false = 没绑定/没密码，做不了，调用方走原空闲监听路径。
    private func attemptWiFiResetRecovery() -> Bool {
        let boundSSID = ZeehoBindingStore.boundSSID ?? ""
        let passphrase: String? = !boundSSID.isEmpty ? (try? WiFiCredentials.password(for: boundSSID)) ?? nil : nil
        guard !boundSSID.isEmpty, let passphrase, !passphrase.isEmpty else { return false }
        wifiResetAttempted = true
        log(CWL("[自愈] 启动失败且未出画，模拟重启车机：断开车机 Wi-Fi 再重连重试（只做一次）"))
        statusLabel.text = CWL("连接卡死，正在断开车机 Wi-Fi 重连…")
        stop()
        wifiResetTask = Task { [weak self] in
            guard let self else { return }
            let disconnected: Bool = await withCheckedContinuation { continuation in
                ZeehoWiFiJoiner.disconnect(ssid: boundSSID) { continuation.resume(returning: $0) }
            }
            if Task.isCancelled { return }
            if !disconnected {
                // 没真断就别假装重连（构建 67 教训）：停下明说，让用户手动开关
                // Wi-Fi 冲掉 iOS 卡死状态，再点启动。清掉已尝试标记，下次还能自愈。
                self.log(CWL("[自愈] 断开失败：10 秒内 Wi-Fi 没真断开，停止自动重试"))
                self.statusLabel.text = CWL("自动断开车机 Wi-Fi 失败。请手动关闭再打开 Wi-Fi，等连回车机后点启动投屏。")
                self.wifiResetAttempted = false
                self.wifiResetTask = nil
                return
            }
            self.log(CWL("[自愈] 已真断开车机 Wi-Fi，等 10 秒让 iOS 清掉卡死状态…"))
            // 模拟重启车机 AP 消失时长：断开保持 10 秒再重连，别瞬间漫游回去。
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            if Task.isCancelled { return }
            self.statusLabel.text = CWL("正在重新连接车机 Wi-Fi…")
            let error: Error? = await withCheckedContinuation { continuation in
                ZeehoWiFiJoiner.join(ssid: boundSSID, passphrase: passphrase) { continuation.resume(returning: $0) }
            }
            if Task.isCancelled { return }
            if let error {
                self.log(CWL("[自愈] 重新连接车机 Wi-Fi 失败：{1}", [error.localizedDescription]))
                self.statusLabel.text = CWL("自愈重连失败，请在系统设置里手动连接车机 Wi-Fi 后重试。")
                self.wifiResetTask = nil
                return
            }
            self.log(CWL("[自愈] 已重新连上车机 Wi-Fi，等稳定后重试投屏"))
            await self.waitForStableBikeNetwork(source: "自愈")
            self.wifiResetTask = nil
            if Task.isCancelled || self.running { return }
            self.startReceiver(automatic: true)
        }
        return true
    }

    private func waitForStableBikeNetwork(source: String) async {
        log(CWL("[{1}] 已切回车机 Wi-Fi，等网络稳定再启动投屏", [source]))
        var candidate: String?
        var stableSamples = 0
        for tick in 0..<20 { // 每 0.5 秒查一次，最多等 10 秒
            try? await Task.sleep(nanoseconds: 500_000_000)
            if Task.isCancelled { return }
            let address = localCarPlayAddress
            if address == candidate { stableSamples += 1 } else { candidate = address; stableSamples = 1 }
            // 至少等满约 4 秒（8 个采样），且 IP 在车机子网并连续 3 次不变
            if tick >= 7, let address, address.hasPrefix("192.168.0."), stableSamples >= 3 {
                log(CWL("[{1}] 车机 Wi-Fi 已稳定（{2}），启动投屏", [source, address]))
                return
            }
        }
        log(CWL("[{1}] 等车机 Wi-Fi 稳定超时，仍尝试启动投屏", [source]))
    }

    /// 快捷指令入口：zeeho-carplay://start（URL Scheme）或 App Intent。
    /// 手动拉起，等同于点启动；已在运行就不重起。
    func requestStartFromURL() {
        ZeehoBLEWake.externalStartRequested = false
        log(CWL("快捷指令要求启动极核 CarPlay"))
        if running {
            log(CWL("CarPlay 已在运行，不重复启动"))
            return
        }
        startReceiver(automatic: true)
    }

    /// 快捷指令 Intent 发来的启动请求（通知或 UserDefaults 标记）：消费一次。
    /// 通知和标记都兜底：Intent 在界面建好前跑完时只有标记，界面建好后跑完时通知先到。
    @objc private func consumeExternalStartRequest() {
        guard ZeehoBLEWake.externalStartRequested else { return }
        ZeehoBLEWake.externalStartRequested = false
        requestStartFromURL()
    }

    /// 蓝牙唤醒管理器在界面层之外的日志出口（AppDelegate 接上）。
    func logExternal(_ message: String) { log(message) }

    /// `*` 短按：退出投屏（软退），切待命画面保活。
    /// 不再发 0x20590 control 0——实测 control 0 会让仪表关整个会话
    /// （日志 6aee447d 19:55:46：同一秒 TCP10711 关闭），“会话保持”不成立。
    /// 改走待命画面保活（park）：会话、心跳、视频循环都保持，只把画面换成静态
    /// 待命卡（5 FPS）；投屏进行中按键继续透传，仪表按 SET 直接切回 live。
    /// 待命画面已显示时重复按 `*` 直接忽略（已退出，无需重复停放、不刷日志）。
    /// 抑制（zeehoUserExitedCasting）只拦 App 自己主动发起的重连，
    /// 仪表 SET 发起的恢复不受影响。
    /// 注意：停放时会话万一死了，不再进空闲监听探针（仪表根本没消失，探针等不到），
    /// 而是待命重连；重连 3 次都失败才回退探针。
    func stopFromStarKey() {
        guard running, !exitedIdle, !receiver.isZeehoParked() else { return }
        // 1. 置抑制：蓝牙唤醒 / 其他自动启动不再自己连回来。
        ZeehoBLEWake.setUserExited()
        // 2. 软退出：切待命画面保活，会话保持。
        softParkedAfterStar = true
        receiver.parkZeehoOutput()
        log(CWL("已按 * 退出投屏：仪表显示待命画面；仪表上按 SET 可直接重新进入 CarPlay"))
        statusLabel.text = CWL("已退出投屏（按 *）：仪表显示待命画面，仪表上按 SET 可直接重新进入")
        updateZeehoStatus(CWL("已退出投屏（按 *）：仪表显示待命画面，仪表上按 SET 可直接重新进入；点「重新进入 CarPlay」也可手动重连"))
        startButton.setTitle(CWL("重新进入 CarPlay"), for: .normal)
        startButton.configuration?.image = UIImage(systemName: "play.fill")
    }

    /// 待命画面下按 BACK = 回家：进回家访问模式。
    /// control 0 已由 goHome() 发出（或因没发过 control 1 而跳过）；这里只做界面层状态切换：
    /// 置 homeWaitActive——会话死后走回家访问无限握手重连（handleZeehoHomeWaitFailure），
    /// 不走 `*` 停放的 3 次待命重连 / 空闲监听回退。
    private func goHomeFromStandby() {
        guard running else { return }
        homeWaitActive = true
        homeWaitRounds = 0
        softParkedAfterStar = false
        standbyButtons.isHidden = true
        log(CWL("[回家] 已回原生主界面：握手循环维持连接，仪表上调完设置按 SET 可回 CarPlay"))
        statusLabel.text = CWL("已回原生主界面：正在握手循环维持连接，调完设置按 SET 回 CarPlay")
        updateZeehoStatus(CWL("已回原生主界面：握手循环维持连接，调完设置按 SET 回 CarPlay"))
        startButton.setTitle(CWL("停止 CarPlay"), for: .normal)
        startButton.configuration?.image = UIImage(systemName: "stop.fill")
    }

    /// 回家访问状态变化：waiting = 已连接、握手循环维持中；false = 已切回 live 或已退出回家访问。
    private func handleZeehoHomeWait(_ waiting: Bool) {
        guard running else { return }
        if waiting {
            homeWaitActive = true
            // 每轮握手进入都刷新：handleZeehoHomeWaitFailure 靠它算上轮活了多久。
            lastHomeWaitRoundStartedAt = ProcessInfo.processInfo.systemUptime
            statusLabel.text = CWL("已回原生主界面：正在握手循环维持连接，调完设置按 SET 回 CarPlay")
        } else {
            // 已切回 live（SET 到了）：回家访问结束，`[0x748]==2` 劫持只在导航页，
            // 设置页调参时重连不会把用户拉走（见 native-settings-access.md §2）。
            homeWaitActive = false
            softParkedAfterStar = false
            statusLabel.text = CWL("已恢复投屏")
        }
    }

    /// 回家访问下会话断开：仪表约 11 秒掐断是设计内的循环，无限重连握手，
    /// 不计失败、不回空闲监听；直到回投屏（handleZeehoHomeWait(false)）或看门狗 30 分钟自停。
    /// 构建 46：上轮活不到 2 秒就死时，等满 2 秒再起下一轮——构建 45 实测后半段
    /// 2 秒内连死 16 轮（第 8–23 轮），空转猛冲；正常约 11 秒一轮的不受影响。
    /// 延迟重连走主队列 asyncAfter，期间用户回投屏/停了 App 会因 homeWaitActive/running
    /// 已变而跳过，不会误启动。
    private func handleZeehoHomeWaitFailure(_ message: String) {
        guard running else { return }
        // onHomeWaitFailure 只在回家访问模式下触发；失败本身就证明正在回家访问，
        // 不依赖 homeWaitActive（goHomeFromStandby 是主线程异步回调，可能还没跑到）。
        homeWaitActive = true
        log(message)
        let lived = ProcessInfo.processInfo.systemUptime - lastHomeWaitRoundStartedAt
        guard lived < 2 else {
            startNextHomeWaitRound(failureMessage: message)
            return
        }
        let wait = 2 - lived
        log(String(format: "[回家访问] 上轮只活了 %.1f 秒，等 %.1f 秒再重连（防空转猛冲）", lived, wait))
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self, self.running, self.homeWaitActive else { return }
            self.startNextHomeWaitRound(failureMessage: message)
        }
    }

    /// 起下一轮回家访问握手：计数、记日志、启动接收；启动失败（Wi-Fi 掉了等）
    /// 则回空闲监听探针，探到仪表再重连。
    private func startNextHomeWaitRound(failureMessage: String) {
        // 构建 47：每轮握手开始就刷新计时——构建 46 只在进入 home-wait 时刷新，
        // 没进来的轮次会拿上一轮的旧时间算“活了约 10 秒”，退避从没生效过。
        lastHomeWaitRoundStartedAt = ProcessInfo.processInfo.systemUptime
        homeWaitRounds += 1
        log(CWL("[回家访问] 第 {1} 轮重连握手…", [String(homeWaitRounds)]))
        if startReceiver(automatic: true, forceHomeWait: true) {
            statusLabel.text = CWL("已回原生主界面：正在握手循环维持连接，调完设置按 SET 回 CarPlay")
            return
        }
        // 启动失败（Wi-Fi 掉了等）：回空闲监听探针，探到仪表再重连。
        homeWaitActive = false
        enterExitedIdleListening()
        statusLabel.text = failureMessage
    }

    /// 进空闲监听：每 2 秒探一次仪表 10930。探针本身不重连，
    /// 只有同时满足三条才重连（见 checkExitedIdleProbe）。
    private func enterExitedIdleListening() {
        exitExitedIdleListening()
        exitedIdle = true
        exitedAt = Date()
        // 探测目标在主线程解析好存起来（字段在运行中不可编辑，不会变），
        // 探针任务在后台线程跑，不直接读 UITextField。
        probeTargetIP = zeehoTargetAddressForProbe()
        probeUnavailableStreak = 0
        probeLastUp = true
        probeLastHandshakeAt = .distantPast
        exitedIdleTask = Task { [weak self] in
            while let self, !Task.isCancelled, self.exitedIdle {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard !Task.isCancelled, self.exitedIdle else { break }
                if self.checkExitedIdleProbe() { break }
            }
        }
    }

    /// 出空闲监听：停探针、清状态。全停（stop）和成功启动（startReceiver）时调用。
    private func exitExitedIdleListening() {
        exitedIdleTask?.cancel()
        exitedIdleTask = nil
        exitedIdle = false
        probeTargetIP = nil
    }

    /// 一次探测。返回 true = 已重连（调用方结束循环）。
    /// 重连三条缺一不可：
    /// 1. 静默期已过：退出后 5 秒内不重连——那是退出瞬间的残留广播；
    /// 2. “消失重现”：先有至少 2 次连续探不到（≥4 秒不可达），
    ///    才认定仪表是“走开又回来”（用户按了 SET），而不是一直就在线；
    /// 3. 完整握手成功：仪表 0x70000011 回 status true，接受投屏请求。
    /// 三条里任何一条不满足，都留在空闲监听继续等；仪表一直在线时不自动重连，
    /// 靠手动点「重新进入 CarPlay」。
    private func checkExitedIdleProbe() -> Bool {
        guard let exitedAt, let targetIP = probeTargetIP else { return false }
        guard let localIP = localCarPlayAddress else {
            // 手机不在任何 Wi-Fi 上（离车走远了，只剩 5G）：仪表肯定探不到，算一次“消失”。
            // 不这样计，回来时 streak 是 0，“消失重现”永远不成立，探针永远不重连。
            probeLastUp = false
            probeUnavailableStreak += 1
            return false
        }
        // 第一层：裸连 10930（不发数据，只看监听在不在），每 2 秒一次。
        let up = TailingConnection.probeAnnouncementPort(localIP: localIP, targetIP: targetIP)
        let transitionedUp = up && !probeLastUp
        probeLastUp = up
        if !up {
            probeUnavailableStreak += 1
            return false
        }
        // 第二层：完整握手。只在“刚由断变通”或每 10 秒做一次，
        // 避免每 2 秒发一次投屏请求打扰仪表。
        let now = Date()
        guard transitionedUp || now.timeIntervalSince(probeLastHandshakeAt) >= 10 else { return false }
        probeLastHandshakeAt = now
        guard TailingConnection.probeAnnouncement(localIP: localIP, targetIP: targetIP) else {
            probeUnavailableStreak += 1
            return false
        }
        // 仪表接受投屏请求。静默期内不重连，计数留着（SET 可能就按在静默期内）。
        guard now.timeIntervalSince(exitedAt) >= 5 else { return false }
        guard probeUnavailableStreak >= 2 else {
            // 一直接收得到、从没消失过：仪表没走，SET 没带来新状态，不自动重连。
            // 把计数清零，避免一次瞬断攒下的计数以后误触发。
            probeUnavailableStreak = 0
            return false
        }
        log(CWL("[* 退出] 仪表重新就绪（按 SET 后），正在重新进入 CarPlay…"))
        // 重连失败时留在空闲监听：计数清零，等下一次“消失重现”再试，
        // 避免每 2 秒重试一次、反复发失败通知。
        guard startReceiver(automatic: true) else {
            probeUnavailableStreak = 0
            return false
        }
        return true
    }

    /// 退出监听的探测目标：上次自动发现的仪表 IP，没有就用手动填的仪表 IP，默认 192.168.0.1。
    private func zeehoTargetAddressForProbe() -> String {
        if let saved = UserDefaults.standard.string(forKey: TailingDiscovery.savedAddressKey), !saved.isEmpty {
            return saved
        }
        let manual = (zeehoAddressField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return manual.isEmpty ? "192.168.0.1" : manual
    }

    private func saveSettings(_ config: ReceiverConfiguration) -> Bool {
        let saveWiFi = needsNetworkDetails
        do { if saveWiFi { try WiFiCredentials.save(config.password, for: config.ssid) } }
        catch { statusLabel.text = CWL("无法安全保存 Wi-Fi 密码，请重试。"); return false }
        if saveWiFi {
            passwordStatus.text = WiFiCredentials.savedMessage(for: config.ssid)
            UserDefaults.standard.set(config.ssid, forKey: "wifiSSID")
            UserDefaults.standard.set(Int(config.wifiChannel), forKey: "wifiChannel")
            WiFiPresetStore.upsert(ssid: config.ssid, channel: config.wifiChannel, isOpen: openNetworkSwitch.isOn)
            refreshWiFiPresetMenu()
        }
        saveDisplaySettings()
        UserDefaults.standard.set(pictureInPictureTiming.selectedSegmentIndex != 0, forKey: "pictureInPictureEnabled")
        UserDefaults.standard.set(pictureInPictureTiming.selectedSegmentIndex, forKey: "pictureInPictureTiming")
        saveHeadUnitOutput()
        UserDefaults.standard.set(config.name, forKey: "receiverName")
        return true
    }
    @objc private func testSameDeviceTransport() {
        guard !running else {
            statusLabel.text = CWL("请先停止 CarPlay，再测试本机传输。")
            saveTransportProbeResult(CWL("blocked: CarPlay 正在运行"))
            return
        }
        transportProbeButton.isEnabled = false
        transportProbe.stop()
        do {
            let identifier = "CarWithin-Transport-Probe-\(UUID().uuidString)"
            try transportProbe.start(withIdentifier: identifier, transportType: 2)
            statusLabel.text = CWL("本机传输能力可用")
            log(CWL("CoreAccessories 已创建并发布 protocol-4 iAP2 endpoint"))
            saveTransportProbeResult(CWL("success: CoreAccessories 已发布 protocol-4 iAP2 endpoint"))
        } catch {
            statusLabel.text = CWL("本机传输能力不可用")
            log(CWL("CoreAccessories 传输测试失败：{1}", [String(describing: error.localizedDescription)]))
            saveTransportProbeResult("failure: \(error.localizedDescription)")
        }
        transportProbe.stop()
        transportProbeButton.isEnabled = true
    }
    private func saveTransportProbeResult(_ result: String) {
        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let value = "\(ISO8601DateFormatter().string(from: Date()))\n\(result)\n"
        do {
            try value.write(to: documents.appendingPathComponent("transport-probe.txt"), atomically: true, encoding: .utf8)
        } catch {
            log(CWL("无法保存传输测试结果：{1}", [String(describing: error.localizedDescription)]))
        }
    }
    private func loadIdentity() {
        let importing = ProcessInfo.processInfo.arguments.contains("--import-mfi-identity")
        do {
            if importing {
                identity = try AccessoryIdentityStore.importFromDocuments()
                log(CWL("MFi 身份验证通过并已保存到本机 Keychain"))
                saveIdentityImportResult(CWL("success: MFi 身份已验证并保存到 Keychain"))
            } else if let keychainIdentity = try? AccessoryIdentityStore.load() {
                identity = keychainIdentity
                log(CWL("已从 Keychain 载入 MFi 身份，ECDSA 自检通过"))
            } else {
                identity = try AccessoryIdentityStore.loadFromBundle()
                log(CWL("已从内置资源载入 MFi 身份，ECDSA 自检通过"))
            }
            startButton.isEnabled = true
            statusLabel.text = CWL("可以开始连接")
        } catch {
            identity = nil
            statusLabel.text = CWL("尚未导入有效的 MFi 身份"); startButton.isEnabled = false
            log(CWL("请通过 Documents/IdentityImport 导入 certificate.p7b、leaf.cer 和 private.x963。错误：{1}", [String(describing: error.localizedDescription)]))
            if importing { saveIdentityImportResult("failure: \(error.localizedDescription)") }
        }
    }
    /// AE5i 专用版没有内置 MFi 身份，点设置里的按钮手动导入一次即可。
    /// 文件来自旧版 1.0.6 IPA（Payload/TDSCarKit.app/ 下的 certificate.p7b、
    /// leaf.cer、private.x963），放进“文件”App 的极核 CarPlay/IdentityImport
    /// 文件夹后点导入；成功后存进本机 Keychain，开始按钮随即恢复可用。
    private func importMFiIdentity() {
        guard !running else { alert(CWL("请先停止 CarPlay"), CWL("停止后即可导入 MFi 身份。")); return }
        do {
            identity = try AccessoryIdentityStore.importFromDocuments()
            log(CWL("MFi 身份验证通过并已保存到本机 Keychain"))
            loadIdentity()
            reloadVisibleSettings()
            alert(CWL("导入成功"), CWL("MFi 身份已保存到本机 Keychain，可以开始连接了。"))
        } catch {
            log(CWL("MFi 身份导入失败：{1}", [String(describing: error.localizedDescription)]))
            alert(CWL("导入失败"), error.localizedDescription)
        }
    }

    private func saveIdentityImportResult(_ result: String) {
        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let value = "\(ISO8601DateFormatter().string(from: Date()))\n\(result)\n"
        do {
            try value.write(to: documents.appendingPathComponent("identity-import-result.txt"), atomically: true, encoding: .utf8)
        } catch {
            log(CWL("无法保存身份导入结果：{1}", [String(describing: error.localizedDescription)]))
        }
    }

    @objc private func toggleReceiver() {
        // `*` 退出后的空闲监听中：按钮是“重新进入 CarPlay”，点它就是手动重连，
        // 不走 stop()（那会把本机 CarPlay 也停掉）。重连失败时留在空闲监听，探针继续等仪表 SET。
        if wifiResetTask != nil {
            wifiResetTask?.cancel(); wifiResetTask = nil
            stop(); return
        }
        if exitedIdle { _ = startReceiver(automatic: false); return }
        if running || waitingForNetwork { stop(); return }
        wifiResetAttempted = false
        // 手机还连着别的 Wi-Fi（家里/店里）时不要直接启动：日志 30c1b358 实测，
        // 先在旧网络 IP 上请求 CarPlay、切网后再重启，iOS 侧会话被毒化——
        // PXC 握手次次通过但 CarPlay 永不连 7000，仪表 10 秒掐会话无限循环。
        // 手动启动和蓝牙唤醒一样：先切回车机 Wi-Fi 并验证，再启动投屏。
        let boundSSID = ZeehoBindingStore.boundSSID ?? ""
        let passphrase: String? = !boundSSID.isEmpty ? (try? WiFiCredentials.password(for: boundSSID)) ?? nil : nil
        guard !boundSSID.isEmpty, let passphrase, !passphrase.isEmpty else {
            startReceiver(automatic: false)
            return
        }
        statusLabel.text = CWL("正在切回车机 Wi-Fi…")
        startButton.isEnabled = false
        Task { [weak self] in
            guard let self else { return }
            if await self.currentWiFiSSID() == boundSSID {
                self.log(CWL("[手动启动] 已在车机 Wi-Fi，认领配置后启动投屏"))
                await self.claimBikeWiFiOwnership()
                self.startButton.isEnabled = true
                guard !self.running else { return }
                self.startReceiver(automatic: false)
                return
            }
            self.log(CWL("[手动启动] 当前不在车机 Wi-Fi，先切回再启动投屏"))
            let error: Error? = await withCheckedContinuation { continuation in
                ZeehoWiFiJoiner.join(ssid: boundSSID, passphrase: passphrase) { error in
                    continuation.resume(returning: error)
                }
            }
            if let error {
                self.startButton.isEnabled = true
                self.log(CWL("[手动启动] 切回车机 Wi-Fi 失败：{1}", [error.localizedDescription]))
                self.statusLabel.text = CWL("切回车机 Wi-Fi 失败，请在系统设置里手动连接后重试。")
                return
            }
            // 刚切完网立刻启动必挂（日志 d35b7a40）：等约 4 秒、IP 稳定在 192.168.0.x
            // 再启动；等待期间按钮保持禁用防连点，状态栏说明在等什么。
            self.statusLabel.text = CWL("已切回车机 Wi-Fi，正在准备投屏…")
            await self.waitForStableBikeNetwork(source: "手动启动")
            self.startButton.isEnabled = true
            guard !self.running else { return }
            self.startReceiver(automatic: false)
        }
    }

    /// 启动本机 CarPlay：手动点启动和自动启动（蓝牙唤醒 / 快捷指令 / 仪表按 SET 重连）
    /// 共用同一条路，不另写一套启动逻辑。
    /// - Parameter automatic: true = 后台自动启动（蓝牙唤醒 / 快捷指令 / 仪表 SET 重连）。
    ///   自动启动时不在后台弹设置页，验证失败只记日志 + 发通知；手动点启动保持原有行为。
    /// - Returns: true = 已启动；false = 验证失败没启动（调用方留在原状态）。
    /// 任何一次成功启动都会清掉“用户已退出”抑制（启动本身就是一次有意的重新进入），
    /// 并结束 `*` 退出后的空闲监听。
    @discardableResult
    /// - forceStandby：`true` 时强制待命模式（不看待命开关），
    ///   供 `*` 退出后待命重连用：会话连着、推待命画面保活、等仪表按 SET。
    ///   强制待命重连时不清除 `softParkedAfterStar`（仍在 `*` 停放状态里，
    ///   待命会话一旦失败还要再试；开始投屏时由 onZeehoStandby(false) 清除）。
    /// - forceHomeWait：`true` 时强制回家访问模式（不看任何开关），
    ///   供回家访问握手循环重连用：只握手、不推视频、等原生主界面按 SET。
    private func startReceiver(automatic: Bool, forceStandby: Bool = false, forceHomeWait: Bool = false) -> Bool {
        if !restartingAutomatically { networkRestartCount = 0 }
        clearStartupHint()
        updateCheckTask?.cancel()
        view.endEditing(true)
        let channel = UInt8(channelField.text ?? "") ?? 36
        guard (1...196).contains(channel) else {
            statusLabel.text = CWL("兼容信道请输入 1–196，或留空使用默认值 36。")
            if automatic {
                ZeehoBLEWake.postNotification(title: CWL("极核 CarPlay 未能启动"), body: CWL("兼容信道请输入 1–196，或留空使用默认值 36。请打开 App 检查设置。"))
            } else { revealSettings() }
            return false
        }
        let requiresWiFiCredentials = needsNetworkDetails
        guard !requiresWiFiCredentials || openNetworkSwitch.isOn || !(passwordField.text ?? "").isEmpty else {
            statusLabel.text = CWL("请输入 Wi-Fi 密码；开放网络请选择“无密码”。")
            if automatic {
                ZeehoBLEWake.postNotification(title: CWL("极核 CarPlay 未能启动"), body: CWL("请打开 App 输入 Wi-Fi 密码，或在设置里选“无密码”。"))
            } else { revealSettings(wifi: true) }
            return false
        }
        let password = !requiresWiFiCredentials || openNetworkSwitch.isOn ? "" : (passwordField.text ?? "")
        guard let identity else {
            if automatic {
                log(CWL("自动启动失败：尚未导入 MFi 身份"))
                ZeehoBLEWake.postNotification(title: CWL("极核 CarPlay 未能启动"), body: CWL("尚未导入 MFi 身份，请打开 App 导入。"))
            }
            return false
        }
        guard let address = localCarPlayAddress else {
            // 自动启动时多等一会儿（60 秒）：蓝牙唤醒时 Wi-Fi 可能还在自动加入。
            waitForLocalNetwork(waitingForVehicle: automatic, automatic: automatic)
            return false
        }
        var config = ReceiverConfiguration(name: nameField.text ?? "极核 AE5i", address: address,
            ssid: ssidField.text ?? "", password: password, wifiChannel: channel, audioEnabled: false,
            deviceID: ReceiverConfiguration.deviceIDForNewSession())
        log(CWL("本轮配件端点标识尾号 {1}（每次启动轮换）", [String(config.deviceID.suffix(5))]))
        configureDisplay(&config)
        // `*` 退出后待命重连：不管待命开关，都强制待命（连上、推待命画面保活、等 SET）。
        if forceStandby { config.zeehoStandbyMode = true }
        // 回家访问握手循环重连：只握手、不推视频、等原生主界面按 SET。
        // 同时强制关掉待命开关——两者都开时 start() 会先走待命分支（推卡片、发 control 1），
        // 会把用户从设置页拉走；回家访问必须独占。
        if forceHomeWait { config.zeehoHomeWaitMode = true; config.zeehoStandbyMode = false }
        do { try config.validate(requiresWiFiCredentials: requiresWiFiCredentials) } catch {
                log(CWL("无法启动本机 CarPlay：{1}", [String(describing: error.localizedDescription)]))
            statusLabel.text = error.localizedDescription
            if automatic {
                ZeehoBLEWake.postNotification(title: CWL("极核 CarPlay 未能启动"), body: error.localizedDescription)
            } else { revealSettings() }
            return false
        }
        liveDisplay = DisplayPlan(width: config.width, height: config.height, fps: config.maxFPS,
                                  codec: config.videoCodec, iconWidthMM: config.widthPhysicalMM)
        updateVideoAspect()
        guard saveSettings(config) else { return false }
        sessionHasVehicleButton = CarPlayInfo.vehicleButtonSize(in: config) != nil
        // Activate while foregrounded, before the virtual CarPlay route is selected.
        // Waiting until willResignActive can fail to acquire an audio session on CarAudio.
        if keepAliveSwitch.isOn { keepAlive.start() }
        view.endEditing(true)
        running = true; setEditing(false)
        // 成功启动即清抑制、结束空闲监听（见方法说明）。
        ZeehoBLEWake.clearUserExited()
        exitExitedIdleListening()
        // 强制待命重连（`*` 退出后）不清除停放标志：仍在等 SET 的状态里，
        // 待命会话失败时还要再试；开始投屏时由 onZeehoStandby(false) 清除。
        if !forceStandby { softParkedAfterStar = false }
        // 启动省电自停：连续 5 分钟没连上车机 Wi-Fi，或连续 10 分钟没有投屏，就自动全停。
        startAutoStopWatchdog()
        antBMS.recordingVehicleName = "极核 AE5i"
        antBMS.setReceiving(true)
        startButton.setTitle(CWL("停止 CarPlay"), for: .normal)
        startButton.configuration?.image = UIImage(systemName: "stop.fill")
        statusLabel.text = CWL("正在启动本机 CarPlay…")
        UIApplication.shared.isIdleTimerDisabled = true
        let startupID = UUID()
        localStartupID = startupID
        receiver.onListening = { [weak self] port in
            guard let self, self.running, self.localStartupID == startupID else { return }
            var live = config; live.port = port
            self.sameDevice.start(configuration: live, identity: identity)
        }
        prepareExternalOutput(configuration: config)
        receiver.start(configuration: config, identity: identity)
        watchStartupAddress(address)
        return true
    }
    private var localCarPlayAddress: String? {
        ReceiverConfiguration.wifiIPv4Address()
    }


    private func waitForLocalNetwork(waitingForVehicle: Bool, automatic: Bool = false) {
        waitingForNetwork = true
        setEditing(false)
        startButton.setTitle(CWL("取消连接"), for: .normal)
        statusLabel.text = waitingForVehicle
            ? "正在连接车辆。请在系统设置加入仪表 Wi-Fi。"
            : CWL("正在等待 Wi-Fi 分配 IP 地址…")
        networkStartupTask?.cancel()
        networkStartupTask = Task { [weak self] in
            var candidate: String?
            for _ in 0..<(waitingForVehicle ? 120 : 20) {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled, let self else { return }
                let address = self.localCarPlayAddress
                // 自动启动（蓝牙唤醒）时 App 在后台，不要求前台：CarPlay 本来就能在后台跑，
                // 等的就是 Wi-Fi 地址出现。手动启动保持原有的“前台才重试”。
                if let address, address == candidate, (automatic || UIApplication.shared.applicationState == .active) {
                    self.waitingForNetwork = false
                    self.setEditing(true)
                    self.restartingAutomatically = self.networkRestartCount > 0
                    // 回家访问中 Wi-Fi 掉了又回来：仍进回家访问握手循环，不回 live。
                    self.startReceiver(automatic: automatic, forceHomeWait: self.homeWaitActive)
                    self.restartingAutomatically = false
                    return
                }
                candidate = address
            }
            guard let self else { return }
            self.stop()
            self.statusLabel.text = CWL("未获得 Wi-Fi 地址。请连接正确的 Wi-Fi 后重试。")
        }
    }

    private func watchStartupAddress(_ initialAddress: String) {
        networkStartupTask?.cancel()
        networkStartupTask = Task { [weak self] in
            var candidate: String?
            var stableSamples = 0
            var lostAddress = false
            for _ in 0..<90 {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled, let self, self.running, !self.displayedVideo else { return }
                let address = self.localCarPlayAddress
                self.refreshNetworkSummary()
                if address == nil { lostAddress = true }
                if address != candidate { candidate = address; stableSamples = 0 }
                stableSamples += 1
                guard let address, address != initialAddress || lostAddress, stableSamples >= 3,
                      self.networkRestartCount < 2, UIApplication.shared.applicationState == .active else { continue }
                self.networkRestartCount += 1
                self.log(CWL("启动期间 Wi-Fi 已切换或恢复，使用当前地址重新连接 CarPlay"))
                // 先记下回家访问状态：stop() 会清 homeWaitActive，重连时要靠它恢复。
                let wasHomeWaiting = self.homeWaitActive
                self.stop(keepVehicleNavigation: true)
                self.restartingAutomatically = true
                self.startReceiver(automatic: true, forceHomeWait: wasHomeWaiting)
                self.restartingAutomatically = false
                return
            }
        }
    }


    private func stop(keepVehicleNavigation: Bool = false) {
        if !keepVehicleNavigation {
            antBMS.setReceiving(false)
        }
        // 全停：`*` 退出后的软退出停放 / 空闲监听也结束（探针停掉），蓝牙唤醒的等 Wi-Fi 任务也取消，
        // 否则等 Wi-Fi 一到又会把刚停掉的会话重新拉起来。
        exitExitedIdleListening()
        stopAutoStopWatchdog()
        softParkedAfterStar = false
        homeWaitActive = false
        homeWaitRounds = 0
        bleWakeWaitTask?.cancel()
        bleWakeWaitTask = nil
        localStartupID = nil
        networkStartupTask?.cancel()
        networkStartupTask = nil
        waitingForNetwork = false
        clearStartupHint()
        running = false
        sessionHasVehicleButton = false
        standbyButtons.isHidden = true
        pictureInPicture.stop(); keepAlive.stop(); skippedLocalVideo = false
        hideFullscreen(); videoActions.isHidden = true; controlBar.isHidden = true
        displayedVideo = false; didRequestImmediatePiP = false
        videoSurface.reset(); inlineVideoContainer.isHidden = true
        receiver.onListening = nil; sameDevice.stop(); receiver.stop()
        UIApplication.shared.isIdleTimerDisabled = false; setEditing(true)
        modeChanged()
        statusLabel.text = identity == nil ? CWL("需要导入 MFi 身份") : CWL("已停止")
        log(CWL("CarPlay 接收已停止"))
    }
    private func clearStartupHint() {
        startupHintTask?.cancel()
        startupHintTask = nil
        startupHintGeneration = UUID()
        startupHint.text = nil
        startupHint.isHidden = true
    }

    private func scheduleStartupHint() {
        guard startupHintTask == nil else { return }
        let generation = startupHintGeneration
        let task = DispatchWorkItem { [weak self] in
            guard let self, self.startupHintGeneration == generation, self.running,
                  !self.displayedVideo else { return }
            self.startupHint.text = CWL("连接较久时，可尝试在系统设置中关闭再打开 Wi-Fi。当前仍在继续连接。")
            self.startupHint.isHidden = false
        }
        startupHintTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: task)
    }
    @objc private func modeChanged() {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let headingText = NSMutableAttributedString(string: CWL("本机 CarPlay"))
        if let version {
            headingText.append(NSAttributedString(string: "（\(version)）", attributes: [
                .font: UIFont.monospacedDigitSystemFont(ofSize: 15, weight: .semibold),
                .foregroundColor: Native.Color.ink2
            ]))
        }
        heading.attributedText = headingText
        explanation.text = CWL("无需外接盒子，在本机启动并显示 CarPlay。")
        connectionHelp.text = CWL("先在系统设置连接 Wi-Fi，再在极核 CarPlay选择对应预设。")
        refreshNetworkSummary()
        refreshVideoOutputSummary()
        startButton.isEnabled = identity != nil
        startButton.configuration?.image = UIImage(systemName: "play.fill")
        startButton.setTitle(CWL("启动本机 CarPlay"), for: .normal)
        statusLabel.text = identity == nil ? CWL("需要导入 MFi 身份") : CWL("准备就绪")
        refreshCurrentNetwork(requestPermission: false)
    }
    private func setEditing(_ value: Bool) {
        [nameField, ipField, ssidField, passwordField, channelField].forEach { $0.isEnabled = value }
        openNetworkSwitch.isEnabled = value
        qrScanButton.isEnabled = value
        [iconSizeControl, carButtonSwitch].forEach { $0.isEnabled = value }
        driveControl.isEnabled = value
        transportProbeButton.isEnabled = value
        zeehoAddressField.isEnabled = value
        zeeho62AutomaticSwitch.isEnabled = value
        zeehoAE5iFrameRateControl.isEnabled = value
        zeehoAE5iBitrateControl.isEnabled = value
        zeehoAE5iEncodeProfileControl.isEnabled = value
    }
    @objc private func willResignActive() {
        guard running else { return }
        // Normally already running; retry if foreground activation failed.
        if keepAliveSwitch.isOn { keepAlive.start() }
        // AE5i 私人版：切后台时不暂停手机预览，画中画留着，和静音音频一起保活。
        pictureInPicture.awaitAutomaticStart()
    }
    @objc private func becameActive() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            self?.checkForUpdates(manual: false)
        }
        // 快捷指令 Intent 在界面还没建好时发来的启动请求，回到前台时消费。
        consumeExternalStartRequest()
        pictureInPicture.returnedToForeground()
        receiver.setLocalVideoEnabled(true)
        if running { UIApplication.shared.isIdleTimerDisabled = true }
        resumeLocalVideo()
        pictureInPicture.sourceMayBeReady()
        if running, keepAliveSwitch.isOn { keepAlive.start() }
    }
    @objc private func pictureInPictureTimingChanged() {
        UserDefaults.standard.set(pictureInPictureTiming.selectedSegmentIndex, forKey: "pictureInPictureTiming")
        UserDefaults.standard.set(pictureInPictureTiming.selectedSegmentIndex != 0, forKey: "pictureInPictureEnabled")
        didRequestImmediatePiP = false
        pictureInPicture.cancelPendingStart()
        updatePictureInPicturePolicy()
    }

    private func updatePictureInPicturePolicy() {
        let timing = pictureInPictureTiming.selectedSegmentIndex
        pictureInPicture.setAutomatic(running && displayedVideo && timing != 0)
        guard running, displayedVideo, timing == 2, !didRequestImmediatePiP,
              presentedViewController == nil else { return }
        didRequestImmediatePiP = true
        _ = pictureInPicture.start()
    }

    // MARK: Follow the head unit




    /// The vehicle button on the CarPlay home screen: 120 px, a white scooter on the app's blue.
    private static let carButtonIcon: Data? = {
        let size = CGSize(width: 120, height: 120)
        let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            let colors = [UIColor(red: 0.18, green: 0.55, blue: 1, alpha: 1).cgColor, UIColor(red: 0.04, green: 0.32, blue: 0.86, alpha: 1).cgColor]
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: [0, 1]) {
                context.cgContext.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: size.height), options: [])
            }
            let symbol = UIImage(systemName: "scooter", withConfiguration: UIImage.SymbolConfiguration(pointSize: 58, weight: .semibold))?
                .withTintColor(.white, renderingMode: .alwaysOriginal)
            if let symbol {
                symbol.draw(in: CGRect(x: (size.width - symbol.size.width) / 2, y: (size.height - symbol.size.height) / 2,
                                       width: symbol.size.width, height: symbol.size.height))
            }
        }
        return image.pngData()
    }()
    private func resumeLocalVideo() {
        guard running else { return }
        videoSurface.resumeAfterBackground(skippedFrames: skippedLocalVideo)
        skippedLocalVideo = false
    }
    @objc private func foregrounded() {
        guard running else {
            if !waitingForNetwork { modeChanged() }
            return
        }
        // Light/dark changes were ignored while off screen; send the current state once.
        DispatchQueue.main.async { [weak self] in self?.applyAppearance() }
    }
    @objc private func backgrounded() {
        updateCheckTask?.cancel()
        guard running else { return }
        // willResignActive may have failed to start it (e.g. the session was busy); try once more
        // before deciding the session cannot survive in the background.
        if keepAliveSwitch.isOn, !keepAlive.isRunning, keepAlive.start() { log(CWL("后台保持在进入后台时重试成功")) }
        if canRunInBackground {
            log(keepAlive.isRunning ? CWL("App 已进入后台，CarPlay 继续运行") : CWL("App 已进入后台，由画中画保持运行"))
        } else {
            log(CWL("App 已进入后台且没有画中画或后台保持，iOS 会挂起 App，已停止 CarPlay"))
            stop()
        }
    }
    @objc private func copyLog() { UIPasteboard.general.string = lines.joined(separator: "\n") }
    private func log(_ message: String) {
        let timestamp = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        lines.append("\(timestamp)  \(message)"); if lines.count > 200 { lines.removeFirst(lines.count - 200) }
        if logView.window != nil {
            logView.text = lines.joined(separator: "\n")
            if !logView.text.isEmpty { logView.scrollRangeToVisible(NSRange(location: logView.text.utf16.count - 1, length: 1)) }
        }
        LocalDiagnosticLog.append("\(timestamp)  \(message)")
        NSLog("[CarWithin] %@", message)
    }
}

// MARK: - Settings pages

extension ReceiverViewController {
    /// Initial values and change handlers for every setting control. The controls live on the
    /// settings pages; the rest of this controller reads them directly.

    fileprivate func configureSettingsControls() {
        let defaults = UserDefaults.standard
        if !defaults.bool(forKey: "didApplyLeftHandDefaultV2") {
            defaults.set(false, forKey: "rightHandDrive"); defaults.set(true, forKey: "didApplyLeftHandDefaultV2")
        }
        driveControl.selectedSegmentIndex = defaults.bool(forKey: "rightHandDrive") ? 1 : 0
        driveControl.addTarget(self, action: #selector(driveChanged), for: .valueChanged)
        let savedWidth = defaults.object(forKey: "widthPhysicalMM") as? Int ?? CarPlayInfo.defaultWidthPhysicalMM
        iconSizeControl.selectedSegmentIndex = ReceiverConfiguration.iconSizes.firstIndex { $0.widthMM == savedWidth } ?? 1
        // 车辆按钮默认：关闭（构建 48 起）。主屏顶层按 BACK 会触发车辆按钮（requestUI）
        // 把手机 App 拉到前台；骑车时手机在口袋里，这个按钮只有坏处。用户每次新版都
        // 卸载重装，默认值就是实际值；老版本已存过 carButton=true 的仍显示，不强制改。
        carButtonSwitch.isOn = defaults.object(forKey: "carButton") as? Bool ?? false
        let displayControls: [UIControl] = [iconSizeControl, carButtonSwitch]
        displayControls.forEach { $0.addTarget(self, action: #selector(displaySettingChanged), for: .valueChanged) }
        appearanceControl.selectedSegmentIndex = defaults.integer(forKey: "carPlayAppearance")
        appearanceControl.addTarget(self, action: #selector(appearanceChanged), for: .valueChanged)
        passwordField.isSecureTextEntry = true
        passwordField.textContentType = .password
        ipField.keyboardType = .decimalPad
        // 画中画默认：关闭（构建 45 起）。用户每次新版都卸载重装，默认值就是实际值；
        // 老版本已存过 pictureInPictureEnabled=true 的仍走迁移（timing 1），不强制改。
        let legacyPiPEnabled = defaults.object(forKey: "pictureInPictureEnabled") as? Bool ?? false
        pictureInPictureTiming.selectedSegmentIndex = defaults.object(forKey: "pictureInPictureTiming") as? Int ?? (legacyPiPEnabled ? 1 : 0)
        pictureInPictureTiming.addTarget(self, action: #selector(pictureInPictureTimingChanged), for: .valueChanged)
        keepAliveSwitch.isOn = defaults.object(forKey: "backgroundKeepAlive") as? Bool ?? true
        keepAliveSwitch.addTarget(self, action: #selector(keepAliveChanged), for: .valueChanged)
        zeehoAddressField.text = defaults.string(forKey: "zeehoAddress") ?? "192.168.0.1"
        zeehoAddressField.keyboardType = .decimalPad
        zeehoAddressField.addTarget(self, action: #selector(saveHeadUnitOutput), for: .editingDidEnd)
        zeeho62AutomaticSwitch.isOn = defaults.object(forKey: "zeeho62AutomaticAddress") as? Bool ?? true
        zeeho62AutomaticSwitch.addTarget(self, action: #selector(zeehoAutomaticAddressChanged), for: .valueChanged)
        zeehoStandbySwitch.isOn = defaults.bool(forKey: "zeehoStandbyMode")
        zeehoStandbySwitch.addTarget(self, action: #selector(zeehoStandbyChanged), for: .valueChanged)
        bleWakeSwitch.isOn = ZeehoBLEWake.isEnabled
        bleWakeSwitch.addTarget(self, action: #selector(bleWakeChanged), for: .valueChanged)
        let savedAE5iFrameRate = ZeehoFrameRate(rawValue: defaults.integer(forKey: "zeehoAE4iFrameRate")) ?? .fps60
        zeehoAE5iFrameRateControl.selectedSegmentIndex = ZeehoFrameRate.allCases.firstIndex(of: savedAE5iFrameRate) ?? 0
        zeehoAE5iFrameRateControl.addTarget(self, action: #selector(zeehoAE5iSettingsChanged), for: .valueChanged)
        let savedAE5iBitrate = ZeehoBitrate(rawValue: defaults.integer(forKey: "zeehoAE4iBitrate")) ?? .auto
        zeehoAE5iBitrateControl.selectedSegmentIndex = ZeehoBitrate.allCases.firstIndex(of: savedAE5iBitrate) ?? 0
        zeehoAE5iBitrateControl.addTarget(self, action: #selector(zeehoAE5iSettingsChanged), for: .valueChanged)
        let savedAE5iProfile = ZeehoEncodeProfile(rawValue: defaults.integer(forKey: "zeehoAE4iEncodeProfile")) ?? .baseline
        zeehoAE5iEncodeProfileControl.selectedSegmentIndex = ZeehoEncodeProfile.allCases.firstIndex(of: savedAE5iProfile) ?? 0
        zeehoAE5iEncodeProfileControl.addTarget(self, action: #selector(zeehoAE5iSettingsChanged), for: .valueChanged)
        nameField.addTarget(self, action: #selector(receiverNameChanged), for: .editingDidEnd)
        channelField.keyboardType = .numberPad
        [nameField, ipField, ssidField, passwordField, channelField, zeehoAddressField].forEach {
            $0.returnKeyType = .done
            $0.addTarget($0, action: #selector(UIResponder.resignFirstResponder), for: .editingDidEndOnExit)
            if $0.inputAccessoryView == nil {
                let field = $0
                let toolbar = UIToolbar()
                toolbar.items = [.flexibleSpace(), UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak field] _ in
                    field?.resignFirstResponder()
                })]
                toolbar.sizeToFit()
                field.inputAccessoryView = toolbar
            }
        }
    }
    @objc private func saveHeadUnitOutput() {
        UserDefaults.standard.set(zeehoAddressField.text ?? "", forKey: "zeehoAddress")
        refreshVideoOutputSummary()
    }
    @objc private func zeehoAE5iSettingsChanged() {
        guard !running else { return }
        let defaults = UserDefaults.standard
        defaults.set(selectedZeehoAE5iFrameRate.rawValue, forKey: "zeehoAE4iFrameRate")
        defaults.set(selectedZeehoAE5iBitrate.rawValue, forKey: "zeehoAE4iBitrate")
        defaults.set(selectedZeehoAE5iEncodeProfile.rawValue, forKey: "zeehoAE4iEncodeProfile")
        refreshVideoOutputSummary()
        reloadVisibleSettings()
    }
    @objc private func zeehoAutomaticAddressChanged() {
        UserDefaults.standard.set(zeeho62AutomaticSwitch.isOn, forKey: "zeeho62AutomaticAddress")
        refreshVideoOutputSummary()
        reloadVisibleSettings()
    }
    @objc private func zeehoStandbyChanged() {
        UserDefaults.standard.set(zeehoStandbySwitch.isOn, forKey: "zeehoStandbyMode")
        reloadVisibleSettings()
    }

    /// 蓝牙唤醒总开关：开 = 申请通知权限并开始连接已绑定设备；
    /// 关 = 停扫描、断开本 App 的蓝牙连接（绑定保留，重开不用再扫）。
    @objc private func bleWakeChanged() {
        ZeehoBLEWake.shared.setWakeEnabled(bleWakeSwitch.isOn)
        reloadVisibleSettings()
    }
    @objc private func receiverNameChanged() {
        guard !running else { return }
        UserDefaults.standard.set(nameField.text ?? "极核 AE5i", forKey: "receiverName")
    }

    /// Shows settings and, when needed, takes the user to the relevant connection settings.
    func revealSettings(wifi: Bool = false) {
        view.endEditing(true)
        if let navigation = settingsNavigation {
            if wifi, activeWiFiForm == nil {
                navigation.popToRootViewController(animated: false)
                navigation.pushViewController(wifiPage(), animated: true)
            }
            return
        }
        let root = rootSettingsPage()
        let navigation = UINavigationController(rootViewController: root)
        navigation.navigationBar.prefersLargeTitles = true
        Native.transparentNavigationBar(navigation.navigationBar)
        root.navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in
            self?.settingsNavigation?.view.endEditing(true)
            self?.settingsNavigation?.dismiss(animated: true) { self?.settingsDismissed() }
        })
        navigation.presentationController?.delegate = self
        if wifi { navigation.pushViewController(wifiPage(), animated: false) }
        settingsNavigation = navigation
        present(navigation, animated: true)
    }

    fileprivate func settingsDismissed() {
        view.endEditing(true)
        UserDefaults.standard.set(nameField.text ?? "极核 AE5i", forKey: "receiverName")
        saveHeadUnitOutput()
        refreshNetworkSummary(); refreshVideoOutputSummary(); updateVideoAspect()
        updatePictureInPicturePolicy()
    }

    private var editingLockedFooter: String? { running ? CWL("CarPlay 运行中，停止后才能修改这些设置。") : nil }
    private func onOff(_ toggle: UISwitch) -> () -> String? { { toggle.isOn ? CWL("开") : CWL("关") } }
    private func page(_ title: String, _ build: @escaping () -> [SettingsSection]) -> SettingsPageController {
        SettingsPageController(title: title, build: build)
    }
    private func alert(_ title: String, _ message: String) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: CWL("好"), style: .default))
        (settingsNavigation ?? self).present(alert, animated: true)
    }

    private func aboutLinks() -> [SettingsRow] {
        [
            .externalLink(CWL("GitHub 项目"), icon: ("chevron.left.forwardslash.chevron.right", .systemIndigo)) {
                UIApplication.shared.open(Self.projectURL)
            },
            .action(CWL("检查更新"), icon: ("arrow.clockwise.circle.fill", Native.Color.ink2), detail: { [unowned self] in
                self.checkingForUpdates ? CWL("检查中…") : nil
            }) { [unowned self] in self.checkForUpdates() },
        ]
    }



    private func usagePage() -> SettingsPageController {
        page(CWL("使用说明")) { [
            SettingsSection(CWL("1. 先连仪表 Wi-Fi"), [
                .guide(CWL("加入仪表 Wi-Fi"), icon: ("wifi", Native.Color.ink2),
                       CWL("在 iPhone 设置里加入极核 AE5i 的仪表 Wi-Fi，再回到极核 CarPlay。")),
                .guide(CWL("选择同名预设"), icon: ("list.bullet", Native.Color.ink2),
                       CWL("在「Wi-Fi 预设」选择刚连的网络。第一次用，在「Wi-Fi 与网络」添加。"))
            ]),
            SettingsSection(CWL("2. 启动本机 CarPlay"), [
                .guide(CWL("点启动"), icon: ("play.circle", Native.Color.ink2),
                       CWL("点首页「启动本机 CarPlay」，再去极核 APP 打开仪表投屏导航。仪表出画后立刻切回或划掉极核 APP。")),
                .guide(CWL("锁屏继续运行"), icon: ("lock.fill", Native.Color.ink2),
                       CWL("锁屏前，在 iPhone「设置 › 通用 › CarPlay › 极核 AE5i」打开「锁定时允许 CarPlay」。"))
            ]),
            SettingsSection(CWL("3. 常见问题"), [
                .guide(CWL("卡在正在连接"), icon: ("arrow.clockwise", Native.Color.ink2),
                       CWL("核对 iPhone 连的 Wi-Fi 和预设是否同名。仍连不上，关开一次 Wi-Fi，回到 App 重新启动。")),
                .guide(CWL("仪表没有画面"), icon: ("display", Native.Color.ink2),
                       CWL("确认仪表已打开投屏，并在「输出设置」核对仪表 IP。先结束其他投屏。"))
            ])
        ] }
    }
    private var installedAppVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    private var canAutomaticallyCheckUpdates: Bool {
        UIApplication.shared.applicationState == .active && !running
            && viewIfLoaded?.window != nil && presentedViewController == nil
    }

    private func checkForUpdates(manual: Bool = true) {
        guard UIApplication.shared.applicationState == .active, !checkingForUpdates else { return }
        if !manual {
            guard canAutomaticallyCheckUpdates, AppUpdatePolicy().shouldCheck() else { return }
        }
        checkingForUpdates = true
        reloadVisibleSettings()
        updateCheckTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.checkingForUpdates = false
                self.updateCheckTask = nil
                self.reloadVisibleSettings()
            }
            do {
                let release = try await AppReleaseService().latest()
                try Task.checkCancellation()
                guard UIApplication.shared.applicationState == .active else { return }
                if manual {
                    guard self.settingsNavigation?.viewIfLoaded?.window != nil else { return }
                    AppUpdatePolicy().succeeded()
                    self.showVersionDetails(release, automatic: false)
                } else {
                    guard self.canAutomaticallyCheckUpdates else { return }
                    AppUpdatePolicy().succeeded()
                    if AppUpdatePolicy().shouldOffer(release, installedBuild: Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0") ?? 0) {
                        self.showVersionDetails(release, automatic: true)
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                AppUpdatePolicy().failed()
                if manual, self.settingsNavigation?.viewIfLoaded?.window != nil {
                    self.alert(CWL("检查更新失败"), error.localizedDescription)
                }
            }
        }
    }


    private func showVersionDetails(_ release: AppRelease, automatic: Bool) {
        let details = ReleaseDetailView(
            release: release, installed: installedAppVersion, latestTag: release.tag_name,
            canDownload: { [weak self] in
                self?.running == false && UIApplication.shared.applicationState == .active
            }, automatic: automatic, close: { [weak self] in
                self?.updateSheet?.dismiss(animated: true)
            })
        presentReleaseController(UIHostingController(rootView: NavigationStack { details }), automatic: automatic)
    }

    private func presentReleaseController(_ controller: UIViewController, automatic: Bool) {
        let presenter = settingsNavigation ?? self
        guard presenter.presentedViewController == nil else { return }
        controller.modalPresentationStyle = .pageSheet
        controller.sheetPresentationController?.detents = [.large()]
        updateSheet = controller
        updateSheetAutomatic = automatic
        controller.presentationController?.delegate = self
        presenter.present(controller, animated: true)
    }

    // MARK: Root

    fileprivate func rootSettingsPage() -> SettingsPageController {
        page(CWL("设置")) { [unowned self] in
            var connection: [SettingsRow] = [
                .page(CWL("使用说明"), icon: ("book.fill", Native.Color.ink2)) { [unowned self] in self.usagePage() }
            ]
            if needsNetworkDetails {
                connection.append(.page(CWL("Wi-Fi 与网络"), icon: ("wifi", Native.Color.ink2), detail: { [unowned self] in
                    self.running || self.waitingForNetwork ? nil : CWL("添加")
                }) { [unowned self] in self.wifiForm(adding: true) })
            }
            connection.append(.page(CWL("Wi-Fi 预设"), icon: ("list.bullet", Native.Color.ink2), detail: { WiFiPresetStore.selected()?.ssid ?? CWL("未选择") }) { [unowned self] in self.presetsPage() })
            connection.append(.page(CWL("输出设置"), icon: ("slider.horizontal.3", Native.Color.ink2)) { [unowned self] in self.headUnitPage() })
            connection.append(.page(CWL("固件推送"), icon: ("arrow.down.circle.fill", Native.Color.ink2)) { [unowned self] in FirmwarePushViewController() })
            connection.append(.page(CWL("车机蓝牙自动唤醒"), icon: ("bluetooth", Native.Color.ink2), detail: {
                guard ZeehoBLEWake.isEnabled else { return CWL("关闭") }
                return ZeehoBLEWake.boundName ?? CWL("已开启，未绑定")
            }) { [unowned self] in self.bleWakePage() })
            return [
                SettingsSection(CWL("连接与输出"), connection),
                SettingsSection("CarPlay", [
                    .page(CWL("画面"), icon: ("rectangle.on.rectangle", Native.Color.ink2), detail: { CWL("仪表固定尺寸") }) { [unowned self] in self.displayPage() },
                    .control(CWL("CarPlay 外观"), icon: ("circle.lefthalf.filled", Native.Color.ink2), appearanceControl),
                    .page(CWL("声音"), icon: ("speaker.wave.2.fill", Native.Color.ink2), detail: { CWL("iPhone 输出") }) { [unowned self] in self.soundPage() },
                    .control(CWL("驾驶位"), icon: ("steeringwheel", Native.Color.ink2), driveControl),
                    .page(CWL("车辆"), icon: ("car.fill", Native.Color.ink2)) { [unowned self] in self.vehiclePage() }
                ]),
                SettingsSection("电池", [
                    .page("电池与 BMS", icon: ("battery.100", Native.Color.ink2)) { [unowned self] in self.antBMS.settingsPage() }
                ]),
                SettingsSection(CWL("后台与画中画"), footer: CWL("锁屏前，请在 iPhone「设置 › 通用 › CarPlay › 极核 AE5i」中打开「锁定时允许 CarPlay」。后台运行会增加耗电。画中画仅显示实时画面。离开 App 时自动开启需打开 iPhone「设置 › 通用 › 画中画」中的自动选项。"), [
                    .control(CWL("锁屏与后台继续运行"), icon: ("lock.fill", Native.Color.ink2), keepAliveSwitch),
                    .control(CWL("画中画开启时机"), icon: ("pip.fill", .systemIndigo), pictureInPictureTiming)
                ]),
                SettingsSection(CWL("支持"), [
                    .externalLink(CWL("关注作者"), icon: ("heart.fill", Native.Color.ink2), detail: CWL("muse.ai")) {
                        UIApplication.shared.open(Self.authorURL)
                    },
                    .page(CWL("诊断与实验"), icon: ("stethoscope", Native.Color.ink2)) { [unowned self] in self.diagnosticsPage() },
                    .externalLink(CWL("意见反馈"), icon: ("bubble.left.and.bubble.right.fill", Native.Color.ink2)) {
                        UIApplication.shared.open(Self.feedbackURL)
                    },
                    .page(CWL("关于"), icon: ("info.circle.fill", Native.Color.ink2)) { [unowned self] in self.aboutPage() }
                ])
            ]
        }
    }

    // MARK: CarPlay 画面


    fileprivate func displayPage() -> SettingsPageController {
        page(CWL("画面")) { [unowned self] in
            let plan = planDisplay()
            return [
                SettingsSection(CWL("极核 AE5i 6.2 寸"), [
                    .info(CWL("仪表画面"), "1024×488 / 1024×600 · H.264 · 目标 \(selectedZeehoAE5iFrameRate.rawValue) FPS"),
                    .info(CWL("下次启动"), "\(plan.width)×\(plan.height) · \(plan.fps) FPS · \(plan.codec.displayName)")
                ]),
                SettingsSection(CWL("图标"), [.control(CWL("CarPlay 图标大小"), icon: ("square.grid.2x2.fill", Native.Color.ink2), iconSizeControl)])
            ]
        }
    }
    /// Third level: screens CWL("跟随车机") has recorded. Tap to tick, swipe to delete.


    // MARK: 声音 / 车辆


    fileprivate func soundPage() -> SettingsPageController {
        page(CWL("声音")) { [unowned self] in
            [SettingsSection(footer: SoundOutput.phone.explanation + " 停止 CarPlay 后普通音乐仍无声时，先在这里或控制中心选中耳机，并检查媒体音量。", [
                .info(CWL("声音输出"), CWL("由 iPhone 输出")),
                .info("当前声音路由", audioRouteDescription),
                .control("选择耳机或扬声器", icon: ("headphones", Native.Color.ink2), audioRoutePicker)
            ])]
        }
    }
    fileprivate func vehiclePage() -> SettingsPageController {
        page(CWL("车辆")) { [unowned self] in
            var sections: [SettingsSection] = []
            sections.append(SettingsSection(footer: CWL("车辆名称显示在 iPhone 的 CarPlay 车辆列表中。"), [
                .field(CWL("车辆名称"), nameField, placeholder: "极核 AE5i")
            ]))
            var button: [SettingsRow] = [.control(CWL("显示车辆按钮"), icon: ("scooter", Native.Color.ink2), carButtonSwitch)]
            if let data = customVehicleIcon ?? Self.carButtonIcon, let image = UIImage(data: data) {
                let thumbnail = UIImageView(image: image)
                thumbnail.layer.cornerRadius = 8
                thumbnail.clipsToBounds = true
                thumbnail.widthAnchor.constraint(equalToConstant: 36).isActive = true
                thumbnail.heightAnchor.constraint(equalToConstant: 36).isActive = true
                let preview = UILabel()
                preview.text = customVehicleIcon == nil ? CWL("当前图标 · 默认") : CWL("当前图标 · 自选图片")
                preview.font = .preferredFont(forTextStyle: .body)
                let row = UIStackView(arrangedSubviews: [thumbnail, preview])
                row.spacing = 12; row.alignment = .center
                button.append(.view(row))
            }
            if importingVehicleIcon {
                button.append(.info(CWL("正在读取照片…"), ""))
            } else if !running {
                button.append(.action(CWL("从照片选择图标"), icon: ("photo", Native.Color.ink2)) { [unowned self] in
                    self.pickVehicleIcon()
                })
                if customVehicleIcon != nil {
                    button.append(.action(CWL("恢复默认图标")) { [unowned self] in
                        UserDefaults.standard.removeObject(forKey: Self.customVehicleIconKey)
                        self.reloadVisibleSettings()
                    })
                }
            }
            let footer = running ? CWL("停止 CarPlay 后可更换图标。") : CWL("图片会居中裁成正方形，下次启动 CarPlay 时生效。")
            sections.append(SettingsSection(CWL("CarPlay 车辆按钮"), footer: footer, button))
            return sections
        }
    }

    private func pickVehicleIcon() {
        guard !running, !importingVehicleIcon else { return }
        var configuration = PHPickerConfiguration()
        configuration.filter = .images
        configuration.selectionLimit = 1
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = self
        (settingsNavigation ?? self).present(picker, animated: true)
    }

    private static func vehicleIconPNG(at url: URL) -> Data? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 512,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { return nil }
        let size = CGSize(width: 120, height: 120)
        let image = UIImage(cgImage: thumbnail)
        let scale = max(size.width / image.size.width, size.height / image.size.height)
        let width = image.size.width * scale
        let height = image.size.height * scale
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).pngData { _ in
            image.draw(in: CGRect(x: (size.width - width) / 2, y: (size.height - height) / 2, width: width, height: height))
        }
    }

    // MARK: Wi-Fi

    fileprivate func wifiPage() -> SettingsPageController { wifiForm(adding: false) }

    private func wifiForm(adding: Bool) -> SettingsPageController {
        let editable = !running && !waitingForNetwork
        let form = UUID()
        let previous = (ssidField.text, passwordField.text, channelField.text,
                        openNetworkSwitch.isOn, passwordLoadedForSSID, passwordStatus.text)
        let isAdding = adding && editable
        if isAdding {
            ssidField.text = ""; passwordField.text = ""; channelField.text = "36"
            openNetworkSwitch.isOn = false; passwordLoadedForSSID = nil; passwordStatus.text = nil
        }
        activeWiFiForm = form
        let title = isAdding ? CWL("添加 Wi-Fi") : editable ? CWL("编辑 Wi-Fi") : CWL("Wi-Fi 与网络")
        let controller = page(title) { [unowned self] in
            var current: [SettingsRow] = []
            if canDetectWiFiName && editable {
                current.append(.action(CWL("读取当前 Wi-Fi"), icon: ("antenna.radiowaves.left.and.right", Native.Color.ink2)) { [unowned self] in
                    guard !self.running else { return }
                    self.detectNetwork()
                })
            }
            var fields: [SettingsRow] = []
            fields += [
                .field(CWL("Wi-Fi 名称"), ssidField),
                .field(CWL("密码"), passwordField, placeholder: CWL("开放网络留空")),
                .control(CWL("开放网络（无密码）"), openNetworkSwitch),
                .field(CWL("兼容信道"), channelField, placeholder: "36")
            ]
            var sections: [SettingsSection] = []
            if !current.isEmpty { sections.append(SettingsSection(current)) }
            sections.append(SettingsSection(footer: editingLockedFooter ?? CWL("返回自动保存。同名网络会更新原预设，兼容信道通常保持 36。"), fields))
            if editable, passwordStatus.text?.isEmpty == false { sections.append(SettingsSection([.note(passwordStatus)])) }
            return sections
        }
        controller.onLeave = { [weak self] in
            guard let self, self.activeWiFiForm == form else { return }
            self.activeWiFiForm = nil
            self.awaitingNetworkPermission = false
            guard editable, !self.running, !self.waitingForNetwork else { return }
            let hasName = !(self.ssidField.text ?? "").isEmpty
            if hasName, self.saveCurrentWiFiPreset() {
                self.refreshNetworkSummary()
                if WiFiCredentials.isTemporary(for: self.ssidField.text ?? "") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                        self?.alert(CWL("Wi-Fi 密码仅本次使用"), WiFiCredentials.temporaryNotice)
                    }
                }
                return
            }
            let reason = hasName ? self.passwordStatus.text : nil
            (self.ssidField.text, self.passwordField.text, self.channelField.text,
             self.openNetworkSwitch.isOn, self.passwordLoadedForSSID, self.passwordStatus.text) = previous
            self.refreshNetworkSummary()
            if let reason {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                    self?.alert(CWL("Wi-Fi 未保存"), reason)
                }
            }
        }
        return controller
    }

    /// Select, edit or remove a saved Wi-Fi preset.
    fileprivate func presetsPage() -> SettingsPageController {
        page(CWL("Wi-Fi 预设")) { [unowned self] in
            let presets = WiFiPresetStore.presets()
            let editable = !running && !waitingForNetwork
            guard !presets.isEmpty else {
                return [SettingsSection(footer: editable ? CWL("添加预设后，切换网络时可直接选用。") : editingLockedFooter, editable ? [
                    .page(CWL("添加 Wi-Fi"), icon: ("plus", Native.Color.ink2)) { [unowned self] in self.wifiForm(adding: true) }
                ] : [])]
            }
            let rows = presets.map { preset in
                var row = SettingsRow.action(preset.ssid) { [unowned self] in if editable { self.applyWiFiPreset(preset) } }
                if preset.isOpen { row.subtitle = { CWL("开放网络") } }
                row.checked = { WiFiPresetStore.selected()?.ssid == preset.ssid }
                row.onDelete = { [unowned self] in
                    guard !self.running else { return }
                    do { try WiFiCredentials.forget(preset.ssid) }
                    catch { self.alert(CWL("删除失败"), CWL("无法删除保存的密码，请重试。")); return }
                    WiFiPresetStore.remove(preset.ssid)
                    if self.ssidField.text == preset.ssid {
                        if let next = WiFiPresetStore.selected() { self.applyWiFiPreset(next) }
                        else {
                            self.ssidField.text = ""; self.passwordField.text = ""
                            self.passwordLoadedForSSID = nil; self.openNetworkSwitch.isOn = false
                            self.refreshNetworkSummary()
                        }
                    }
                }
                if !editable { row.onDelete = nil }
                return row
            }
            var sections = [SettingsSection(footer: editable ? CWL("轻点选用，左滑后确认删除。") : editingLockedFooter, rows)]
            if editable {
                sections.append(SettingsSection([.page(CWL("编辑当前预设"), icon: ("pencil", Native.Color.ink2)) { [unowned self] in self.wifiPage() }]))
            }
            return sections
        }
    }

    // MARK: 输出方式



    fileprivate func headUnitPage() -> SettingsPageController {
        page(CWL("输出设置")) { [unowned self] in
            var rows: [SettingsRow] = []
            rows.append(.control("自动查找仪表 IP", icon: ("network", Native.Color.ink2), zeeho62AutomaticSwitch))
            rows.append(.control(CWL("待命模式：按 SET 再投屏"), icon: ("pause.circle", Native.Color.ink2), zeehoStandbySwitch))
            rows.append(.info(CWL("画面规格"), CWL("AE5i 上报 1024×488（原厂）或 1024×600（改版全屏）· 兼容转码 · 一比一，不缩放")))
            rows.append(.control(CWL("仪表目标帧率"), icon: ("gauge.with.dots.needle.67percent", Native.Color.ink2), zeehoAE5iFrameRateControl))
            rows.append(.control(CWL("编码码率"), icon: ("speedometer", Native.Color.ink2), zeehoAE5iBitrateControl))
            rows.append(.control(CWL("编码档位"), icon: ("film", .systemIndigo), zeehoAE5iEncodeProfileControl))
            rows.append(.info(CWL("当前参数"), "\(selectedZeehoAE5iFrameRate.rawValue) FPS · \(selectedZeehoAE5iBitrate.title) · \(selectedZeehoAE5iEncodeProfile.title)"))
            rows.append(.info(CWL("建议"), CWL("默认 25 FPS / 自动码率 / Baseline。别开 60 FPS：实测 60 FPS 时实际只有约 50 FPS 且更易断，肉眼和 30 帧没差别。画中画开启时机选“离开 App 时”或“出画面后立即”，别选关闭；再到系统设置 → 通用 → 画中画里开“自动开启画中画”。AE5i 切后台时画中画会留着，和静音音频一起保活。")))
            if usesAutomaticZeehoAddress {
                rows.append(.info("仪表 IP", "连接时自动匹配，结果见日志"))
            } else {
                rows.append(.field(CWL("仪表 IP 地址"), activeZeehoAddressField, placeholder: "192.168.0.1"))
            }
            rows.append(.note(zeehoStatus))
            return [SettingsSection(CWL("极核 AE5i 6.2 寸"), footer: CWL("先在极核 CarPlay点“启动本机 CarPlay”。若仪表没出画，保持极核 CarPlay运行，再去极核 APP 打开仪表投屏导航。仪表出画后立刻切回或划掉极核 APP。声音由 iPhone 或蓝牙输出。待命模式：连上仪表后先不投屏，等仪表上按 SET 再开始；仪表不发 SET 时，点首页的“直接开始投屏”。默认关闭，关闭时连上就直接投屏。"), rows)]
        }
    }

    /// 设置页“车机蓝牙自动唤醒”：总开关、绑定状态、扫描入口、快捷指令说明。
    /// 默认关闭，打开后才生效；默认的自动投屏行为不变。
    fileprivate func bleWakePage() -> SettingsPageController {
        page(CWL("车机蓝牙自动唤醒")) { [unowned self] in
            var rows: [SettingsRow] = []
            rows.append(.control(CWL("车机蓝牙自动唤醒"), icon: ("bluetooth", Native.Color.ink2), bleWakeSwitch))
            rows.append(.info(CWL("绑定状态"), ZeehoBLEWake.boundName ?? CWL("未绑定")))
            rows.append(.page(CWL("扫描车机 BLE 蓝牙设备"), icon: ("magnifyingglass", Native.Color.ink2)) { [unowned self] in self.bleWakeScanPage() })
            if ZeehoBLEWake.boundName != nil {
                rows.append(.action(CWL("解除绑定"), icon: ("trash.fill", Native.Color.ink2), destructive: true) { [unowned self] in
                    ZeehoBLEWake.shared.unbind()
                    self.reloadVisibleSettings()
                })
            }
            rows.append(.guide(CWL("怎么用"), icon: ("info.circle.fill", Native.Color.ink2),
                CWL("先点「扫描车机 BLE 蓝牙设备」绑定车机蓝牙（CFMOTO- 或 ZEEHO- 开头），再扫码绑定车机 Wi-Fi（存下密码）。绑定后，上车通电、蓝牙一连，后台 App 自动切回车机 Wi-Fi 并启动投屏，不用掏手机。")))
            rows.append(.guide(CWL("搜不到设备？"), icon: ("questionmark.circle.fill", Native.Color.ink2),
                CWL("先退出极核 App 再扫：ZEEHO App 连着车机蓝牙时，车机可能不广播，扫不到。已绑过的设备不用扫，打开总开关后直接用系统记录重连。")))
            rows.append(.guide(CWL("强杀后台后"), icon: ("exclamationmark.triangle.fill", Native.Color.ink2),
                CWL("iOS 不会为蓝牙事件拉起被划掉的 App：强杀后蓝牙唤醒失效，需手动打开一次 App，或配好快捷指令自动化兜底（见下）。")))
            rows.append(.guide(CWL("快捷指令自动化"), icon: ("bolt.fill", .systemYellow),
                CWL("去 iPhone「快捷指令」→「自动化」→ 新建：触发条件选「蓝牙」连接车机蓝牙（CFMOTO- 或 ZEEHO- 开头）时，动作为「运行『启动极核 CarPlay』」（App 动作）或「打开 URL：zeeho-carplay://start」。配好后即使 App 被清理，上车连蓝牙也能前台拉起。")))
            rows.append(.guide(CWL("经典蓝牙触发"), icon: ("info.circle.fill", Native.Color.ink2),
                CWL("没做：iOS 没有干净的系统 API 告诉 App“某台经典蓝牙设备连上了”，只有音频路由变化——那是任何音频设备切换都会触发的信号，分辨不出是不是车机，也唤不醒被结束的 App。")))
            return [SettingsSection(CWL("车机蓝牙自动唤醒"), footer: CWL("蓝牙一连上就主动切回车机 Wi-Fi：用扫码绑定时保存在本机钥匙串里的密码强制加入，密码不出本机。店里 Wi-Fi 还连着时 iOS 不会自动切回来。15 秒切不过去就发通知提醒手动点启动；重装后需重扫二维码重新保存密码。"), rows)]
        }
    }

    /// 蓝牙扫描页：列出扫到的 CFMOTO-*/ZEEHO-* 设备，点一下绑定。打开即开始扫，离开即停扫。
    fileprivate func bleWakeScanPage() -> SettingsPageController {
        let controller = page(CWL("扫描车机蓝牙")) { [unowned self] in
            var rows: [SettingsRow] = []
            let devices = ZeehoBLEWake.shared.discoveredDevices
            if devices.isEmpty {
                rows.append(.info(CWL("正在扫描…"), CWL("靠近车机，确认车已通电")))
            } else {
                for device in devices {
                    var row = SettingsRow.action(device.name, icon: ("bluetooth", Native.Color.ink2),
                        detail: { device.alreadyConnected ? CWL("已连接（极核 App 可能正连着）") : "信号 \(device.rssi)" }) { [unowned self] in
                        ZeehoBLEWake.shared.bind(identifier: device.identifier)
                        self.reloadVisibleSettings()
                        self.alert(CWL("已绑定"), CWL("已绑定车机蓝牙“{1}”。打开总开关后，上车通电即可自动启动投屏。", [String(describing: device.name)]))
                    }
                    row.checked = { ZeehoBLEWake.boundIdentifier == device.identifier }
                    rows.append(row)
                }
            }
            return [SettingsSection(CWL("车机蓝牙"), footer: CWL("只列 CFMOTO-/ZEEHO- 开头的车机蓝牙（或广播里带 FFE0 服务的设备）。搜不到时先退出极核 App 再扫：ZEEHO App 连着蓝牙时车机可能不广播。已绑过的设备不用再扫，打开总开关后直接用系统记录重连。"), rows)]
        }
        controller.onAppear = { [unowned self] in
            ZeehoBLEWake.shared.onScanResults = { [weak self] in self?.reloadVisibleSettings() }
            ZeehoBLEWake.shared.startScan()
        }
        controller.onLeave = { [unowned self] in
            ZeehoBLEWake.shared.stopScan()
            ZeehoBLEWake.shared.onScanResults = nil
        }
        return controller
    }

    private func prepareExternalOutput(configuration: ReceiverConfiguration) {
        if configuration.zeehoAddress != nil { updateZeehoStatus(CWL("正在连接极核仪表…")) }
    }














    // MARK: 日志 / 实验 / 关于

    fileprivate func logPage() -> SettingsPageController {
        let controller = page(CWL("日志")) { [unowned self] in
            [
                SettingsSection(footer: CWL("最近 200 条，不含 Wi-Fi 密码和 MFi 私钥。"), [.view(logView)]),
                SettingsSection([.action(CWL("复制日志"), icon: ("doc.on.doc.fill", Native.Color.ink2)) { [unowned self] in
                    self.copyLog(); self.alert(CWL("已复制"), CWL("日志已复制到剪贴板。"))
                }, .action(CWL("导出诊断日志"), icon: ("square.and.arrow.up", Native.Color.ink2)) { [unowned self] in
                    LocalDiagnosticLog.export { [weak self] url in
                        guard let self, let url else { return }
                        let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
                        sheet.popoverPresentationController?.sourceView = self.view
                        sheet.popoverPresentationController?.sourceRect = CGRect(x: self.view.bounds.midX, y: self.view.bounds.midY, width: 1, height: 1)
                        var presenter: UIViewController = self
                        while let next = presenter.presentedViewController { presenter = next }
                        presenter.present(sheet, animated: true)
                    }
                }, .action(CWL("清空日志"), icon: ("trash.fill", Native.Color.ink2)) { [unowned self] in
                    // 2026-12-08：点一下直接清空，不弹确认——诊断日志不值钱（导出的文件不受影响），
                    // 测试时清得频繁，确认框是打扰；日志框变空本身就是已清空的反馈。
                    LocalDiagnosticLog.clear { [weak self] in
                        self?.lines.removeAll()
                        self?.logView.text = ""
                    }
                }])
            ]
        }
        logView.constraints.filter { $0.firstAttribute == .height }.forEach { $0.constant = 380 }
        controller.onAppear = { [unowned self] in
            self.logView.text = self.lines.joined(separator: "\n")
            if !self.logView.text.isEmpty { self.logView.scrollRangeToVisible(NSRange(location: self.logView.text.utf16.count - 1, length: 1)) }
        }
        return controller
    }


    private func experimentSections() -> [SettingsSection] {
        [SettingsSection(CWL("实验性功能"), footer: CWL("检查这台 iPhone 是否允许 App 发布本机 iAP2 配件端点（本机 CarPlay 的前提）。CarPlay 运行中不能测试。"), [
            .action(CWL("测试本机传输能力"), icon: ("checkmark.shield.fill", .systemPink), detail: { [unowned self] in self.statusLabel.text }) { [unowned self] in
                self.testSameDeviceTransport()
            }
        ])]
    }
    private func diagnosticsSection() -> SettingsSection {
        var system = utsname(); uname(&system)
        let model = withUnsafeBytes(of: &system.machine) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
        var rows: [SettingsRow] = [
            .page(CWL("日志"), icon: ("doc.text.fill", Native.Color.ink2)) { [unowned self] in self.logPage() },
            .info(CWL("设备"), "\(model) · iOS \(UIDevice.current.systemVersion)"),
            .info(CWL("MFi 身份"), identity != nil ? CWL("已载入") : CWL("未载入"))
        ]
        if identity == nil {
            // AE5i 专用版没有内置 MFi 身份：从旧版 1.0.6 的 IPA 里取出
            // certificate.p7b、leaf.cer、private.x963，放进“文件”App 中
            // CarWithin 文件夹下的 IdentityImport 文件夹，再点这里导入。
            // 导入后存进本机 Keychain，以后重装也不用再导。
            var importRow = SettingsRow.action(CWL("导入 MFi 身份"), icon: ("key.fill", Native.Color.ink2)) { [unowned self] in self.importMFiIdentity() }
            importRow.subtitle = { CWL("先把 certificate.p7b、leaf.cer、private.x963 放进“文件”App 的极核 CarPlay/IdentityImport 文件夹（旧版 1.0.6 IPA 的 Payload/TDSCarKit.app 里有这三个文件）") }
            rows.append(importRow)
        }
        return SettingsSection(CWL("诊断信息"), rows)
    }

    private func diagnosticsPage() -> SettingsPageController {
        page(CWL("诊断与实验")) { [unowned self] in
            experimentSections() + [diagnosticsSection()]
        }
    }

    fileprivate func aboutPage() -> SettingsPageController {
        page(CWL("关于")) { [unowned self] in
            [
                SettingsSection([.view(self.aboutIdentityCard())]),
                SettingsSection(footer: "Copyright © 2026 xmz28", self.aboutLinks())
            ]
        }
    }

    private func aboutIdentityCard() -> UIView {
        let info = Bundle.main.infoDictionary ?? [:]
        let primaryIcon = (info["CFBundleIcons"] as? [String: Any])?["CFBundlePrimaryIcon"] as? [String: Any]
        let iconName = (primaryIcon?["CFBundleIconFiles"] as? [String])?.first
        let image = iconName.flatMap { UIImage(named: $0) } ?? Self.carButtonIcon.flatMap { UIImage(data: $0) }
        let icon = UIImageView(image: image)
        icon.contentMode = .scaleAspectFit
        icon.layer.cornerRadius = 17
        icon.layer.cornerCurve = .continuous
        icon.clipsToBounds = true
        icon.isAccessibilityElement = false
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 76),
            icon.heightAnchor.constraint(equalTo: icon.widthAnchor)
        ])
        let name = UILabel()
        name.text = "极核 CarPlay"
        name.font = .preferredFont(forTextStyle: .title2)
        name.adjustsFontForContentSizeCategory = true
        name.accessibilityTraits.insert(.header)
        let version = UILabel()
        let identity = Self.buildIdentity()
        version.text = CWL("版本 {1}（{2}）", [identity.version, identity.build])
        version.font = .preferredFont(forTextStyle: .subheadline)
        version.textColor = .secondaryLabel
        version.adjustsFontForContentSizeCategory = true
        let introduction = UILabel()
        introduction.text = CWL("极核 AE5i 专用：在 iPhone 上启动 CarPlay，投到 AE5i 仪表上查看和操控。")
        introduction.font = .preferredFont(forTextStyle: .subheadline)
        introduction.textColor = .secondaryLabel
        introduction.adjustsFontForContentSizeCategory = true
        introduction.textAlignment = .center
        introduction.numberOfLines = 0

        let card = UIStackView(arrangedSubviews: [icon, name, version, introduction])
        card.axis = .vertical
        card.alignment = .center
        card.spacing = 4
        card.setCustomSpacing(12, after: icon)
        card.setCustomSpacing(12, after: version)
        card.isLayoutMarginsRelativeArrangement = true
        card.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 16, leading: 8, bottom: 16, trailing: 8)
        return card
    }

}

extension ReceiverViewController: UIAdaptivePresentationControllerDelegate {
}

extension ReceiverViewController: PHPickerViewControllerDelegate {
    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        guard let provider = results.first?.itemProvider else {
            picker.dismiss(animated: true)
            return
        }
        let identifier = provider.registeredTypeIdentifiers.first { UTType($0)?.conforms(to: .image) == true }
            ?? UTType.image.identifier
        picker.dismiss(animated: true) { [weak self] in
            self?.importVehicleIcon(from: provider, typeIdentifier: identifier)
        }
    }

    private func importVehicleIcon(from provider: NSItemProvider, typeIdentifier: String) {
        importingVehicleIcon = true
        reloadVisibleSettings()
        provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { [weak self] url, _ in
            let png = url.flatMap(Self.vehicleIconPNG(at:))
            DispatchQueue.main.async {
                guard let self else { return }
                self.importingVehicleIcon = false
                defer { self.reloadVisibleSettings() }
                guard let png else {
                    self.alert(CWL("无法读取图片"), CWL("请选择另一张照片再试。"))
                    return
                }
                UserDefaults.standard.set(png, forKey: Self.customVehicleIconKey)
            }
        }
    }
}
