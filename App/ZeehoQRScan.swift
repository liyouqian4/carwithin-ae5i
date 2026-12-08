import AVFoundation
import NetworkExtension
import UIKit

/// 极核二维码解析结果。
///
/// 二维码内容是极核后台的 app_download 链接，带车机 Wi-Fi 的 SSID 和密码等参数。
/// 密码只存在这个结构体的内存里，调用方必须只把它传给当次入网调用，
/// 绝不存 UserDefaults、文件或日志，也不打印二维码原文。
struct ZeehoQRBinding {
    let ssid: String
    /// Wi-Fi 密码：只用于当次入网调用，绝不保存、不记日志。
    let passphrase: String
    /// 仪表 MAC（仅用于绑定记录/显示）。
    let mac: String?
    /// 机型 id（仅用于绑定记录/显示）。
    let model: String?

    /// 只接受极核后台的 app_download 链接，且必须带 ssid + pwd；其他内容一律拒绝。
    static func parse(_ text: String) -> ZeehoQRBinding? {
        guard let url = URL(string: text), url.scheme == "https",
              url.host == "zhbackend.zeehoev.com", url.path == "/app_download/",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        var params: [String: String] = [:]
        for item in items { if let value = item.value { params[item.name] = value } }
        guard let ssid = params["ssid"], !ssid.isEmpty,
              let passphrase = params["pwd"], !passphrase.isEmpty else { return nil }
        return ZeehoQRBinding(ssid: ssid, passphrase: passphrase, mac: params["mac"], model: params["modelid"])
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
    ///   - completion: 主线程回调；error 为 nil = 已加入（或手机已在该网络上）。
    static func join(ssid: String, passphrase: String, completion: @escaping (Error?) -> Void) {
        // 已在目标网络上时直接成功，避免重复申请报错。
        NEHotspotNetwork.fetchCurrent { network in
            if network?.ssid == ssid {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            let configuration = NEHotspotConfiguration(ssid: ssid, passphrase: passphrase, isWEP: false)
            // 持久加入（默认值）：iOS 把 ZEEHO 网络记进系统已知网络，
            // 以后靠近车机自动连，不用每次扫码。
            configuration.joinOnce = false
            NEHotspotConfigurationManager.shared.apply(configuration) { error in
                DispatchQueue.main.async { completion(error) }
            }
        }
    }
}

/// 相机扫码页：只扫 QR 码，扫到后把原文交给调用方解析（原文含 Wi-Fi 密码，调用方不得记日志）。
final class ZeehoQRScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    /// 扫到二维码原文时调用一次（调用方负责解析、入网和关闭本页）。
    var onScanned: ((String) -> Void)?
    var onCancelled: (() -> Void)?

    private let session = AVCaptureSession()
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var handled = false
    private let statusLabel = UILabel()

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
        frame.layer.cornerRadius = 12
        frame.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(frame)
        statusLabel.textColor = .white
        statusLabel.textAlignment = .center
        statusLabel.font = .preferredFont(forTextStyle: .body)
        statusLabel.numberOfLines = 0
        statusLabel.isHidden = true
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(statusLabel)
        let frameSize = min(view.bounds.width, view.bounds.height) * 0.68
        NSLayoutConstraint.activate([
            hint.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 16),
            hint.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            hint.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
            frame.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            frame.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            frame.widthAnchor.constraint(equalToConstant: frameSize),
            frame.heightAnchor.constraint(equalToConstant: frameSize),
            statusLabel.topAnchor.constraint(equalTo: frame.bottomAnchor, constant: 24),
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

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject],
                         from connection: AVCaptureConnection) {
        guard !handled,
              let code = metadataObjects.compactMap({ $0 as? AVMetadataMachineReadableCodeObject }).first,
              code.type == .qr, let text = code.stringValue, !text.isEmpty else { return }
        handled = true
        stopScanning()
        onScanned?(text)
    }
}
