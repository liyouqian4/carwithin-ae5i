import CryptoKit
import Foundation
import NetworkExtension
import UIKit
import UniformTypeIdentifiers

/// 固件推送（构建 54）：通过 10086 端口向仪表推整包 GEMINI_PACK.BIN（离线刷机）。
///
/// 协议来源：2026-12-07 PCAPdroid 抓包 + 2026-12-11 逆向 zhbnext 0.15.5-next（53）
/// 的 OTA 推送实现（lswlc33/zeeho-3d-models）后修正：
/// TCP 192.168.0.1:10086，先发十进制大小 ASCII，停 200ms，再发 "GEMINI_PACK.BIN"，
/// 停 2 秒，再流式发整个 .bin；发完停 3 秒排空；要刷写时最后发 3 字节 "OTA"
/// 触发刷写并等回复。只推包（不发 "OTA"）仪表不会刷——构建 55 就是漏了这一步，
/// 且把 "OTA" 误用成了连接探测。
///
/// 只做推包；不碰 CarPlay 投屏、按键处理、开机动画。
/// 接受任何合法的 GEMINI_PACK.BIN（以后带主题的包也走同一条路推，不用为主题另写通道）。
/// 只在用户明确点“推送固件”并二次确认后才推，绝不自动推。

// MARK: - 常量

private enum FirmwarePushConst {
    /// 整包固定大小（字节）。只接受这个大小的包。
    static let expectedSize = 128_094_208
    /// 24 字节头里的固定文件名（与选到的文件在磁盘上的名字无关）。
    static let headerFileName = "GEMINI_PACK.BIN"
    static let host = "192.168.0.1"
    static let port: UInt16 = 10086
    /// 发送块大小（与 Python 参考实现一致）。
    static let chunkSize = 64 * 1024
    /// 连接超时（秒，与 Python 参考实现一致）。
    static let connectTimeout: TimeInterval = 8
    /// 单次写超时（秒，与 Python 参考实现一致）。
    static let sendTimeout: TimeInterval = 60
    /// 发完后等仪表关闭连接的最长等待（秒，与 Python 参考实现一致）。
    static let drainTimeout: TimeInterval = 120
    /// 发完包、发 "OTA" 触发后等仪表回复的最长等待（秒，zhbnext 同值）。
    static let flashWait: TimeInterval = 15
    /// 外层头长度（字节）。
    static let outerHeaderLength = 0x400
    /// 外层 MD5（32 字节 ASCII）在文件头的偏移。
    static let outerMD5Offset = 0xEA
    /// 分区表：19 条，每条 128 字节，起始偏移 0xC80。
    static let partitionTableOffset = 0xC80
    static let partitionEntrySize = 0x80
    static let partitionCount = 19
}

// MARK: - 错误（直接给用户看的人话）

private enum FirmwarePushError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        if case .message(let text) = self { return text }
        return nil
    }
}

// MARK: - 预检结果

private struct FirmwarePartitionInfo {
    let name: String
    let length: Int
}

private struct FirmwarePackPreflight {
    let fileName: String
    let size: Int
    let version: String
    let sha256: String
    let outerMD5: String
    let partitions: [FirmwarePartitionInfo]
    /// 24 字节头原文（十进制大小 + "GEMINI_PACK.BIN"）。
    let header: Data
}

// MARK: - 包预检（照搬 ota-push.py --check 的本地预检，另加分区表解析与逐分区 MD5）

private enum FirmwarePackValidator {

    static func preflight(url: URL) throws -> FirmwarePackPreflight {
        let fileName = url.lastPathComponent
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let sizeNumber = attributes[.size] as? NSNumber else {
            throw FirmwarePushError.message(CWL("读不到包文件大小。"))
        }
        let size = sizeNumber.intValue
        guard size == FirmwarePushConst.expectedSize else {
            throw FirmwarePushError.message(CWL("包大小不是 128,094,208 字节（当前 {1} 字节），不是合法的整包，拒绝推送。", [formatBytes(size)]))
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        // 头块：0x0000–0x2000，含文件头与分区表（分区表在 0xC80–0x1600）。
        guard let head = try handle.read(upToCount: 0x2000), head.count >= 0x1600 else {
            throw FirmwarePushError.message(CWL("包文件太小，连文件头都不够。"))
        }
        guard head.prefix(6) == Data("GEMINI".utf8) else {
            throw FirmwarePushError.message(CWL("包文件开头不是 GEMINI 魔数（不是 GEMINI_PACK.BIN）。"))
        }
        guard u32LE(head, 6) == UInt32(FirmwarePushConst.expectedSize) else {
            throw FirmwarePushError.message(CWL("包内记录的大小与实际文件大小不一致，包可能损坏，拒绝推送。"))
        }
        guard head.subdata(in: 0x400..<0x410) == Data("Gemini_ISP_image".utf8) else {
            throw FirmwarePushError.message(CWL("包内 0x400 处不是 Gemini_ISP_image，不是合法的整包。"))
        }
        // 版本串只展示，不做门禁（以后带主题的包也走这条路推）。
        let version = cString(head, 0x40, 64)
        let storedOuterMD5 = cString(head, FirmwarePushConst.outerMD5Offset, 32)
        // 一次流式读完：SHA-256（整包）+ 外层 MD5（data[0x400:]）。
        var sha = SHA256()
        var outerMD5 = Insecure.MD5()
        sha.update(data: head)
        outerMD5.update(data: head.subdata(in: FirmwarePushConst.outerHeaderLength..<head.count))
        try handle.seek(toOffset: UInt64(head.count))
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            sha.update(data: chunk)
            outerMD5.update(data: chunk)
        }
        let shaHex = hex(sha.finalize())
        let outerHex = hex(outerMD5.finalize())
        guard !storedOuterMD5.isEmpty, storedOuterMD5.lowercased() == outerHex else {
            throw FirmwarePushError.message(CWL("外层 MD5 不自洽：包内 0xEA 处是 {1}，实算 md5(data[0x400:]) 是 {2}。包可能损坏或被改坏了，拒绝推送。", [storedOuterMD5, outerHex]))
        }
        // 分区表：19 条，每条 32 字节名 + 32 字节 ASCII MD5 + 5 个 u32（偏移/长度/闪存偏移/容量/标志），
        // 偏移从 pos+68 起，表内偏移以 0x400 为基准（见 AE5i-Firmware-Studio 的 firmware.py）。
        var partitions: [FirmwarePartitionInfo] = []
        for index in 0..<FirmwarePushConst.partitionCount {
            let pos = FirmwarePushConst.partitionTableOffset + index * FirmwarePushConst.partitionEntrySize
            let name = cString(head, pos, 32)
            let storedMD5 = cString(head, pos + 32, 32)
            let offset = Int(u32LE(head, pos + 68)) + FirmwarePushConst.outerHeaderLength
            let length = Int(u32LE(head, pos + 72))
            let capacity = Int(u32LE(head, pos + 80))
            guard !name.isEmpty else {
                throw FirmwarePushError.message(CWL("分区表第 {1} 条没有名字，包可能损坏，拒绝推送。", [String(index + 1)]))
            }
            guard offset >= 0x4400, offset + length <= size, length <= capacity else {
                throw FirmwarePushError.message(CWL("分区 {1} 的边界或容量无效（偏移 {2}，长度 {3}），包可能损坏，拒绝推送。", [name, String(offset), String(length)]))
            }
            let calculatedMD5 = try md5OfRange(handle: handle, offset: offset, length: length)
            guard storedMD5.lowercased() == calculatedMD5 else {
                throw FirmwarePushError.message(CWL("分区 {1} 的 MD5 与表内记录不一致，包可能损坏，拒绝推送。", [name]))
            }
            partitions.append(FirmwarePartitionInfo(name: name, length: length))
        }
        // 24 字节头：十进制大小 + "GEMINI_PACK.BIN"，正好 24 字节。
        let headerString = "\(FirmwarePushConst.expectedSize)\(FirmwarePushConst.headerFileName)"
        guard let header = headerString.data(using: .ascii), header.count == 24 else {
            throw FirmwarePushError.message(CWL("24 字节头拼不出来，拒绝推送。"))
        }
        return FirmwarePackPreflight(fileName: fileName, size: size, version: version, sha256: shaHex,
                                     outerMD5: outerHex, partitions: partitions, header: header)
    }

    /// 指定范围的 MD5（空范围即空数据的 MD5，与表内空分区记录一致）。
    private static func md5OfRange(handle: FileHandle, offset: Int, length: Int) throws -> String {
        var md5 = Insecure.MD5()
        try handle.seek(toOffset: UInt64(offset))
        var remaining = length
        while remaining > 0 {
            let count = min(remaining, 1 << 20)
            guard let chunk = try handle.read(upToCount: count), !chunk.isEmpty else {
                throw FirmwarePushError.message(CWL("读包文件时到一半断了。"))
            }
            md5.update(data: chunk)
            remaining -= chunk.count
        }
        return hex(md5.finalize())
    }

    private static func u32LE(_ data: Data, _ offset: Int) -> UInt32 {
        data.withUnsafeBytes { raw in
            raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
        }.littleEndian
    }

    private static func cString(_ data: Data, _ offset: Int, _ maxLength: Int) -> String {
        let end = min(offset + maxLength, data.count)
        guard offset < end else { return "" }
        let bytes = data[offset..<end].prefix(while: { $0 != 0 })
        return String(bytes: bytes, encoding: .utf8) ?? ""
    }

    private static func hex<D: Sequence>(_ digest: D) -> String where D.Element == UInt8 {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    /// "128,094,208 字节"这样的千分位写法。
    static func formatBytes(_ value: Int) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.groupingSeparator = ","
        return formatter.string(from: NSNumber(value: value)) ?? String(value)
    }
}

// MARK: - ACK 计数器（照搬 ota-push.py 的 AckCounter）

/// 从原始字节流里数 3 字节 ASCII "ACK"，其余字节一律视为异常。
private struct AckCounter {
    private var buffer = Data()
    private(set) var count = 0
    private static let ack = Data([0x41, 0x43, 0x4B]) // "ACK"

    /// 返回 nil 表示正常；返回非 nil 表示收到非 ACK 内容（异常原文）。
    mutating func feed(_ data: Data) -> Data? {
        buffer.append(data)
        while let range = buffer.range(of: Self.ack) {
            if range.lowerBound > 0 { return Data(buffer.prefix(upTo: range.lowerBound)) }
            buffer.removeSubrange(..<range.upperBound)
            count += 1
        }
        if buffer.count > 2 { return Data(buffer) }
        return nil
    }
}

// MARK: - 推包客户端（TailingSocket，复用 fork 已有的 TCP 写法）

private enum FirmwarePushClient {

    struct Progress {
        var sent: Int
        var total: Int
        var ackCount: Int
    }

    struct Result {
        var sent: Int
        var total: Int
        var ackCount: Int
        var seconds: TimeInterval
        var flashRequested: Bool
    }

    /// 只读检查：只建 TCP 连接、什么都不发、立即关闭。连上即算可达。
    /// 注意："OTA" 是发完包后的刷写触发命令，绝不能拿来探测（构建 55 的错误）。
    static func checkReachable() throws -> String {
        let socket = try TailingSocket.create()
        defer { socket.close() }
        try socket.connect(localIP: "0.0.0.0", remoteIP: FirmwarePushConst.host, port: FirmwarePushConst.port,
                           timeout: FirmwarePushConst.connectTimeout)
        return CWL("10086 能连上。")
    }

    /// 推送整包。只在用户明确确认后调用；任一步失败即中止，不自动重试。
    /// flashRequested=false 时只送包、不发 "OTA" 触发，仪表不会刷写。
    /// 成功指“全部字节已发”（刷写模式另加“OTA 已发”），不代表升级成功。
    static func push(packURL: URL, total: Int, flashRequested: Bool,
                     onProgress: @escaping (Progress) -> Void) throws -> Result {
        let socket = try TailingSocket.create()
        defer { socket.close() }
        try socket.connect(localIP: "0.0.0.0", remoteIP: FirmwarePushConst.host, port: FirmwarePushConst.port,
                           timeout: FirmwarePushConst.connectTimeout)
        // 分段发头（zhbnext 实测时序）：大小 ASCII → 停 200ms → 文件名 → 停 2 秒 → 包体。
        // 一次发完 24 字节头仪表不认，这是构建 55 推不进去的原因之一。
        try socket.write(Data(String(total).utf8), timeout: FirmwarePushConst.sendTimeout)
        Thread.sleep(forTimeInterval: 0.2)
        try socket.write(Data(FirmwarePushConst.headerFileName.utf8), timeout: FirmwarePushConst.sendTimeout)
        Thread.sleep(forTimeInterval: 2.0)
        let handle = try FileHandle(forReadingFrom: packURL)
        defer { try? handle.close() }
        var acks = AckCounter()
        var sent = 0
        let start = Date()
        while true {
            guard let chunk = try handle.read(upToCount: FirmwarePushConst.chunkSize), !chunk.isEmpty else { break }
            try socket.write(chunk, timeout: FirmwarePushConst.sendTimeout)
            sent += chunk.count
            // 顺手读一下已经到了的 ACK（不阻塞；读一半卡住时不致命，继续发）。
            while socket.readable(timeout: 0) {
                do {
                    let data = try socket.readExactly(3, timeout: 5)
                    if acks.feed(data) != nil {
                        throw FirmwarePushError.message(CWL("仪表回了非 ACK 内容，中止。"))
                    }
                } catch TailingError.timeout {
                    break // ACK 只来了一半，先继续发，下一块再读。
                }
            }
            onProgress(Progress(sent: sent, total: total, ackCount: acks.count))
        }
        guard sent == total else {
            throw FirmwarePushError.message(CWL("只发出 {1}/{2} 字节，文件读到一半断了。", [FirmwarePackValidator.formatBytes(sent), FirmwarePackValidator.formatBytes(total)]))
        }
        // 发完停 3 秒排空（zhbnext 同值），再决定是否触发刷写。
        Thread.sleep(forTimeInterval: 3.0)
        if flashRequested {
            // "OTA" 是刷写触发命令：发完等仪表回复/关连接，最多 15 秒。
            try socket.write(Data([0x4F, 0x54, 0x41]), timeout: 5) // "OTA"
            let deadline = Date().addingTimeInterval(FirmwarePushConst.flashWait)
            while Date() < deadline {
                do {
                    _ = try socket.readExactly(1, timeout: 5)
                    break // 有回复即算触发送达，内容不解析。
                } catch TailingError.closed {
                    break // 仪表关连接去刷写，正常。
                } catch TailingError.timeout {
                    continue
                }
            }
        }
        return Result(sent: sent, total: total, ackCount: acks.count,
                      seconds: Date().timeIntervalSince(start), flashRequested: flashRequested)
    }
}

// MARK: - 固件推送页

/// 设置 → 连接与输出 → 固件推送。只做推包，不碰主 CarPlay 界面。
final class FirmwarePushViewController: UIViewController, UIDocumentPickerDelegate {

    // MARK: 状态

    private var packURL: URL?              // 拷到 tmp 的本地副本
    private var preflight: FirmwarePackPreflight?
    private var preflightError: String?
    private var reachable: Bool?
    private var reachDetail: String?
    private var currentSSID: String?
    private var pushing = false
    /// 仅推包开关，默认开（只送包不刷写）；关掉才在传完后发 "OTA" 触发刷写。
    private var pushOnly = true
    private var pushResult: FirmwarePushClient.Result?
    private var pushError: String?
    private var lastProgressUIUpdate = Date.distantPast
    private var pushStartedAt: Date?
    private let workQueue = DispatchQueue(label: "com.carwithin.firmwarepush")
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    // MARK: 界面

    private let scrollView = UIScrollView()
    private let stack = UIStackView()
    private let packInfoLabel = UILabel()
    private let packStatusLabel = UILabel()
    private let dashInfoLabel = UILabel()
    private let dashStatusLabel = UILabel()
    private let progressView = UIProgressView(progressViewStyle: .default)
    private let progressLabel = UILabel()
    private let resultLabel = UILabel()
    private let pickButton = UIButton(type: .system)
    private let checkButton = UIButton(type: .system)
    private let pushButton = UIButton(type: .system)
    private let pushOnlySwitch = UISwitch()

    deinit {
        endBackgroundTask()
        if let url = packURL { try? FileManager.default.removeItem(at: url) }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = CWL("固件推送")
        navigationItem.largeTitleDisplayMode = .automatic
        view.backgroundColor = Native.Color.canvas
        let atmosphere = Native.AtmosphereView()
        atmosphere.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(atmosphere)
        NSLayoutConstraint.activate([
            atmosphere.topAnchor.constraint(equalTo: view.topAnchor),
            atmosphere.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            atmosphere.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            atmosphere.heightAnchor.constraint(equalToConstant: 330),
        ])
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        stack.axis = .vertical
        stack.spacing = Native.Space.panelGap
        stack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: 12),
            stack.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor, constant: Native.Space.pageList),
            stack.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor, constant: -Native.Space.pageList),
            stack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -28),
            stack.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor, constant: -Native.Space.pageList * 2),
        ])
        buildGuidePanel()
        buildPackPanel()
        buildDashboardPanel()
        buildPushPanel()
        buildFooter()
        updateUI()
        // 进页面先读一次当前 Wi-Fi，车机信息区立刻有实况，不用等点检查。
        NEHotspotNetwork.fetchCurrent { [weak self] network in
            guard let self else { return }
            self.currentSSID = network?.ssid
            DispatchQueue.main.async { self.updateUI() }
        }
    }

    // MARK: 面板

    /// 一块玻璃面板，返回面板内的纵向容器。
    private func panel(title: String) -> UIStackView {
        let container = UIView()
        Native.glass(container, radius: Native.Radius.panel)
        let inner = UIStackView()
        inner.axis = .vertical
        inner.spacing = 10
        inner.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(inner)
        NSLayoutConstraint.activate([
            inner.topAnchor.constraint(equalTo: container.topAnchor, constant: Native.Space.panelPad),
            inner.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: Native.Space.panelPad),
            inner.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -Native.Space.panelPad),
            inner.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -Native.Space.panelPad),
        ])
        let titleLabel = UILabel()
        titleLabel.text = title
        titleLabel.font = Native.Font.panelTitle
        titleLabel.textColor = Native.Color.ink
        inner.addArrangedSubview(titleLabel)
        stack.addArrangedSubview(container)
        return inner
    }

    private func bodyLabel(_ text: String) -> UILabel {
        let label = UILabel()
        label.text = text
        label.font = Native.Font.subline
        label.textColor = Native.Color.ink2
        label.numberOfLines = 0
        return label
    }

    private func buildGuidePanel() {
        let inner = panel(title: CWL("进 OTA 模式"))
        inner.addArrangedSubview(bodyLabel(CWL("10086 端口平时不开，仪表必须先进 OTA 模式：\n1. 先按住仪表 DOWN 键，再按住 SET/Enter 约 10 秒，直到屏幕显示 OTA Update。顺序反了会进 BT960 升级模式。\n2. 电量 ≥25%、非充电、非 Ready。\n3. 刷写不可逆；只推来源明确的包，不明来源的固件可能导致变砖。\n4. 推送中不要断电、不要切换 Wi-Fi、不要离开本页。")))
    }

    private func buildPackPanel() {
        let inner = panel(title: CWL("固件包"))
        packInfoLabel.font = Native.Font.subline
        packInfoLabel.textColor = Native.Color.ink2
        packInfoLabel.numberOfLines = 0
        inner.addArrangedSubview(packInfoLabel)
        packStatusLabel.font = Native.Font.subline
        packStatusLabel.textColor = Native.Color.ink2
        packStatusLabel.numberOfLines = 0
        inner.addArrangedSubview(packStatusLabel)
        Native.secondaryButton(pickButton)
        pickButton.setTitle(CWL("选择固件包…"), for: .normal)
        pickButton.addTarget(self, action: #selector(pickPack), for: .touchUpInside)
        inner.addArrangedSubview(pickButton)
    }

    private func buildDashboardPanel() {
        let inner = panel(title: CWL("仪表"))
        dashInfoLabel.font = Native.Font.subline
        dashInfoLabel.textColor = Native.Color.ink2
        dashInfoLabel.numberOfLines = 0
        inner.addArrangedSubview(dashInfoLabel)
        dashStatusLabel.font = Native.Font.subline
        dashStatusLabel.textColor = Native.Color.ink2
        dashStatusLabel.numberOfLines = 0
        inner.addArrangedSubview(dashStatusLabel)
        Native.secondaryButton(checkButton)
        checkButton.setTitle(CWL("检查连接"), for: .normal)
        checkButton.addTarget(self, action: #selector(checkDashboard), for: .touchUpInside)
        inner.addArrangedSubview(checkButton)
    }

    private func buildPushPanel() {
        let inner = panel(title: CWL("推送"))
        progressView.trackTintColor = Native.Color.well
        progressView.progressTintColor = Native.Color.tint
        progressView.progress = 0
        inner.addArrangedSubview(progressView)
        progressLabel.font = Native.Font.subline
        progressLabel.textColor = Native.Color.ink2
        progressLabel.numberOfLines = 0
        inner.addArrangedSubview(progressLabel)
        resultLabel.font = Native.Font.subline
        resultLabel.textColor = Native.Color.ink2
        resultLabel.numberOfLines = 0
        inner.addArrangedSubview(resultLabel)
        let toggleRow = UIStackView()
        toggleRow.axis = .horizontal
        toggleRow.spacing = 12
        toggleRow.alignment = .center
        let toggleLabel = bodyLabel(CWL("仅推包（开=只送包不刷写；关=传完触发刷写，不可逆）"))
        toggleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        // 开关被挤出屏幕右缘（2026-12-12 用户视频）：文字必须能压缩换行，开关不许缩。
        toggleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        pushOnlySwitch.setContentHuggingPriority(.required, for: .horizontal)
        pushOnlySwitch.setContentCompressionResistancePriority(.required, for: .horizontal)
        pushOnlySwitch.isOn = pushOnly
        pushOnlySwitch.addTarget(self, action: #selector(pushOnlyChanged), for: .valueChanged)
        toggleRow.addArrangedSubview(toggleLabel)
        toggleRow.addArrangedSubview(pushOnlySwitch)
        inner.addArrangedSubview(toggleRow)
        Native.primaryButton(pushButton)
        pushButton.setTitle(CWL("推送固件"), for: .normal)
        pushButton.addTarget(self, action: #selector(pushTapped), for: .touchUpInside)
        inner.addArrangedSubview(pushButton)
    }

    private func buildFooter() {
        let footer = bodyLabel(CWL("传输完成不代表升级成功。成功与否以仪表实际重启、新内容（开机动画/主题）生效为准。没有断点续传，中途断了就整个重推。"))
        footer.font = Native.Font.subline
        stack.addArrangedSubview(footer)
    }

    // MARK: 界面刷新

    private func updateUI() {
        if let info = preflight {
            packInfoLabel.text = CWL("已选：{1}\n大小：{2} 字节（{3} MB）\n版本：{4}\nSHA-256：{5}\n外层 MD5：{6}（与包内一致）\n分区表：{7} 个分区，MD5 全部一致\n24 字节头：{8}",
                                     [info.fileName,
                                      FirmwarePackValidator.formatBytes(info.size),
                                      String(format: "%.1f", Double(info.size) / 1_048_576),
                                      info.version.isEmpty ? CWL("未读到") : info.version,
                                      info.sha256, info.outerMD5,
                                      String(info.partitions.count),
                                      String(decoding: info.header, as: UTF8.self)])
            packStatusLabel.text = CWL("预检通过。")
            packStatusLabel.textColor = Native.Color.success
        } else if let error = preflightError {
            packInfoLabel.text = CWL("未选到可用的包。")
            packStatusLabel.text = error
            packStatusLabel.textColor = Native.Color.error
        } else {
            packInfoLabel.text = CWL("未选择。先从“文件”里选一个 GEMINI_PACK.BIN（128,094,208 字节）。")
            packStatusLabel.text = ""
        }
        // 车机信息：绑定记录（扫码时存的）+ 当前连接实况。
        // iOS 不能像安卓那样扫 Wi-Fi Direct 设备列表，所以这里显示的是绑定信息，
        // 连没连上以当前 Wi-Fi 名、本机 192.168.0.x 地址和 10086 检查结果为准。
        var lines: [String] = []
        if let bound = ZeehoBindingStore.boundSSID, !bound.isEmpty {
            lines.append(CWL("已绑定仪表：{1}", [bound]))
            if let mac = ZeehoBindingStore.boundMAC, !mac.isEmpty {
                lines.append(CWL("仪表 MAC：{1}", [mac]))
            }
            if let model = ZeehoBindingStore.boundModel, !model.isEmpty {
                lines.append(CWL("机型：{1}", [model]))
            }
        } else {
            lines.append(CWL("还没绑定仪表：先回首页扫码绑定，检查连接时才能自动连车机 Wi-Fi。"))
        }
        if let ssid = currentSSID {
            lines.append(CWL("当前 Wi-Fi：{1}", [ssid]))
        } else {
            lines.append(CWL("当前 Wi-Fi：读不到（可能没给定位权限）"))
        }
        if let localIP = ReceiverConfiguration.wifiIPv4Address() {
            lines.append(CWL("本机地址：{1}", [localIP]))
        }
        lines.append(CWL("推送目标：192.168.0.1:10086（仪表是组主）"))
        dashInfoLabel.text = lines.joined(separator: "\n")
        if let detail = reachDetail {
            dashStatusLabel.text = detail
            dashStatusLabel.textColor = (reachable == true) ? Native.Color.success : Native.Color.error
        } else {
            dashStatusLabel.text = CWL("还没检查。")
            dashStatusLabel.textColor = Native.Color.ink2
        }
        let canPush = preflight != nil && reachable == true && !pushing
        pushButton.isEnabled = canPush
        pickButton.isEnabled = !pushing
        checkButton.isEnabled = !pushing
        pushOnlySwitch.isEnabled = !pushing
        if pushing {
            pushButton.setTitle(CWL("推送中…"), for: .normal)
        } else {
            pushButton.setTitle(pushOnly ? CWL("仅推送固件包") : CWL("推送并刷写"), for: .normal)
        }
        if let result = pushResult {
            progressView.progress = 1
            progressLabel.text = CWL("已发 {1} / {2}（100%）· ACK {3} 个",
                                     [FirmwarePackValidator.formatBytes(result.sent),
                                      FirmwarePackValidator.formatBytes(result.total),
                                      String(result.ackCount)])
            resultLabel.text = result.flashRequested
                ? CWL("传输完成，刷写命令已发（用时 {1} 秒）。这不代表升级成功：成功与否以仪表实际重启、新内容生效为准。仪表重启前不要断电。",
                      [String(format: "%.1f", result.seconds)])
                : CWL("传输完成（用时 {1} 秒）。这是仅推包：没有发刷写命令，仪表不会刷写。要刷请关掉“仅推包”再推一次。",
                      [String(format: "%.1f", result.seconds)])
            resultLabel.textColor = Native.Color.success
        } else if let error = pushError {
            resultLabel.text = error
            resultLabel.textColor = Native.Color.error
        } else if pushing {
            resultLabel.text = CWL("正在推送…不要断电、不要切换 Wi-Fi、不要离开本页。")
            resultLabel.textColor = Native.Color.ink2
        } else {
            resultLabel.text = ""
        }
    }

    private func setProgress(sent: Int, total: Int, ackCount: Int) {
        // 进度条每块都推，文字每 0.25 秒刷一次，避免主队列被刷爆。
        progressView.progress = total > 0 ? Float(sent) / Float(total) : 0
        let now = Date()
        guard now.timeIntervalSince(lastProgressUIUpdate) >= 0.25 || sent >= total else { return }
        lastProgressUIUpdate = now
        let percent = total > 0 ? sent * 100 / total : 0
        // 速度和剩余时间：128 MB 包传几分钟，没这两个数用户不知道还要等多久。
        var speedText = ""
        if let started = pushStartedAt {
            let elapsed = now.timeIntervalSince(started)
            if elapsed > 1, sent > 0 {
                let rate = Double(sent) / elapsed // 字节/秒
                let remain = rate > 0 ? Double(total - sent) / rate : 0
                speedText = CWL(" · {1} MB/s · 约剩 {2} 秒",
                                [String(format: "%.1f", rate / 1_048_576),
                                 String(Int(remain.rounded()))])
            }
        }
        progressLabel.text = CWL("已发 {1} / {2}（{3}%）· ACK {4} 个{5}",
                                 [FirmwarePackValidator.formatBytes(sent),
                                  FirmwarePackValidator.formatBytes(total),
                                  String(percent), String(ackCount), speedText])
    }

    // MARK: 选包与预检

    @objc private func pickPack() {
        // 不按扩展名过滤：.BIN 在“文件”里经常被灰掉选不了（构建 55 的问题）。
        // 任何文件都能选，合不合格由预检（大小/GEMINI 魔数/分区 MD5）说了算。
        // asCopy：系统先把文件拷进 App 临时目录再回调，避免从 Chrome 等文件提供方
        // 选 128 MB 包时安全作用域读取卡住/无声失败（2026-12-12 用户实测导入不了）。
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.data, .item], asCopy: true)
        picker.delegate = self
        picker.allowsMultipleSelection = false
        present(picker, animated: true)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first else { return }
        // 128 MB 拷贝+SHA-256+分区 MD5 预检要几秒，先给明确状态，别让用户以为没导入。
        preflight = nil
        preflightError = nil
        packInfoLabel.text = CWL("正在导入并预检：{1}…", [url.lastPathComponent])
        packStatusLabel.text = CWL("128 MB 包要算 SHA-256 和分区 MD5，等几秒。")
        packStatusLabel.textColor = Native.Color.ink2
        pickButton.isEnabled = false
        LocalDiagnosticLog.append("[固件推送] 已选文件，开始导入预检：\(url.lastPathComponent)")
        workQueue.async { [weak self] in
            guard let self else { return }
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            do {
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent("FirmwarePush", isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let destination = folder.appendingPathComponent(url.lastPathComponent)
                if FileManager.default.fileExists(atPath: destination.path) {
                    try FileManager.default.removeItem(at: destination)
                }
                try FileManager.default.copyItem(at: url, to: destination)
                let info = try FirmwarePackValidator.preflight(url: destination)
                DispatchQueue.main.async {
                    if let old = self.packURL { try? FileManager.default.removeItem(at: old) }
                    self.packURL = destination
                    self.preflight = info
                    self.preflightError = nil
                    self.pushResult = nil
                    self.pushError = nil
                    self.progressView.progress = 0
                    self.progressLabel.text = ""
                    LocalDiagnosticLog.append("[固件推送] 预检通过：\(info.fileName)，SHA-256 \(info.sha256)")
                    self.pickButton.isEnabled = true
                    self.updateUI()
                }
            } catch {
                DispatchQueue.main.async {
                    self.preflight = nil
                    self.preflightError = error.localizedDescription
                    self.pushResult = nil
                    self.pushError = nil
                    LocalDiagnosticLog.append("[固件推送] 预检失败：\(error.localizedDescription)")
                    self.pickButton.isEnabled = true
                    self.updateUI()
                }
            }
        }
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { }

    // MARK: 检查仪表

    @objc private func checkDashboard() {
        guard !pushing else { return }
        reachable = nil
        reachDetail = CWL("正在连接车机 Wi-Fi 并检查 10086…")
        updateUI()
        // 不用用户手动连车机 Wi-Fi：有扫码绑定就用存好的密码自动加入，再测 10086。
        // 没绑定/没存密码时直接测（用户可能已手动连上），连不上再提示。
        let bound = ZeehoBindingStore.boundSSID ?? ""
        let passphrase = bound.isEmpty ? nil : (try? WiFiCredentials.password(for: bound)) ?? nil
        let probe: () -> Void = { [weak self] in
            guard let self else { return }
            NEHotspotNetwork.fetchCurrent { [weak self] network in
                guard let self else { return }
                self.currentSSID = network?.ssid
                DispatchQueue.main.async { self.updateUI() }
            }
            self.workQueue.async { [weak self] in
                guard let self else { return }
                do {
                    let detail = try FirmwarePushClient.checkReachable()
                    DispatchQueue.main.async {
                        self.reachable = true
                        self.reachDetail = detail
                        LocalDiagnosticLog.append("[固件推送] 检查连接：\(detail)")
                        self.updateUI()
                    }
                } catch {
                    DispatchQueue.main.async {
                        self.reachable = false
                        self.reachDetail = CWL("连不上 10086：{1}。请先让仪表进 OTA 模式（先按住 DOWN 再按住 SET 约 10 秒，直到屏幕显示 OTA Update），再点“检查连接”。", [error.localizedDescription])
                        LocalDiagnosticLog.append("[固件推送] 检查连接失败：\(error.localizedDescription)")
                        self.updateUI()
                    }
                }
            }
        }
        if !bound.isEmpty, let passphrase, !passphrase.isEmpty {
            ZeehoWiFiJoiner.join(ssid: bound, passphrase: passphrase) { [weak self] error in
                if let error {
                    LocalDiagnosticLog.append("[固件推送] 自动加入车机 Wi-Fi 失败：\(error.localizedDescription)，仍直接测 10086")
                }
                DispatchQueue.main.async { probe() }
                _ = self
            }
        } else {
            probe()
        }
    }

    @objc private func pushOnlyChanged() {
        pushOnly = pushOnlySwitch.isOn
        updateUI()
    }

    // MARK: 推送

    @objc private func pushTapped() {
        guard let info = preflight, let packURL, reachable == true, !pushing else { return }
        let confirmation = UIAlertController(
            title: pushOnly ? CWL("确认仅推送固件包？") : CWL("确认推送并刷写？"),
            message: pushOnly
                ? CWL("包：{1}\n大小：{2} 字节\nSHA-256：{3}\n\n仅推包：只送包、不刷写。推送中不要断电、不要切换 Wi-Fi、不要离开本页。", [info.fileName, FirmwarePackValidator.formatBytes(info.size), info.sha256])
                : CWL("包：{1}\n大小：{2} 字节\nSHA-256：{3}\n\n传完会发刷写命令，刷写不可逆。推送中不要断电、不要切换 Wi-Fi、不要离开本页。", [info.fileName, FirmwarePackValidator.formatBytes(info.size), info.sha256]),
            preferredStyle: .alert)
        confirmation.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        confirmation.addAction(UIAlertAction(title: CWL("开始推送"), style: .destructive) { [weak self] _ in
            self?.startPush(packURL: packURL, info: info)
        })
        present(confirmation, animated: true)
    }

    private func startPush(packURL: URL, info: FirmwarePackPreflight) {
        pushing = true
        pushResult = nil
        pushError = nil
        progressView.progress = 0
        progressLabel.text = ""
        lastProgressUIUpdate = .distantPast
        pushStartedAt = Date()
        progressLabel.text = CWL("正在连接仪表…")
        beginBackgroundTask()
        LocalDiagnosticLog.append("[固件推送] 开始推送：\(info.fileName)，SHA-256 \(info.sha256)，仅推包=\(pushOnly)")
        updateUI()
        workQueue.async { [weak self] in
            guard let self else { return }
            do {
                let result = try FirmwarePushClient.push(packURL: packURL, total: info.size, flashRequested: !self.pushOnly) { progress in
                    DispatchQueue.main.async { [weak self] in
                        self?.setProgress(sent: progress.sent, total: progress.total, ackCount: progress.ackCount)
                    }
                }
                DispatchQueue.main.async {
                    self.pushing = false
                    self.pushResult = result
                    self.pushError = nil
                    self.endBackgroundTask()
                    LocalDiagnosticLog.append("[固件推送] 传输完成：\(result.sent)/\(result.total) 字节，ACK \(result.ackCount) 个，用时 \(String(format: "%.1f", result.seconds)) 秒")
                    self.updateUI()
                }
            } catch {
                DispatchQueue.main.async {
                    self.pushing = false
                    self.pushResult = nil
                    self.pushError = CWL("推送失败：{1}。没有断点续传，中途断了就整个重推；仪表没收到完整包就不会开始升级。", [error.localizedDescription])
                    self.endBackgroundTask()
                    LocalDiagnosticLog.append("[固件推送] 推送失败：\(error.localizedDescription)")
                    self.updateUI()
                }
            }
        }
    }

    // MARK: 后台任务（推送中切后台时尽力续跑一会儿，不是保证）

    private func beginBackgroundTask() {
        endBackgroundTask()
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "FirmwarePush") { [weak self] in
            self?.endBackgroundTask()
        }
    }

    private func endBackgroundTask() {
        if backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
    }
}
