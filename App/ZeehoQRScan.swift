import AVFoundation
import CoreImage
import NetworkExtension
import PhotosUI
import UIKit
import Vision

/// 极核二维码解析结果。
///
/// 二维码内容是极核后台的 app_download 链接，带车机 Wi-Fi 的 SSID 和密码等参数。
/// 密码只存在这个结构体的内存里；入网成功后调用方把它存进 iOS 钥匙串
/// 并建好 Wi-Fi 预设（2026-12-09 用户批准），点启动直接过。
/// 绝不存 UserDefaults、文件或日志，也不打印二维码原文。
struct ZeehoQRBinding {
    let ssid: String
    /// Wi-Fi 密码：入网成功后存进 iOS 钥匙串（并建 Wi-Fi 预设），不记日志。
    let passphrase: String
    /// 仪表 MAC（仅用于绑定记录/显示）。
    let mac: String?
    /// 机型 id（仅用于绑定记录/显示）。
    let model: String?

    /// 只接受极核后台的 app_download 链接，且必须带 ssid + pwd；其他内容一律拒绝。
    /// 先严格按 URL 解析；严格失败时再宽松取参（见 parseLenient）——拍屏摩尔纹
    /// 可能读错无关参数里的一个字符，导致整条 URL 不合法，但 ssid/pwd 本身是对的。
    static func parse(_ text: String) -> ZeehoQRBinding? {
        if let strict = parseStrict(text) { return strict }
        return parseLenient(text)
    }

    /// 严格解析：整条必须是合法 URL，且 ssid/pwd 非空。
    private static func parseStrict(_ text: String) -> ZeehoQRBinding? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: text), url.scheme == "https",
              url.host == "zhbackend.zeehoev.com", url.path == "/app_download/",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        var params: [String: String] = [:]
        for item in items { if let value = item.value { params[item.name] = value } }
        guard let ssid = params["ssid"], !ssid.isEmpty,
              let passphrase = params["pwd"], !passphrase.isEmpty else { return nil }
        return ZeehoQRBinding(ssid: ssid, passphrase: passphrase, mac: params["mac"], model: params["modelid"])
    }

    /// 宽松解析（兜底）：严格 URL 解析失败时，按子串直接取 ssid/pwd。
    /// 拍屏摩尔纹可能读错无关参数里的一个字符，导致整条 URL 不合法；
    /// 只要前缀对、ssid 是 ZEEHO- 开头、pwd 非空，就认。作者 App 也是宽松取参，
    /// 所以它一次就扫上，而严格解析会被无关参数里的一个错字卡住。
    private static func parseLenient(_ text: String) -> ZeehoQRBinding? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.hasPrefix("https://zhbackend.zeehoev.com/app_download/") else { return nil }
        guard let ssid = queryValue(t, name: "ssid"),
              ssid.hasPrefix("ZEEHO-"), !ssid.isEmpty else { return nil }
        guard let pwd = queryValue(t, name: "pwd"), !pwd.isEmpty else { return nil }
        return ZeehoQRBinding(ssid: ssid, passphrase: pwd,
                              mac: queryValue(t, name: "mac"),
                              model: queryValue(t, name: "modelid"))
    }

    /// 从原始文本里按 `name=value` 取值（到下一个 `&` 或结尾），并做 percent-decode。
    /// 不要求整条是合法 URL，所以无关参数读错一个字符也不影响。
    private static func queryValue(_ text: String, name: String) -> String? {
        guard let range = text.range(of: name + "=") else { return nil }
        let rest = text[range.upperBound...]
        let end = rest.firstIndex(of: "&") ?? rest.endIndex
        let raw = String(rest[..<end])
        return raw.removingPercentEncoding ?? raw
    }

    /// 诊断用摘要：只说长度、极核前缀和参数名是否齐全，绝不含任何参数值、也不含二维码原文。
    /// 用在解析失败的日志里，下次再报“不是极核二维码”时能分清是读错了字符还是扫错了码。
    static func safeSummary(_ text: String) -> String {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefixOK = t.hasPrefix("https://zhbackend.zeehoev.com/app_download/")
        return "长度 \(t.count)，极核前缀：\(prefixOK ? "是" : "否")，含 ssid 参数：\(t.contains("ssid=") ? "是" : "否")，含 pwd 参数：\(t.contains("pwd=") ? "是" : "否")"
    }

    /// 解析失败到哪一步（诊断用）：只说哪道检查不过，不含任何参数值和二维码原文。
    /// 长度 171、前缀对、ssid/pwd 都在却解析失败时，就靠它定位是 URL 坏了、query 坏了、
    /// 还是某个参数值为空（拍屏摩尔纹读错一个分隔符就会这样）。
    static func parseFailureReason(_ text: String) -> String {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: t) else { return "URL 创建失败（有非法字符）" }
        guard url.scheme == "https" else { return "scheme 不是 https" }
        guard url.host == "zhbackend.zeehoev.com" else { return "host 不符" }
        guard url.path == "/app_download/" else { return "path 不符" }
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return "query 解析失败" }
        var params: [String: String] = [:]
        for item in items { if let value = item.value { params[item.name] = value } }
        guard let ssid = params["ssid"], !ssid.isEmpty else { return "ssid 为空或缺失" }
        guard let pwd = params["pwd"], !pwd.isEmpty else { return "pwd 为空或缺失" }
        return "解析成功（不应出现）"
    }
}

/// 一次绑定记录：扫码+入网成功后存 SSID / MAC / 机型。密码绝不存这里。
enum ZeehoBindingStore {
    private static let ssidKey = "zeehoBoundSSID"
    private static let macKey = "zeehoBoundMAC"
    private static let modelKey = "zeehoBoundModel"

    /// 已绑定的车机 Wi-Fi 名；nil = 未绑定。
    static var boundSSID: String? { UserDefaults.standard.string(forKey: ssidKey) }
    static var boundMAC: String? { UserDefaults.standard.string(forKey: macKey) }
    static var boundModel: String? { UserDefaults.standard.string(forKey: modelKey) }

    static func save(ssid: String, mac: String?, model: String?) {
        let defaults = UserDefaults.standard
        defaults.set(ssid, forKey: ssidKey)
        if let mac { defaults.set(mac, forKey: macKey) } else { defaults.removeObject(forKey: macKey) }
        if let model { defaults.set(model, forKey: modelKey) } else { defaults.removeObject(forKey: modelKey) }
    }
}

/// 加入车机 Wi-Fi（NEHotspotConfiguration）。
enum ZeehoWiFiJoiner {
    /// - Parameters:
    ///   - ssid: 车机 Wi-Fi 名（来自扫码）。
    ///   - passphrase: 车机 Wi-Fi 密码（来自扫码）。只用于本次调用，不保存、不记日志。
    ///   - completion: 主线程回调；error 为 nil = 已验证真的连上
    ///     （SSID 对上，且本机拿到 192.168.0.x 地址；读不到 SSID 时退到子网判断）。
    ///
    /// 2026-12-09 假成功教训（日志 51abc3d8）：apply() 回调 error==nil 只表示
    /// iOS 接受了加入请求，不保证真的连上——密码读错一两个字符时也会“成功”，
    /// 手机实际还连着 5G。所以 apply 之后必须轮询验证，15 秒内没连上就报失败，
    /// 绝不存绑定、绝不弹“绑定成功”。之前 23:08 那次“成功”不能证明密码对，
    /// 因为当时手机里本来就存着这个 Wi-Fi。
    /// 认领配置所有权（构建 68）：每次启动投屏前用保存密码重新 apply 一次。
    /// 构建 67 实测（日志 29fc8743）：扫码由 App 加入后，连过其他 Wi-Fi 再回来
    /// 自愈 removeConfiguration 仍断不掉。旧 join() 已在网时走快路直接成功、
    /// 从不 apply，配置所有权从未认领；系统里若还留着手动加入的同名网络，
    /// 移除本 App 配置也不会掉线。apply 结果与 getConfiguredSSIDs 全记日志，
    /// 下次实测能分清是没认领上还是系统合并了用户配置。
    static func claimOwnership(ssid: String, passphrase: String, completion: @escaping () -> Void) {
        let configuration = NEHotspotConfiguration(ssid: ssid, passphrase: passphrase, isWEP: false)
        configuration.joinOnce = false
        NEHotspotConfigurationManager.shared.apply(configuration) { error in
            if let error {
                let ns = error as NSError
                // alreadyAssociated = 已连在这个网络上，apply 被拒但配置在册，算认领到。
                LocalDiagnosticLog.append("[Wi-Fi认领] apply 结果：\(ns.domain) \(ns.code) \(ns.localizedDescription)")
            } else {
                LocalDiagnosticLog.append("[Wi-Fi认领] apply 成功")
            }
            NEHotspotConfigurationManager.shared.getConfiguredSSIDs { ssids in
                LocalDiagnosticLog.append("[Wi-Fi认领] 本 App 已配置 SSID：\(ssids.isEmpty ? "（空）" : ssids.joined(separator: "、"))；含车机：\(ssids.contains(ssid) ? "是" : "否")")
                DispatchQueue.main.async { completion() }
            }
        }
    }

    static func join(ssid: String, passphrase: String, completion: @escaping (Error?) -> Void) {
        // 构建 68：已在目标网络上也不走快路，先 apply 认领所有权再验证，
        // 否则自愈时 removeConfiguration 断不掉（日志 29fc8743）。
        verifyConnected(ssid: ssid, attemptsLeft: 1) { already in
            if already {
                claimOwnership(ssid: ssid, passphrase: passphrase) {
                    DispatchQueue.main.async { completion(nil) }
                }
                return
            }
            let configuration = NEHotspotConfiguration(ssid: ssid, passphrase: passphrase, isWEP: false)
            // 持久加入（默认值）：iOS 把 ZEEHO 网络记进系统已知网络，
            // 以后靠近车机自动连，不用每次扫码。
            configuration.joinOnce = false
            NEHotspotConfigurationManager.shared.apply(configuration) { error in
                if let error {
                    let ns = error as NSError
                    LocalDiagnosticLog.append("[Wi-Fi加入] apply 失败：\(ns.domain) \(ns.code) \(ns.localizedDescription)")
                    DispatchQueue.main.async { completion(error) }
                    return
                }
                LocalDiagnosticLog.append("[Wi-Fi加入] apply 成功，等验证连上")
                // apply 没报错 ≠ 已连上：轮询验证，最多 15 秒（30 次 × 0.5 秒）。
                verifyConnected(ssid: ssid, attemptsLeft: 30) { connected in
                    DispatchQueue.main.async {
                        if connected {
                            completion(nil)
                        } else {
                            LocalDiagnosticLog.append("扫码入网验证失败：15 秒内没连上车机 Wi-Fi“\(ssid)”（SSID 未对上且未拿到 192.168.0.x 地址），可能密码读错，请重扫或手动连接")
                            completion(NSError(domain: "ZeehoWiFiJoiner", code: 1, userInfo: [NSLocalizedDescriptionKey: "系统接受了加入请求，但 15 秒内手机没连上“\(ssid)”（仍显示 5G、没拿到车机地址）。最可能是扫码把密码读错了一两个字符：请拿稳手机、正对仪表重扫一次；或在系统设置里手动连这个 Wi-Fi 再启动。"]))
                        }
                    }
                }
            }
        }
    }

    /// 断开车机 Wi-Fi（构建 67 自愈）：移除本 App apply 过的配置，手机随即掉网，
    /// 模拟重启车机时 AP 消失、Wi-Fi 断开重连对 iOS 侧卡死状态的冲刷。
    /// 注意 removeConfiguration 只移除本 App 添加的配置；用户在系统设置里手动
    /// 连的网络移不掉，那种情况轮询会发现仍连着，回调 false，调用方照常等待后重连。
    /// completion(true) = 已确认真断（SSID 离开且 IP 不再是 192.168.0.x）；
    /// false = 10 秒内没真断。构建 68：remove 前后记 getConfiguredSSIDs，
    /// 轮询每 2 秒记一次当前 SSID/IP，断没断有实证，不假装。
    static func disconnect(ssid: String, completion: @escaping (Bool) -> Void) {
        NEHotspotConfigurationManager.shared.getConfiguredSSIDs { before in
            LocalDiagnosticLog.append("[自愈断开] remove 前本 App 已配置 SSID：\(before.isEmpty ? "（空）" : before.joined(separator: "、"))；含车机：\(before.contains(ssid) ? "是" : "否")")
            NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: ssid)
            LocalDiagnosticLog.append("[自愈断开] 已 removeConfiguration，轮询确认真断（最长 10 秒）")
            verifyDisconnected(ssid: ssid, attemptsLeft: 20, elapsed: 0, completion: completion)
        }
    }

    private static func verifyDisconnected(ssid: String, attemptsLeft: Int, elapsed: Double, completion: @escaping (Bool) -> Void) {
        NEHotspotNetwork.fetchCurrent { network in
            let currentSSID = network?.ssid
            let address = ReceiverConfiguration.wifiIPv4Address()
            let onBikeSubnet = address?.hasPrefix("192.168.0.") ?? false
            // 真断 = SSID 不是车机（或读不到）且 IP 已离开车机子网，两条都满足才算。
            let trulyDisconnected = currentSSID != ssid && !onBikeSubnet
            if trulyDisconnected {
                LocalDiagnosticLog.append("[自愈断开] 已真断（\(String(format: "%.1f", elapsed)) 秒）：当前 SSID \(currentSSID ?? "无")，IP \(address ?? "无")")
                NEHotspotConfigurationManager.shared.getConfiguredSSIDs { after in
                    LocalDiagnosticLog.append("[自愈断开] remove 后本 App 已配置 SSID：\(after.isEmpty ? "（空）" : after.joined(separator: "、"))")
                    DispatchQueue.main.async { completion(true) }
                }
                return
            }
            if Int(elapsed * 2) % 4 == 0 {
                LocalDiagnosticLog.append("[自愈断开] \(String(format: "%.1f", elapsed)) 秒仍连着：SSID \(currentSSID ?? "无")，IP \(address ?? "无")")
            }
            if attemptsLeft <= 1 {
                LocalDiagnosticLog.append("[自愈断开] 10 秒没真断：SSID \(currentSSID ?? "无")，IP \(address ?? "无")")
                DispatchQueue.main.async { completion(false) }
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                verifyDisconnected(ssid: ssid, attemptsLeft: attemptsLeft - 1, elapsed: elapsed + 0.5, completion: completion)
            }
        }
    }

    /// 一次验证：当前 SSID 就是目标即算连上；SSID 读不到时
    /// （没连 Wi-Fi，或没给定位权限导致 fetchCurrent 读不到名），
    /// 退到子网判断——车机永远是 192.168.0.x。SSID 读到了但不是目标时
    /// 不算连上，哪怕地址恰好也在 192.168.0.x（可能是家里同网段的路由器）。
    private static func isConnected(ssid: String, completion: @escaping (Bool) -> Void) {
        NEHotspotNetwork.fetchCurrent { network in
            if let current = network?.ssid {
                completion(current == ssid)
                return
            }
            completion(ReceiverConfiguration.wifiIPv4Address()?.hasPrefix("192.168.0.") ?? false)
        }
    }

    /// 轮询验证：attemptsLeft 次，每次间隔 0.5 秒。
    /// 首轮 attemptsLeft=1 只查一次（已在网上的快路）。
    private static func verifyConnected(ssid: String, attemptsLeft: Int, completion: @escaping (Bool) -> Void) {
        isConnected(ssid: ssid) { connected in
            if connected || attemptsLeft <= 1 {
                completion(connected)
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                verifyConnected(ssid: ssid, attemptsLeft: attemptsLeft - 1, completion: completion)
            }
        }
    }
}

/// 相机扫码页：只扫 QR 码，扫到后把原文交给调用方解析（原文含 Wi-Fi 密码，调用方不得记日志）。
final class ZeehoQRScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate, PHPickerViewControllerDelegate {
    /// 扫到二维码原文时调用一次（调用方负责解析、入网和关闭本页）。
    var onScanned: ((String) -> Void)?
    var onCancelled: (() -> Void)?

    private let session = AVCaptureSession()
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var handled = false
    private let statusLabel = UILabel()
    /// 解析失败后的重试冷却：读错一两个字符很常见（拍屏摩尔纹），1.6 秒内不再重复试同一个坏读。
    private var cooldownUntil = Date.distantPast
    /// 上次把扫码解析失败记进诊断日志的时间：直播每 1.6 秒重试一次，
    /// 不节流会把日志刷满；每 10 秒最多记一次就够诊断用。
    private var lastScanFailLogAt = Date.distantPast

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        title = CWL("扫码连接")
        navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .cancel, primaryAction: UIAction { [weak self] _ in
            self?.onCancelled?()
        })
        let hint = UILabel()
        hint.text = CWL("将极核仪表上的二维码对准框内")
        hint.textColor = .white
        hint.textAlignment = .center
        hint.font = .preferredFont(forTextStyle: .headline)
        hint.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(hint)
        let frame = UIView()
        frame.layer.borderColor = UIColor.white.cgColor
        frame.layer.borderWidth = 2
        frame.layer.cornerRadius = Native.Radius.ribbon
        frame.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(frame)
        statusLabel.textColor = .white
        statusLabel.textAlignment = .center
        statusLabel.font = .preferredFont(forTextStyle: .body)
        statusLabel.numberOfLines = 0
        statusLabel.isHidden = true
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(statusLabel)
        // 相机对不上焦时的备用路：先用系统相机拍一张仪表二维码照片，再从相册选它识别。
        let albumButton = UIButton()
        Native.secondaryButton(albumButton)
        albumButton.setTitle(CWL("从相册选择二维码"), for: .normal)
        albumButton.addAction(UIAction { [weak self] _ in self?.presentPhotoPicker() }, for: .touchUpInside)
        albumButton.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(albumButton)
        let frameSize = min(view.bounds.width, view.bounds.height) * 0.68
        NSLayoutConstraint.activate([
            hint.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 16),
            hint.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            hint.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
            frame.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            frame.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            frame.widthAnchor.constraint(equalToConstant: frameSize),
            frame.heightAnchor.constraint(equalToConstant: frameSize),
            albumButton.topAnchor.constraint(equalTo: frame.bottomAnchor, constant: 24),
            albumButton.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            albumButton.heightAnchor.constraint(equalToConstant: 48),
            statusLabel.topAnchor.constraint(equalTo: albumButton.bottomAnchor, constant: 16),
            statusLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            statusLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24)
        ])
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        startScanning()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        stopScanning()
    }

    private func startScanning() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    if granted { self?.setupSession() } else { self?.showDenied() }
                }
            }
        case .authorized:
            setupSession()
        default:
            showDenied()
        }
    }

    private func setupSession() {
        guard session.inputs.isEmpty else { startRunning(); return }
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else { showUnavailable(); return }
        session.addInput(input)
        configureCamera(device)
        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else { showUnavailable(); return }
        session.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: DispatchQueue.main)
        output.metadataObjectTypes = [.qr]
        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        preview.frame = view.bounds
        view.layer.insertSublayer(preview, at: 0)
        previewLayer = preview
        startRunning()
    }

    private func startRunning() {
        guard !session.isRunning else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in self?.session.startRunning() }
    }

    private func stopScanning() {
        guard session.isRunning else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in self?.session.stopRunning() }
    }

    private func showDenied() {
        statusLabel.text = CWL("相机未授权：请到系统设置 → 极核 CarPlay → 相机，打开后重试。")
        statusLabel.isHidden = false
    }

    private func showUnavailable() {
        statusLabel.text = CWL("当前设备没有可用相机，无法扫码。")
        statusLabel.isHidden = false
    }

    /// 连续自动对焦/曝光 + 弱光增强 + 近焦放大：Pro 机型最近对焦距离较远，
    /// 不放大拍近处的仪表二维码容易糊。做法与作者 App 一致。
    private func configureCamera(_ device: AVCaptureDevice) {
        do {
            try device.lockForConfiguration()
            if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }
            if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
            if device.isLowLightBoostSupported {
                device.automaticallyEnablesLowLightBoostWhenAvailable = true
            }
            applyNearFocusZoom(device)
            device.unlockForConfiguration()
        } catch {}
    }

    /// 适配 Pro 机型较远最近对焦距离：自动适度放大，站在对焦距离外即可清晰拍满车机二维码。
    private func applyNearFocusZoom(_ device: AVCaptureDevice) {
        let minimumFocus = Float(device.minimumFocusDistance)
        guard minimumFocus > 0 else { return }
        let halfFOV = device.activeFormat.videoFieldOfView * .pi / 360
        guard halfFOV > 0 else { return }
        let codeDistance = (20 / 0.68) / tan(halfFOV)
        guard codeDistance > 0, codeDistance < minimumFocus else { return }
        let zoom = min(CGFloat(minimumFocus / codeDistance), device.activeFormat.videoMaxZoomFactor, 3.0)
        device.videoZoomFactor = max(1.0, zoom)
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject],
                         from connection: AVCaptureConnection) {
        // 拍屏摩尔纹很容易读错一两个字符：解析失败不报错、不关页，只等 1.6 秒再试，
        // 等读到干净的码再交出去。作者 App 就是这么做的，之前咱们是读错一次就整页报错。
        guard !handled, Date() >= cooldownUntil else { return }
        let texts = metadataObjects
            .compactMap { $0 as? AVMetadataMachineReadableCodeObject }
            .filter { $0.type == .qr }
            .compactMap { $0.stringValue }
            .filter { !$0.isEmpty }
        guard !texts.isEmpty else { return }
        for text in texts {
            if ZeehoQRBinding.parse(text) != nil {
                handled = true
                stopScanning()
                onScanned?(text)
                return
            }
        }
        cooldownUntil = Date().addingTimeInterval(1.6)
        statusLabel.text = CWL("读到的码不是极核二维码，正在重试…")
        statusLabel.isHidden = false
        // 扫码失败要进诊断日志（之前没记，导出日志看不到扫码失败）：
        // 只记摘要（长度/前缀/参数名）和失败到哪一步，不含任何参数值和二维码原文；每 10 秒最多记一次。
        if let first = texts.first, Date().timeIntervalSince(lastScanFailLogAt) >= 10 {
            lastScanFailLogAt = Date()
            LocalDiagnosticLog.append("扫码解析失败：\(ZeehoQRBinding.safeSummary(first))；原因：\(ZeehoQRBinding.parseFailureReason(first))")
        }
    }

    /// 解析失败后留在扫码页重试：清掉已处理标记，继续直播扫码。
    func resetForRetry() {
        handled = false
        statusLabel.isHidden = true
        startRunning()
    }

    /// 从相册选一张已拍好的仪表二维码照片识别（相机对不上焦时的备用路）。
    /// PHPicker 是系统进程选图，不需要相册权限；照片只用来当场识别，不保存。
    private func presentPhotoPicker() {
        // 之前直播扫到错码也不影响相册识别：清掉标记、停掉直播。
        handled = false
        stopScanning()
        var configuration = PHPickerConfiguration(photoLibrary: .shared())
        configuration.filter = .images
        configuration.selectionLimit = 1
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = self
        present(picker, animated: true)
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        dismiss(animated: true)
        guard !handled, let itemProvider = results.first?.itemProvider,
              itemProvider.canLoadObject(ofClass: UIImage.self) else { return }
        itemProvider.loadObject(ofClass: UIImage.self) { [weak self] object, _ in
            DispatchQueue.main.async {
                guard let self, let image = object as? UIImage else { return }
                guard let text = self.decodeQR(from: image), !text.isEmpty else {
                    LocalDiagnosticLog.append("相册扫码：未识别到二维码")
                    self.showAlbumError(CWL("这张照片里没有识别到二维码，请换一张更清晰的正对照片。"))
                    return
                }
                // 相册识别也先验解析：不是绑定码就留在扫码页提示，不关页、不弹大窗。
                guard ZeehoQRBinding.parse(text) != nil else {
                    LocalDiagnosticLog.append("相册扫码解析失败：\(ZeehoQRBinding.safeSummary(text))；原因：\(ZeehoQRBinding.parseFailureReason(text))")
                    self.showAlbumError(CWL("这张照片里的二维码不是极核仪表的绑定码，请确认拍的是仪表上“打开 ZEEHO APP 扫码连接”那个码。"))
                    return
                }
                self.handled = true
                self.stopScanning()
                self.onScanned?(text)
            }
        }
    }

    /// 相册识别：对拍屏照片做多版本尝试。仪表是 TFT 屏，手机拍屏自带摩尔纹，
    /// 单次识别很容易读错一两个字符（能读出码、但解析失败），所以按顺序试：
    /// 原图 → 中央裁切放大 → 黑白高对比 → 黑白高对比+裁切放大；
    /// 每个版本先 Vision 再 CoreImage。只读图，不存图。
    private func decodeQR(from image: UIImage) -> String? {
        guard let base = image.cgImage else { return nil }
        for variant in qrVariants(base: base) {
            if let text = decodeQRWithVision(cgImage: variant) { return text }
            if let text = decodeQRWithCoreImage(cgImage: variant) { return text }
        }
        return nil
    }

    /// 识别用的图像版本：原图、裁切放大、黑白高对比、黑白高对比+裁切放大。
    private func qrVariants(base: CGImage) -> [CGImage] {
        let context = CIContext()
        func render(_ ci: CIImage) -> CGImage? { context.createCGImage(ci, from: ci.extent) }
        var out: [CGImage] = [base]
        let baseCI = CIImage(cgImage: base)
        if let cropped = render(cropped(baseCI, fraction: 0.72)),
           let scaled = render(scaled(CIImage(cgImage: cropped), factor: 2)) { out.append(scaled) }
        if let monoCI = monochrome(baseCI), let mono = render(monoCI) {
            out.append(mono)
            if let cropped = render(cropped(monoCI, fraction: 0.72)),
               let scaled = render(scaled(CIImage(cgImage: cropped), factor: 2)) { out.append(scaled) }
        }
        return out
    }

    private func cropped(_ image: CIImage, fraction: CGFloat) -> CIImage {
        let e = image.extent
        let w = e.width * fraction, h = e.height * fraction
        return image.cropped(to: CGRect(x: e.midX - w / 2, y: e.midY - h / 2, width: w, height: h))
    }

    private func scaled(_ image: CIImage, factor: CGFloat) -> CIImage {
        image.transformed(by: CGAffineTransform(scaleX: factor, y: factor))
    }

    /// 黑白 + 高对比：压掉拍屏摩尔纹的彩色干扰，只留黑白模块。
    private func monochrome(_ image: CIImage) -> CIImage? {
        guard let noir = CIFilter(name: "CIPhotoEffectNoir") else { return nil }
        noir.setValue(image, forKey: kCIInputImageKey)
        guard let out = noir.outputImage,
              let controls = CIFilter(name: "CIColorControls") else { return nil }
        controls.setValue(out, forKey: kCIInputImageKey)
        controls.setValue(0, forKey: kCIInputSaturationKey)
        controls.setValue(1.6, forKey: kCIInputContrastKey)
        return controls.outputImage
    }

    private func decodeQRWithVision(cgImage: CGImage) -> String? {
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        // 二维码本身旋转无关，方向固定 .up 即可；各版本图都按这个方向试。
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        guard (try? handler.perform([request])) != nil else { return nil }
        return request.results?.compactMap { $0 as? VNBarcodeObservation }.first?.payloadStringValue
    }

    private func decodeQRWithCoreImage(cgImage: CGImage) -> String? {
        let ciImage = CIImage(cgImage: cgImage)
        guard let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil,
                                        options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]) else { return nil }
        return detector.features(in: ciImage).compactMap { ($0 as? CIQRCodeFeature)?.messageString }.first
    }

    /// 相册识别失败：提示一句，直播扫码继续（handled 保持 false，可再试）。
    private func showAlbumError(_ message: String) {
        statusLabel.text = message
        statusLabel.isHidden = false
    }
}
