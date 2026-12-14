import Foundation
import Darwin
import Security

/// AE5i 私人版：只留 AE5i 一个输出的配置。浏览器 / CarLife / 其他车型
/// 的字段全部删掉，校验也只覆盖 AE5i 需要的部分。
struct ReceiverConfiguration {
    var name = "极核 AE5i"
    var address: String
    var ssid: String
    var password: String
    var port: UInt16 = 7000
    var width = 1024
    var height = 600
    var maxFPS = 60
    var videoCodec: VideoCodec = .h264
    var wifiChannel: UInt8 = 36
    var audioEnabled = true
    var rightHandDrive = false
    let deviceID: String
    var zeehoAddress: String?
    var zeehoAutomaticAddress = false
    /// 待命模式：连上仪表后先不发视频，等仪表按 SET 再开始投屏。默认关。
    var zeehoStandbyMode = false
    /// 回家访问模式：control 0 回原生主界面后，握手循环维持连接、不推视频，等原生主界面按 SET。
    /// 只由“待命画面下按 BACK 回家”触发（ReceiverViewController forceHomeWait），不进设置开关。
    var zeehoHomeWaitMode = false
    var zeehoProfile: TailingDisplayProfile = .zeehoAE5i
    var zeehoFrameRate: ZeehoFrameRate = .fps60
    var zeehoVideoMode: ZeehoVideoMode = .transcode
    /// AE5i 可单独调的码率与 H.264 档位。
    var zeehoBitrate: ZeehoBitrate = .auto
    var zeehoEncodeProfile: ZeehoEncodeProfile = .baseline
    var tailingPhoneInfo: TailingPhoneInfo?
    /// Physical width declared to the iPhone; larger values fit more (smaller) icons per page.
    var widthPhysicalMM = CarPlayInfo.defaultWidthPhysicalMM
    /// Square PNG (≤ 192 px) for the car button on the CarPlay home screen; nil hides it.
    var oemIconPNG: Data?
    var oemIconLabel = "极核 AE5i"

    /// Choices for "CarPlay 图标大小", as declared screen widths (OpenXPlay offers the same four).
    static let iconSizes: [(title: String, widthMM: Int)] = [(CWL("大"), 125), (CWL("默认"), 200), (CWL("较小"), 250), (CWL("最小"), 300)]

    /// CarPlay day/night appearance. Raw values are persisted.
    enum Appearance: Int, CaseIterable {
        case system = 0, light = 1, dark = 2
        var title: String { [CWL("跟随系统"), CWL("白天"), CWL("夜间")][rawValue] }
    }

    static func wifiIPv4Address() -> String? {
        localIPv4Addresses(interface: "en0").first
    }

    static func localIPv4Addresses(interface: String? = nil) -> [String] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return [] }
        defer { freeifaddrs(first) }
        var result: [String] = []
        var current = first
        while let entry = current {
            defer { current = entry.pointee.ifa_next }
            let name = String(cString: entry.pointee.ifa_name)
            guard interface == nil || interface == name,
                  let address = entry.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  entry.pointee.ifa_flags & UInt32(IFF_UP) != 0,
                  entry.pointee.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                let value = String(cString: host)
                if interface != nil && (value.hasPrefix("169.254.") || value.hasPrefix("0.")) { continue }
                if name == "en0" { result.insert(value, at: 0) }
                else { result.append(value) }
            }
        }
        return result
    }

    static func persistentDeviceID() -> String {
        if let existing = UserDefaults.standard.string(forKey: "receiverDeviceID") { return existing }
        return rotateDeviceID()
    }

    /// 换一个新的配件端点标识并落盘。iOS 按端点标识缓存 CarPlay 会话：
    /// 上次会话没连上（请求了 0x4301 但控制连接没来）时，复用同一标识
    /// iOS 会认为旧会话还在、不再连 7000，杀后台重开也一样（日志 11107c52）。
    /// 换标识等于换一个新配件，iOS 必须建新会话。
    @discardableResult
    static func rotateDeviceID() -> String {
        var random = [UInt8](repeating: 0, count: 6)
        _ = SecRandomCopyBytes(kSecRandomDefault, random.count, &random)
        random[0] = (random[0] | 2) & 0xfe
        let value = random.map { String(format: "%02X", $0) }.joined(separator: ":")
        UserDefaults.standard.set(value, forKey: "receiverDeviceID")
        return value
    }

    /// 新会话用的端点标识：上次请求过 CarPlay 却没连上（台账标记未清，
    /// 包括进程被杀没机会清理的情况）就先轮换，再落盘「已请求未连上」；
    /// 控制连接建立时由 markCarPlayConnected 清标记，下次复用同一标识。
    static func deviceIDForNewSession() -> String {
        // 构建 66：每次新会话都轮换，不再依赖台账标记。构建 65 实测仍失败
        // （日志 17e68d50）：台账在 UserDefaults，用户每版卸载重装即清，
        // 且轮换无日志、无法确认是否触发。智行冷启动也是身份轮换打法。
        let defaults = UserDefaults.standard
        defaults.set(true, forKey: "carPlaySessionUnresolved")
        return rotateDeviceID()
    }

    static func markCarPlayConnected() {
        UserDefaults.standard.set(false, forKey: "carPlaySessionUnresolved")
    }

    func validate(requiresLocalAddress: Bool = true, requiresWiFiCredentials: Bool = true) throws {
        var parsed = in_addr()
        guard inet_pton(AF_INET, address, &parsed) == 1 else {
            throw ConfigurationError(CWL("请选择有效的 IPv4 地址。"))
        }
        if requiresLocalAddress && !Self.localIPv4Addresses().contains(address) {
            throw ConfigurationError(CWL("请选择属于本机当前网络连接的 IP 地址。"))
        }
        // AE5i 1024×488/600；帧率 25–60，步进 5。默认 600 全屏 60 帧（构建 68）。
        guard (320...3840).contains(width), (320...3840).contains(height), width % 2 == 0, height % 2 == 0,
              width * height <= 3840 * 2160,
              (25...60).contains(maxFPS), maxFPS % 5 == 0, (100...400).contains(widthPhysicalMM) else {
            throw ConfigurationError(CWL("请选择受支持的分辨率和帧率。"))
        }
        if let zeehoAddress, !zeehoAutomaticAddress {
            var target = in_addr()
            guard inet_pton(AF_INET, zeehoAddress, &target) == 1, zeehoAddress != address,
                  !zeehoAddress.hasPrefix("127."), !zeehoAddress.hasPrefix("0."),
                  !zeehoAddress.hasPrefix("169.254."), UInt32(bigEndian: target.s_addr) < 0xe0000000 else {
                throw ConfigurationError(CWL("请输入有效的极核仪表 IPv4 地址，与本机 IP 不同。"))
            }
        }
        guard requiresWiFiCredentials else { return }
        guard !ssid.isEmpty, ssid.utf8.count <= 32 else {
            throw ConfigurationError(ssid.isEmpty ? CWL("启动前请输入 Wi-Fi 名称。") : CWL("Wi-Fi 名称不能超过 32 个 UTF-8 字节。"))
        }
        guard password.isEmpty || (8...63).contains(password.utf8.count) else {
            throw ConfigurationError(CWL("请输入 8–63 字节的 Wi-Fi 密码，开放网络则留空。"))
        }
    }
}

struct ConfigurationError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
