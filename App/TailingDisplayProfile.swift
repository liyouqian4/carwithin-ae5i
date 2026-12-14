import Foundation
import CoreGraphics

enum ZeehoFrameRate: Int, CaseIterable, Sendable {
    case fps25 = 25
    case fps30 = 30
    /// 贴着仪表拉帧上限跑的两档：波动比「目标 60、实际 40–55」更均匀。
    case fps45 = 45
    case fps50 = 50
    case fps60 = 60

    var title: String { self == .fps60 ? "60 FPS（实验）" : "\(rawValue) FPS" }
    var sourceFPS: Int { max(30, rawValue) }
    var bitrate: Int { 2_500_000 * rawValue / 25 }
}

enum ZeehoVideoMode: Int, CaseIterable, Sendable {
    case transcode = 0, relay = 1
    var title: String { self == .relay ? "H.264 直传（实验）" : "兼容转码" }
    func effective(for rate: ZeehoFrameRate) -> Self {
        // A compressed P-frame cannot be discarded to turn a 30 FPS source into 25 FPS.
        rate == .fps25 ? .transcode : self
    }
}

/// 仪表输出的编码码率。自动档按 profile 的像素倍率从 2.5 Mbit/s 起算并随帧率放大；
/// 手动档直接给定值。码率越高越清晰，也越吃仪表 Wi-Fi 和解码能力。
enum ZeehoBitrate: Int, CaseIterable, Sendable {
    case auto = 0, m12 = 12, m15 = 15, m18 = 18, m24 = 24, m30 = 30

    var title: String { self == .auto ? CWL("自动（随帧率）") : "\(rawValue) Mbit/s" }
    var bitsPerSecond: Int? { self == .auto ? nil : rawValue * 1_000_000 }
}

/// H.264 编码档位。Main 允许 CABAC，同码率下文字更干净；极个别老解码器只认 Baseline。
enum ZeehoEncodeProfile: Int, CaseIterable, Sendable {
    case baseline = 0, main = 1

    var title: String { self == .baseline ? CWL("Baseline（兼容）") : CWL("Main（更清晰）") }
}

/// A bounded compressed-frame FIFO. On overflow, discard the dependent GOP and wait for IDR.
/// The owner supplies synchronization and SPS/PPS with every keyframe.
struct ZeehoRelayBuffer {
    private var frames: [Data] = []
    private var bytes = 0
    private(set) var waitingForKeyframe = true
    private(set) var discardedGroups = 0
    let maximumFrames: Int
    let maximumBytes: Int

    init(maximumFrames: Int = 30, maximumBytes: Int = 8 * 1024 * 1024) {
        precondition(maximumFrames > 0 && maximumBytes > 0)
        self.maximumFrames = maximumFrames
        self.maximumBytes = maximumBytes
    }

    mutating func reset() {
        frames.removeAll(keepingCapacity: true)
        bytes = 0
        waitingForKeyframe = true
    }

    /// True means that a new keyframe is required. Never retain a dependent tail after overflow.
    mutating func append(_ data: Data, keyframe: Bool) -> Bool {
        if data.count > maximumBytes {
            reset(); discardedGroups += 1
            return true
        }
        if frames.count >= maximumFrames || bytes + data.count > maximumBytes {
            reset(); discardedGroups += 1
        }
        guard !waitingForKeyframe || keyframe else { return true }
        waitingForKeyframe = false
        frames.append(data); bytes += data.count
        return false
    }

    mutating func pop() -> Data? {
        guard !frames.isEmpty else { return nil }
        let result = frames.removeFirst()
        bytes -= result.count
        return result
    }
}

struct InstrumentFrameSize: Equatable, Sendable, CustomStringConvertible {
    let width: Int
    let height: Int

    var description: String { "\(width)×\(height)" }

    func fittedRect(for source: CGSize) -> CGRect {
        let canvasWidth = CGFloat(width), canvasHeight = CGFloat(height)
        let scale = min(canvasWidth / source.width, canvasHeight / source.height)
        let w = source.width * scale, h = source.height * scale
        return CGRect(x: (canvasWidth - w) / 2, y: (canvasHeight - h) / 2, width: w, height: h)
    }
}

/// AE5i 私人版：只留 AE5i 一个仪表。其他极核/台铃入口已删。
enum TailingDisplayProfile: Equatable, Sendable {
    /// 2026 款极核 AE5i（TDQ0211Z，仪表 MCU CF_AE5iMA12266）：
    /// 原厂固件每次上报 1024×488；第三方 AE5_i 1.0.1（全屏投屏）
    /// 改报 1024×600。两种都接受，按仪表上报的一比一出。
    /// 帧率参考 30，走 PXC 10922/10711/10710。25 FPS，
    /// 自动码率约 2.5 Mbit/s。
    case zeehoAE5i

    var isZeeho: Bool { true }

    /// 上次会话仪表上报的画面尺寸（UserDefaults 持久化）。
    /// CarPlay 源画面必须在会话开始前定好，而仪表尺寸要到媒体协商才知道，
    /// 所以用上次记住的尺寸做计划；没记过时默认改版全屏 1024×600（构建 68，用户固件 1.0.1 固定上报 600，
    /// 重装后第一次就全屏，不再先 488 第二次才 600）。
    /// 仪表换固件改尺寸后，第一次仍按旧尺寸出（上下或左右留黑边），
    /// 本次协商会更新记录，下次会话即满屏。
    static var rememberedSize: InstrumentFrameSize {
        let defaults = UserDefaults.standard
        let size = InstrumentFrameSize(width: defaults.integer(forKey: "zeehoLastDisplayWidth"),
                                       height: defaults.integer(forKey: "zeehoLastDisplayHeight"))
        return Self.zeehoAE5i.outputSize(for: size) ?? InstrumentFrameSize(width: 1024, height: 600)
    }

    /// 媒体协商拿到仪表上报尺寸后记下来，供下次会话做画面计划。
    /// 只认 AE5i 的两种尺寸，其他值不记。
    static func rememberReportedSize(_ size: InstrumentFrameSize) {
        guard Self.zeehoAE5i.outputSize(for: size) != nil else { return }
        UserDefaults.standard.set(size.width, forKey: "zeehoLastDisplayWidth")
        UserDefaults.standard.set(size.height, forKey: "zeehoLastDisplayHeight")
    }

    /// CarPlay starts producing frames before the instrument reports its media dimensions,
    /// so plan from the last reported size; without a record, default to the modified full-screen 1024×600.
    var preferredSize: InstrumentFrameSize {
        Self.rememberedSize
    }

    /// 编码码率随仪表输出像素数放大。AE5i 用 2.5 Mbit/s 基准。
    var bitrateScale: Double { 1 }

    /// AE5i 不用 AE4i 那套优先画质的编码设置。
    var prioritizesEncodingQuality: Bool { false }

    func outputSize(for reported: InstrumentFrameSize) -> InstrumentFrameSize? {
        // 只认 AE5i 的两种上报尺寸：原厂固件 1024×488，
        // 第三方 AE5_i 1.0.1 全屏投屏 1024×600。其他尺寸
        // 说明仪表换了不认识的固件，直接拒绝，别悄悄缩放到
        // 别的尺寸出画。
        guard reported.width == 1024, [488, 600].contains(reported.height) else { return nil }
        return reported
    }
}
