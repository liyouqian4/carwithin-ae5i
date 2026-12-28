import CoreImage
import Foundation
import UIKit
import VideoToolbox

/// Keeps encoding and the instrument's TCP frame requests off the CarPlay receive queue.
final class ZeehoOutput {
    private let queue = DispatchQueue(label: "CarWithin.zeeho", qos: .userInitiated)
    private var session: Session?
    private var bmsImage: CGImage?
    private var bmsConfiguration = ANTBMSCardConfiguration()

    func setBMSOverlay(_ image: CGImage?, configuration: ANTBMSCardConfiguration) {
        bmsImage = image; bmsConfiguration = configuration
        let current = session
        queue.async { current?.setBMSOverlay(image, configuration: configuration) }
    }

    func discardRenderCaches() {
        let current = session
        queue.async { current?.discardRenderCaches() }
    }
    deinit { stop() }

    func start(localAddress: String, targetAddress: String, profile: TailingDisplayProfile,
               frameRate: ZeehoFrameRate = .fps25,
               bitrateOverride: Int? = nil, encodeProfile: ZeehoEncodeProfile = .baseline,
               videoMode: ZeehoVideoMode = .transcode, sourceSize: InstrumentFrameSize? = nil,
               phone: TailingPhoneInfo, onState: @escaping (String) -> Void,
               onLog: @escaping (String) -> Void, requestKeyframe: @escaping () -> Void,
               onKeyEvent: ((ZeehoKeyEvent) -> Void)? = nil,
               standbyMode: Bool = false,
               onStandby: ((Bool) -> Void)? = nil,
               onStandbyFailure: ((String) -> Void)? = nil,
               homeWaitMode: Bool = false,
               onHomeWait: ((Bool) -> Void)? = nil,
               onHomeWaitFailure: ((String) -> Void)? = nil,
               onOutputFailure: ((String) -> Void)? = nil) {
        stop()
        // 自动档按像素数放大码率（2048×968 是旧款 1024×480 的 4 倍，再留余量给文字边缘），
        // 手动档直接采用用户选的 Mbit/s；上限 24 Mbit/s 是为了压住帧率抖动。
        let automatic = min(24_000_000, Int((Double(frameRate.bitrate) * profile.bitrateScale).rounded()))
        let bitrate = bitrateOverride ?? automatic
        // AE5i 专用：仪表上报 1024×488（原厂）或 1024×600（改版全屏），
        // 源画面一比一，不缩放；码率按像素数自动算（约 2.5 Mbit/s），
        // 不要用 AE4i 的 15 Mbit/s。
        if profile == .zeehoAE5i {
            onLog("AE5i 专用：1024×488 / 1024×600 一比一 · 目标 \(frameRate.rawValue) FPS · 码率 \(String(format: "%.1f", Double(bitrate) / 1_000_000)) Mbit/s · 兼容转码")
        }
        let level: CFString = encodeProfile == .main
            ? kVTProfileLevel_H264_Main_AutoLevel
            : kVTProfileLevel_H264_Baseline_AutoLevel
        let next = Session(queue: queue, localAddress: localAddress, targetAddress: targetAddress,
                           profile: profile, frameRate: frameRate, videoMode: videoMode,
                           sourceSize: sourceSize ?? profile.preferredSize, bitrate: bitrate,
                           prioritizeQuality: profile.prioritizesEncodingQuality,
                           profileLevel: level, encodeProfileName: encodeProfile.title, phone: phone,
                           onState: onState, onLog: onLog, requestKeyframe: requestKeyframe,
                           onKeyEvent: onKeyEvent, standbyMode: standbyMode,
                           onStandby: onStandby, onStandbyFailure: onStandbyFailure,
                           homeWaitMode: homeWaitMode, onHomeWait: onHomeWait,
                           onHomeWaitFailure: onHomeWaitFailure,
                           onOutputFailure: onOutputFailure)
        session = next
        let overlay = bmsImage, configuration = bmsConfiguration
        queue.async {
            next.setBMSOverlay(overlay, configuration: configuration)
            next.start()
        }
    }

    func append(_ data: Data, codec: VideoCodec, keyframe: Bool) {
        guard codec == .h264 else { return }
        session?.append(data, keyframe: keyframe)
    }

    /// 待命模式：对外暴露“是否正等 SET”，供按键入口拦截 SET 用。
    var isStandbyWaiting: Bool { session?.isStandbyWaiting ?? false }

    /// 待命模式：用户点“直接开始投屏”时调用，进入视频发送。
    func beginCasting() { session?.beginCasting() }

    /// `*` 软退出：切待命画面保活（不发停止投屏通知、不停视频循环），不动本机 CarPlay 会话，
    /// 也不关 PXC 连接；仪表显示待命画面，按 SET 可直接切回 live。
    func park() { session?.parkForSoftExit() }

    /// `*` 软退出：是否正停放等 SET，供按键入口拦截 SET / 切前台用。
    var isSoftParked: Bool { session?.isSoftParked ?? false }

    /// 待命画面下按 BACK = 回家：发 control 0 回原生主界面，进回家访问模式。
    /// 返回 true = 已接受回家请求（只在待命画面态有效，重复按 BACK 只执行一次）。
    @discardableResult
    func goHome() -> Bool { session?.goHome() ?? false }

    /// 是否正在投屏（视频在流），供省电看门狗用。
    var isCasting: Bool { session?.isCasting ?? false }

    func stop() {
        guard let previous = session else { return }
        session = nil
        previous.cancel()
        queue.async { previous.close() }
    }

    private final class Session: @unchecked Sendable {
        let queue: DispatchQueue
        let onState: (String) -> Void
        let onLog: (String) -> Void
        let requestKeyframe: () -> Void
        private let lock = NSLock()
        private var cancelled = false
        private var acceptingFrames = true
        private var queued = 0
        private var skipping = false
        private var decoded: CVPixelBuffer?
        private var decodeError: Error?
        private var encoded: Result<H264EncodedFrame, Error>?

        private let connection: TailingConnection
        private let frameRate: ZeehoFrameRate
        private let sourceSize: InstrumentFrameSize
        private let bitrate: Int
        private let prioritizeQuality: Bool
        private let profileLevel: CFString
        private let encodeProfileName: String
        private var usesRelay: Bool
        private var isRelaying: Bool { lock.withLock { usesRelay } }
        private let relayCondition = NSCondition()
        private var relayBuffer = ZeehoRelayBuffer()
        private var relayParameters = VideoParameterSets(codec: .h264)
        private var relayValidated = false
        private var relayError: Error?
        private var relayInputFrames = 0
        private var relayKeyframeRequestedAt = -Double.infinity
        private var relayPullTime = 0.0
        private var relayWriteTime = 0.0
        private var decoder: TailingH264Decoder?
        private var encoder: H264Encoder?
        private var parameters = VideoParameterSets(codec: .h264)
        private var waitingForIDR = true
        private var latest: CVPixelBuffer?
        private let canvas = InstrumentVideoCanvas()
        private var fresh = false
        private let origin = ProcessInfo.processInfo.systemUptime
        private var lastFrame = -Double.infinity
        private var lastKeyframe = -Double.infinity
        private var lastCodecFailure = -Double.infinity
        private var nextHeartbeat = 0.0
        private var counter: UInt32 = 0
        private var loggedSource = false
        private var lastReply: Double?
        private var sentPicture = false
        private var status = ""
        /// 待命模式：连上仪表后先不发视频，等 SET 再开始。默认关。
        private let standbyMode: Bool
        private let onStandby: ((Bool) -> Void)?
        private let onStandbyFailure: ((String) -> Void)?
        /// 待命模式状态（lock 保护）：released = 已收到 SET 或点了“直接开始投屏”；
        /// parked = 当前正等 SET。
        private var standbyReleased = false
        private var standbyParked = false
        /// 回家访问模式（ReceiverViewController forceHomeWait 时才 true）：
        /// control 0 回原生主界面后，握手循环维持连接、不推视频，等原生主界面按 SET。
        private let homeWaitMode: Bool
        private let onHomeWait: ((Bool) -> Void)?
        private let onHomeWaitFailure: ((String) -> Void)?
        /// 正常投屏中会话死了（非回家访问、非 `*` 停放）：通知界面层进空闲监听探针，
        /// 等仪表回来自动重连。以前这里没有回调，只记日志就收尾（日志 7a2db8df）。
        private let onOutputFailure: ((String) -> Void)?
        /// 回家访问状态（lock 保护）：homeWaitRequested = 待命画面下按了 BACK，正在回原生主界面；
        /// homeWaiting = 当前会话正在握手循环里等 SET；homeReleased = 已检测到 SET、切回 live。
        /// homeWaitRequested 在 beginCasting 恢复 live 时清掉——此后会话死了不再走回家访问回退。
        private var homeWaitRequested = false
        private var homeWaiting = false
        private var homeReleased = false
        /// 按 BACK 发 control 0 的时刻（uptime）：control 0 已发 5 秒会话仍在，
        /// 说明仪表没按预期关会话，主动断开进握手循环，不卡在待命画面上。
        private var goHomeAt = -Double.infinity
        /// 回家访问循环开始的时刻（uptime）：只认这之后的重复 0x70，握手时的那次不算。
        private var homeWaitLoopStartedAt: Double?
        /// 循环开始后收到的重复 0x70 时刻（uptime 列表，lock 保护）。
        private var repeatMediaStarts: [Double] = []
        /// `*` 软退出停放（lock 保护）：会话留着、只停视频，等 SET / 切前台再恢复。
        /// 与开局待命（standbyMode）不同：这是中途停放，不依赖待命开关。
        private var softParked = false
        /// 软退出时发过 0x20590 control 0，恢复时必须重发 control 1。
        private var mirrorStopped = false
        /// 开局待命时握手没发 control 1（defer），等 SET 时补发。`beginCasting` 里清掉。
        private var mirrorDeferred = false
        /// 恢复投屏后下一帧强制关键帧（lock 保护）：仪表重启解码器后需要 IDR 才能出画面。
        private var forceKeyframeOnce = false
        /// 待命画面保活（只在会话输出线程上读写）：静态卡的像素缓冲（每会话按实际尺寸生成一次），
        /// 上一次推待命画面的时间（5 FPS 节奏用），以及待命画面首帧是否已记过日志
        /// （与 live 的 sentPicture 分开，互不干扰）。
        private var cachedStandbyCard: CVPixelBuffer?
        private var lastCardSendAt = -Double.infinity
        private var cardPictureSent = false
        /// 路 C 探针（只在会话输出线程上读写）：home-wait 里回应 0x72 拉帧推一帧待命画面
        /// 的节流时间戳与已发帧数。构建 43 探路用：验证拉帧是不是 ack 驱动、会话会不会
        /// 因此活过约 11 秒、[0x71c] 会不会变 4（屏上出 SET 入口）。
        /// 构建 46：探针默认关闭（homeWaitProbeEnabled = false）——干净测试 control 1
        /// 翻状态 4 后会话能否不靠视频活着。探针代码留着，想恢复时把开关改回 true 即可。
        private let homeWaitProbeEnabled = false
        private var lastProbeSendAt = -Double.infinity
        private var probeFramesSent = 0
        /// 探针读失败日志节流（只在会话输出线程上读写）：同类失败 1 秒内只记一行，
        /// 防止视频通道 EOF 后循环空转刷日志（构建 43 实测：1 秒 5092 行，冲掉了整段测试记录）。
        private var lastProbeErrorLogAt = -Double.infinity

        /// 视频通道读/写失败里哪些是“会话已死”：.closed 本身，或包在 .channel 里面的
        /// .closed。checkHealth 查不出来——它只看连接级 closed/failure 标志，视频通道
        /// 单独 EOF 不会置位；但 EOF 的 socket 用 poll 查永远“可读”，不把它当致命错抛出去，
        /// 循环就会空转刷日志。超时（5 秒没拉帧）不是致命错：会话可能只是安静，要继续等。
        private static func isSessionClosed(_ error: Error) -> Bool {
            if case TailingError.closed = error { return true }
            if case TailingError.channel(_, let inner) = error { return isSessionClosed(inner) }
            return false
        }

        init(queue: DispatchQueue, localAddress: String, targetAddress: String, profile: TailingDisplayProfile,
             frameRate: ZeehoFrameRate,
             videoMode: ZeehoVideoMode, sourceSize: InstrumentFrameSize, bitrate: Int,
             prioritizeQuality: Bool, profileLevel: CFString, encodeProfileName: String,
             phone: TailingPhoneInfo, onState: @escaping (String) -> Void, onLog: @escaping (String) -> Void,
             requestKeyframe: @escaping () -> Void, onKeyEvent: ((ZeehoKeyEvent) -> Void)? = nil,
             standbyMode: Bool = false, onStandby: ((Bool) -> Void)? = nil,
             onStandbyFailure: ((String) -> Void)? = nil,
             homeWaitMode: Bool = false, onHomeWait: ((Bool) -> Void)? = nil,
             onHomeWaitFailure: ((String) -> Void)? = nil,
             onOutputFailure: ((String) -> Void)? = nil) {
            self.queue = queue
            self.frameRate = frameRate
            self.sourceSize = sourceSize
            self.bitrate = bitrate
            self.prioritizeQuality = prioritizeQuality
            self.profileLevel = profileLevel
            self.encodeProfileName = encodeProfileName
            self.standbyMode = standbyMode
            self.mirrorDeferred = standbyMode || homeWaitMode
            self.onStandby = onStandby
            self.onStandbyFailure = onStandbyFailure
            self.homeWaitMode = homeWaitMode
            // 以 homeWaitMode 出生的会话（握手循环重连轮次）本身就是回家访问会话：
            // 死后必须走 onHomeWaitFailure 无限重连，不能走“输出失败”分支。
            // 构建 41 实测（日志 c799bfad）：第 1 轮重连会话死于 19:28:56，因 homeWaitRequested
            // 仍是 false 而走了输出失败分支，之后再无重连，表现为“再退出就连不上”。
            // beginCasting 恢复 live 时会清掉它，生命周期不变。
            self.homeWaitRequested = homeWaitMode
            self.onHomeWait = onHomeWait
            self.onHomeWaitFailure = onHomeWaitFailure
            self.onOutputFailure = onOutputFailure
            // AE5i 私人版：永远兼容转码，不走直传。
            self.usesRelay = false
            self.onState = onState
            self.onLog = onLog
            self.requestKeyframe = requestKeyframe
            // 构建 47：回家访问不再 defer control 1——0x20000 一到就发（原作者顺序，
            // 先于辅通道 0x10/0x70），走 startZeehoMirror；构建 46 的事后补发
            // （configMirror 路）没翻动 [0x71c]，所以这次改在握手时发。
            // 开局待命仍 defer，control 1 由待命画面入口补发（ensureMirrorStarted）。
            self.connection = TailingConnection(localIP: localAddress, targetIP: targetAddress,
                profile: profile, phone: phone, onKeyEvent: onKeyEvent,
                deferMirrorStart: standbyMode, log: onLog)
            // onMediaStart 回调必须在 connection 赋值后才挂：闭包捕获 self，而 init
            // 未完成前不能捕获 self（构建 40 编译失败：used before being initialized）。
            // 0x70 只在握手/投屏时才到，不可能在 init 返回前触发，所以这里挂是安全的。
            self.connection.onMediaStart = { [weak self] at in self?.recordMediaStart(at: at) }
        }

        /// 0x70 到达（TailingConnection 回调，auxiliary 线程）：只记回家访问循环开始后的重复 0x70，
        /// 握手时的那次不算。到达时间记进诊断日志，供确认 SET 信号是 0x72 还是 0x70。
        private func recordMediaStart(at time: Double) {
            let logged: (elapsed: Double, count: Int)? = lock.withLock {
                guard let startedAt = homeWaitLoopStartedAt, homeWaiting, time > startedAt else { return nil }
                repeatMediaStarts.append(time)
                return (time - startedAt, repeatMediaStarts.count)
            }
            guard let logged else { return }
            onLog(String(format: "[回家访问] 媒体启动 0x70 到达（进入 home-wait 后 %.1f 秒，第 %d 次）", logged.elapsed, logged.count))
        }

        func discardRenderCaches() { canvas.discardRenderCaches() }
        // Output-queue only. Once compositing is needed, remain in transcode
        // until the next session to avoid switching codecs on a dependent P-frame.
        func setBMSOverlay(_ image: CGImage?, configuration: ANTBMSCardConfiguration) {
            canvas.setBMSOverlay(image, configuration: configuration)
            guard image != nil else { return }
            let switched = lock.withLock {
                guard usesRelay else { return false }
                usesRelay = false
                return true
            }
            if switched {
                relayCondition.lock(); relayCondition.broadcast(); relayCondition.unlock()
                onLog(CWL("BMS 电池卡片已启用，本次极核输出自动改用兼容转码"))
                requestKeyframe()
            }
        }

        /// 待命模式：是否正显示待命画面等 SET（按键入口用它判断要不要拦截 SET）。
        var isStandbyWaiting: Bool {
            lock.withLock { standbyMode && standbyParked && !cancelled }
        }

        /// `*` 软退出：是否正显示待命画面等 SET（按键入口用它判断要不要拦截 SET / 切前台）。
        var isSoftParked: Bool {
            lock.withLock { softParked && !cancelled }
        }

        /// 是否正在投屏（live 视频在流）：会话存在、没在开局待命等 SET、没被 `*` 软退出停放、
        /// 没在回家访问握手循环里。
        /// 待命画面保活时视频也在流，但推的是静态卡、不算 live 投屏，所以这里仍为 false；
        /// 回家访问只握手、不推视频，同样不算投屏。
        /// 省电看门狗用它判断“有没有在投屏”，待命画面 / 回家访问 30 分钟无 live 投屏仍自动停（语义不变）。
        /// 注意正常投屏时 standbyReleased 也是 false（只在待命/恢复路径里置位），
        /// 所以不能拿 standbyReleased 判断；待命等 SET 看 standbyParked，`*` 停放看 softParked。
        /// 不靠 Wi-Fi（车机 Wi-Fi 熄火后也不断，见 AE5I.md）。
        var isCasting: Bool {
            lock.withLock { !standbyParked && !softParked && !homeWaiting && !cancelled }
        }

        /// `*` 软退出：不再发 0x20590 control 0——实测 control 0 会让仪表关整个会话
        /// （日志 6aee447d），“会话保持”只在仪表配合时才成立，它不配合。
        /// 改切待命画面保活：会话、心跳、视频循环都保持，只把画面换成静态待命卡
        /// （5 FPS，见 pumpStandbyCard）；投屏进行中按键继续走 ECSDK 透传，
        /// 仪表按 SET 可直接切回 live。由 NativeReceiver 的软退出路径调用。
        /// 已在待命画面时重复按 `*` 直接忽略，不重复停放、不刷日志。
        func parkForSoftExit() {
            let shouldPark = lock.withLock { () -> Bool in
                guard !cancelled, !softParked, !standbyParked else { return false }
                softParked = true
                return true
            }
            guard shouldPark else { return }
            onLog(CWL("[* 退出] 进入待命画面保活（5 FPS），会话保持，仪表按 SET 可直接重新进入"))
        }

        /// 待命画面下按 BACK = 回家：发 0x20590 control 0（仪表约 1 秒后关会话、回原生主界面），
        /// 置 homeWaitRequested——会话死后不走待命重连，走回家访问无限握手循环。
        /// 只在待命画面态（开局待命 standbyParked / `*` 停放 softParked）有效；
        /// 重复按 BACK 只执行一次（第二次直接返回 false）。
        /// - Returns: true = 已接受回家请求（发了 control 0，或 control 1 没发过所以跳过但仍进回家流程）。
        @discardableResult
        func goHome() -> Bool {
            let shouldGo = lock.withLock { () -> Bool in
                guard !cancelled, !homeWaitRequested, (softParked || standbyParked) else { return false }
                homeWaitRequested = true
                goHomeAt = ProcessInfo.processInfo.systemUptime
                return true
            }
            guard shouldGo else { return false }
            let sent = connection.stopMirror()
            onLog(sent
                ? CWL("[回家] 待命画面下按 BACK，已发停止投屏通知（control 0），等仪表回原生主界面…")
                : CWL("[回家] 待命画面下按 BACK，未发过开始投屏通知、跳过 control 0，等会话结束…"))
            return true
        }

        /// 待命画面恢复：收到 SET、switchFront 或用户点“直接开始投屏”时调用，切回 live 视频。
        /// control 1 只在还没发过时补发（开局待命 defer 时；待命画面入口已补发过一次的
        /// 不再重复）。无论 control 1 发没发，从待命画面切回 live 都强制下一帧为关键帧——
        /// 待命画面是 IDR-only 的静态帧，live 第一帧若是 P 帧会拿待命画面当参考帧解出重影。
        func beginCasting() {
            let (needsMirrorStart, wasCard, _) = lock.withLock { () -> (Bool, Bool, Bool) in
                standbyReleased = true
                let restart = mirrorStopped || mirrorDeferred
                // 待命画面（开局待命 standbyParked / `*` 停放 softParked）也是要清的状态：
                // 只清 softParked 会让待命画面循环继续跑，live 永远回不来。
                let wasCard = softParked || standbyParked
                // 回家访问恢复：清 homeWaiting/homeWaitRequested——此后会话死了不再走回家访问回退；
                // homeReleased 让 home-wait 循环放行进 live。
                let wasHomeWait = homeWaiting
                if wasHomeWait {
                    homeWaiting = false
                    homeReleased = true
                    homeWaitRequested = false
                }
                softParked = false
                mirrorStopped = false
                mirrorDeferred = false
                if restart || wasCard || wasHomeWait { forceKeyframeOnce = true }
                if wasCard { cardPictureSent = false }
                return (restart, wasCard, wasHomeWait)
            }
            if wasCard { onLog(CWL("待命画面：收到恢复，切回 live CarPlay 视频")) }
            // 回家访问的恢复判定日志由 home-wait 循环记（拉帧次数/时长），这里只做状态切换。
            guard needsMirrorStart else { return }
            do {
                try connection.restartMirror()
            } catch {
                onLog(CWL("重新开始投屏失败：{1}", [String(describing: error.localizedDescription)]))
            }
            requestKeyframe()
        }

        /// 待命画面保活：进入待命画面即视为已开始投屏。defer 时 control 1 还没发过，
        /// 在这里补发（复用 restartMirror，不另起控制消息），再推待命画面；
        /// 已发过则什么都不做。补发失败只记日志、不抛错——拉帧循环仍会跑，
        /// 会话真死了由 checkHealth 发现。
        private func ensureMirrorStarted() {
            let needsStart = lock.withLock { () -> Bool in
                guard mirrorDeferred else { return false }
                mirrorDeferred = false
                forceKeyframeOnce = true
                return true
            }
            guard needsStart else { return }
            do {
                try connection.restartMirror()
            } catch {
                onLog(CWL("待命画面：补发开始投屏通知失败：{1}", [String(describing: error.localizedDescription)]))
            }
        }

        /// 回家访问等待循环（只在会话输出线程上跑）：握手已完成，control 1 已在入口补发
        /// （构建 46 路 P）；轮询视频通道等拉帧。
        /// 构建 46：探针关闭（homeWaitProbeEnabled = false）——只看、不读、不回应拉帧，
        /// 干净测试 control 1 翻状态 4 后会话能否不靠视频活着（对标原作者 SET 入口屏活几分钟）。
        /// 构建 45 已证实探针能保活，但推视频会把仪表拉回投屏画面、主界面待不住，所以这次不推视频。
        /// 恢复判定不变：只认重复 0x70 后有拉帧跟进（0x70 是仪表重跑 Mirror::start
        /// 才发的，我们喂帧不会触发）。会话死了（仪表掐断）就抛错，调用方走
        /// onHomeWaitFailure 重连。
        private func homeWaitLoop(size: InstrumentFrameSize) throws {
            let loopStartedAt = ProcessInfo.processInfo.systemUptime
            var firstPullAt: Double?
            var lastPullAt = -Double.infinity
            var pullCount = 0
            var lastProbeLogCount = 0
            var lastSurvivalLogAt = loopStartedAt
            while active {
                if lock.withLock({ homeReleased }) { return }
                do { try connection.checkHealth() } catch { throw error }
                let now = ProcessInfo.processInfo.systemUptime
                // 构建 46：每 10 秒记一次存活——control 1 翻状态 4 后会话能活多久，是本次实测的核心读数。
                if now - lastSurvivalLogAt >= 10 {
                    lastSurvivalLogAt = now
                    onLog(String(format: "[回家访问] 等待中：已等 %.0f 秒（control 1 已发、探针关闭）", now - loopStartedAt))
                }
                // 拉帧窗口：2 秒内没新拉帧就清零，避免一次孤立事件攒着以后误触发。
                if pullCount > 0, now - lastPullAt > 2 {
                    pullCount = 0
                    firstPullAt = nil
                    lock.withLock { repeatMediaStarts = [] }
                }
                if connection.videoChannelHasData() {
                    if !homeWaitProbeEnabled {
                        // 探针关闭：只看、不读、不回应。拉帧请求留在 socket 里，仪表在那头等着；
                        // 构建 42 已证实不回应时仪表约 11 秒掐会话——这次看 control 1 翻状态 4 后
                        // 是不是还掐。lastPullAt 每次都刷新，避免上面的窗口逻辑把 pullCount 清零、
                        // “首次拉帧”反复记。
                        if firstPullAt == nil {
                            firstPullAt = now
                            pullCount = 1
                            onLog(String(format: "[回家访问] 收到拉帧 0x72（进入 home-wait 后 %.1f 秒，探针已关、只计数不回应）", now - loopStartedAt))
                        }
                        lastPullAt = now
                        Thread.sleep(forTimeInterval: 0.2)
                    } else {
                        do {
                            let consumed = try pumpProbeFrame(size: size)
                            guard consumed > 0 else { continue }
                            pullCount += consumed
                            if firstPullAt == nil {
                                firstPullAt = now
                                onLog(String(format: "[回家访问] 首次拉帧 0x72（进入 home-wait 后 %.1f 秒）", now - loopStartedAt))
                            }
                            lastPullAt = now
                            // 每 10 次拉帧记一次，确认续拉在跑、会话还活着。
                            if pullCount - lastProbeLogCount >= 10 {
                                lastProbeLogCount = pullCount
                                onLog(String(format: "[探针] 拉帧持续中：已收 %d 次，回应 %d 帧", pullCount, probeFramesSent))
                            }
                        } catch {
                            // 会话已死（视频通道 EOF）必须抛出去走重连：checkHealth 查不出来，
                            // 不抛就会空转刷日志（构建 43 实测：1 秒 5092 行）。
                            if Self.isSessionClosed(error) { throw error }
                            do { try connection.checkHealth() } catch let healthError { throw healthError }
                            onLog(CWL("[回家访问] 拉帧读取失败（已忽略）：{1}", [String(describing: error.localizedDescription)]))
                            Thread.sleep(forTimeInterval: 0.5)
                            continue
                        }
                    }
                } else {
                    Thread.sleep(forTimeInterval: 0.05)
                }
                // 判定（探路版）：只认重复 0x70 后有拉帧跟进；持续拉帧不再触发恢复。
                let mediaStartThenPull = lock.withLock { !repeatMediaStarts.isEmpty } && pullCount >= 1
                if mediaStartThenPull {
                    onLog(CWL("[回家访问] 重复 0x70 后有拉帧跟进，判定用户按了 SET，切回 live"))
                    beginCasting()
                    return
                }
            }
        }

        /// 路 C 探针：回应一次 0x72 拉帧推一帧待命画面（复用待命卡编码，IDR-only）。
        /// 只消费一个拉帧请求（1:1 应答，拉帧是 ack 驱动）；≤5 FPS 节流——节流中不消费，
        /// 请求留在 socket 里等下一轮，避免读了请求却不给帧、把仪表晾在那。
        /// 返回消费的拉帧数（0 = 节流中没消费，1 = 消费了一个）。会话已死（视频通道
        /// EOF/.closed）时抛错——checkHealth 查不出视频通道单独 EOF，不抛就会空转刷日志；
        /// 其它读写失败（超时等）只记日志（1 秒内一行）、睡 0.5 秒再回，不掐会话。
        private func pumpProbeFrame(size: InstrumentFrameSize) throws -> Int {
            let now = ProcessInfo.processInfo.systemUptime
            guard now - lastProbeSendAt >= 0.2 else { Thread.sleep(forTimeInterval: 0.05); return 0 }
            do {
                try connection.waitForH264Request()
            } catch {
                if Self.isSessionClosed(error) { throw error }
                do { try connection.checkHealth() } catch let healthError { throw healthError }
                if now - lastProbeErrorLogAt >= 1 {
                    lastProbeErrorLogAt = now
                    onLog(CWL("[探针] 拉帧读取失败（已忽略）：{1}", [String(describing: error.localizedDescription)]))
                }
                Thread.sleep(forTimeInterval: 0.5)
                return 0
            }
            guard let card = standbyCardBuffer(size: size) else { Thread.sleep(forTimeInterval: 0.05); return 1 }
            var sent = false
            for _ in 0..<10 where active {
                let result = queue.sync { () -> H264EncodedFrame? in
                    guard active else { return nil }
                    return encode(card, size: size, at: ProcessInfo.processInfo.systemUptime, forceKeyframe: true)
                }
                guard let result else { Thread.sleep(forTimeInterval: 0.05); continue }
                do {
                    try connection.sendH264(result.data)
                    sent = true
                } catch {
                    if Self.isSessionClosed(error) { throw error }
                    do { try connection.checkHealth() } catch let healthError { throw healthError }
                    if now - lastProbeErrorLogAt >= 1 {
                        lastProbeErrorLogAt = now
                        onLog(CWL("[探针] 发送失败（已忽略）：{1}", [String(describing: error.localizedDescription)]))
                    }
                }
                break
            }
            guard sent else { return 1 }
            lastProbeSendAt = ProcessInfo.processInfo.systemUptime
            probeFramesSent += 1
            if probeFramesSent == 1 {
                onLog("[探针] 回应拉帧，推一帧待命画面（home-wait 探路）")
            }
            return 1
        }

        /// 待命画面保活：按 5 FPS 的节奏推静态卡，一次调用只做一小片工作（由两个待命循环反复调）。
        /// 编码策略：每次都经现有 `encode()` 重编码（不是缓存一帧复发）——复用已验证的
        /// live 路径（同一编码器、同一 SPS/PPS 处理、同一拉帧应答顺序），仪表解码器看到
        /// 的就是一段正常码流；静态图 5 FPS 的重编码开销可忽略。每帧都强制关键帧
        /// （IDR-only）：静态内容下 IDR 很小，换来零帧间依赖——任何一帧损坏下一帧即恢复。
        /// 拉帧处理：先把已到的拉帧请求全部消费掉再发一帧——仪表拉帧快于 5 FPS 时，
        /// 不消费的请求会在 socket 里积压、反压堵住仪表视频线程；仪表不拉帧时只等，
        /// 不报错，会话靠心跳维持，断开由 checkHealth 发现。
        /// 只在会话已死时抛错（调用方走既有失败链）；其它读写失败只记日志、不掐会话。
        private func pumpStandbyCard(size: InstrumentFrameSize) throws {
            let now = ProcessInfo.processInfo.systemUptime
            guard now - lastCardSendAt >= 0.2 else { Thread.sleep(forTimeInterval: 0.05); return }
            var pulls = 0
            while pulls < 64, connection.videoChannelHasData() {
                do {
                    try connection.waitForH264Request()
                    pulls += 1
                } catch {
                    // 视频通道 EOF 必须抛出去：checkHealth 查不出来，break 后外层循环
                    // 会立刻重调这里空转刷日志（构建 43 的探针就是这么刷的）。
                    if Self.isSessionClosed(error) { throw error }
                    do { try connection.checkHealth() } catch let healthError { throw healthError }
                    onLog(CWL("[诊断] 待命画面：拉帧读取失败（已忽略）：{1}", [String(describing: error.localizedDescription)]))
                    break
                }
            }
            guard pulls > 0 else { Thread.sleep(forTimeInterval: 0.05); return }
            guard let card = standbyCardBuffer(size: size) else { Thread.sleep(forTimeInterval: 0.05); return }
            var sent = false
            for _ in 0..<10 where active {
                let result = queue.sync { () -> H264EncodedFrame? in
                    guard active else { return nil }
                    return encode(card, size: size, at: ProcessInfo.processInfo.systemUptime, forceKeyframe: true)
                }
                guard let result else { Thread.sleep(forTimeInterval: 0.05); continue }
                do {
                    try connection.sendH264(result.data)
                    sent = true
                } catch {
                    do { try connection.checkHealth() } catch let healthError { throw healthError }
                    onLog(CWL("待命画面：发送失败（已忽略）：{1}", [String(describing: error.localizedDescription)]))
                }
                break
            }
            guard sent else { return }
            lastCardSendAt = ProcessInfo.processInfo.systemUptime
            reportCardFrameSent(size: size)
        }

        /// 待命画面帧的 FPS/内存记账：与 reportFrameSent 共用计数器（同线程调用），
        /// 但日志和状态文案分开——待命画面不记成 live 首帧，也不覆盖界面上的待命状态文案。
        private func reportCardFrameSent(size: InstrumentFrameSize) {
            let now = ProcessInfo.processInfo.systemUptime
            let firstCard = lock.withLock {
                if cardPictureSent { return false }
                cardPictureSent = true
                return true
            }
            if firstCard { onLog("待命画面首帧已发送 · \(size) · 5 FPS") }
            if let started = lastReply {
                counter &+= 1
                let duration = now - started
                if duration >= 5 {
                    let rate = Double(counter) / duration
                    let footprint = Self.physFootprintMB()
                    let memory = footprint >= 0 ? String(format: " · 内存 %.0f MB", footprint) : ""
                    onLog(String(format: "待命画面实际发送 %.1f FPS，目标 5 FPS（%.1f 秒 / %u 帧）%@",
                                 rate, duration, counter, memory))
                    if footprint > 3000 {
                        onLog("内存已超 3000 MB，iOS 随时会以内存不足杀掉 App（上限约 6.6 GB），请先停掉投屏再重开，别等它闪退")
                    }
                    counter = 0
                    lastReply = now
                }
            } else {
                lastReply = now
            }
        }

        /// 待命画面存活标记：进入待命画面后 15/30/60 秒各记一次“会话仍活着”，只记一次不刷屏。
        /// `since` 与 `fired` 由调用方循环局部保存（开局待命与 `*` 停放各一份）。
        private func logCardSurvivalMarkers(since: Double, fired: inout Set<Int>) {
            let elapsed = ProcessInfo.processInfo.systemUptime - since
            for mark in [15, 30, 60] where elapsed >= Double(mark) && !fired.contains(mark) {
                fired.insert(mark)
                onLog(CWL("待命保活：会话仍活着，已 {1} 秒", [String(describing: mark)]))
            }
        }

        /// 待命画面：静态卡，按会话尺寸现场画（深色底 + 大字“按 SET 进入 CarPlay” +
        /// 小字“极核 CarPlay”），无 logo、无图片、无 EVA/NERV 元素。
        /// UIGraphicsImageRenderer 是独立渲染器，可在后台线程用（与主线程无关）。
        private func standbyCardImage(size: InstrumentFrameSize) -> CGImage? {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = true
            let renderer = UIGraphicsImageRenderer(size: CGSize(width: size.width, height: size.height), format: format)
            let uiImage = renderer.image { _ in
                let bounds = CGRect(x: 0, y: 0, width: size.width, height: size.height)
                UIColor(red: 0.07, green: 0.08, blue: 0.12, alpha: 1).setFill()
                UIRectFill(bounds)
                let paragraph = NSMutableParagraphStyle()
                paragraph.alignment = .center
                // 大字按高度 11% 起，太宽就等比缩小，保证左右各留 5% 边距。
                var bigFontSize = CGFloat(size.height) * 0.11
                var bigAttributes: [NSAttributedString.Key: Any] = [
                    .font: UIFont.boldSystemFont(ofSize: bigFontSize),
                    .foregroundColor: UIColor.white,
                    .paragraphStyle: paragraph,
                ]
                let bigText = "按 SET 进入 CarPlay" as NSString
                var bigTextSize = bigText.size(withAttributes: bigAttributes)
                let maxTextWidth = CGFloat(size.width) * 0.9
                if bigTextSize.width > maxTextWidth {
                    bigFontSize *= maxTextWidth / bigTextSize.width
                    bigAttributes[.font] = UIFont.boldSystemFont(ofSize: bigFontSize)
                    bigTextSize = bigText.size(withAttributes: bigAttributes)
                }
                let smallFontSize = CGFloat(size.height) * 0.05
                let smallAttributes: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: smallFontSize),
                    .foregroundColor: UIColor(white: 0.65, alpha: 1),
                    .paragraphStyle: paragraph,
                ]
                let smallText = "极核 CarPlay" as NSString
                let smallTextSize = smallText.size(withAttributes: smallAttributes)
                let gap = CGFloat(size.height) * 0.04
                let totalHeight = bigTextSize.height + gap + smallTextSize.height
                var y = (CGFloat(size.height) - totalHeight) / 2
                bigText.draw(in: CGRect(x: 0, y: y, width: CGFloat(size.width), height: bigTextSize.height), withAttributes: bigAttributes)
                y += bigTextSize.height + gap
                smallText.draw(in: CGRect(x: 0, y: y, width: CGFloat(size.width), height: smallTextSize.height), withAttributes: smallAttributes)
            }
            return uiImage.cgImage
        }

        /// 待命画面像素缓冲：每会话按实际尺寸生成一次、复用；已是目标尺寸，
        /// `encode()` 里 `fittedImage` 会原样返回，不缩放、不拷贝。
        private func standbyCardBuffer(size: InstrumentFrameSize) -> CVPixelBuffer? {
            if let cachedStandbyCard { return cachedStandbyCard }
            guard let image = standbyCardImage(size: size),
                  let buffer = Self.pixelBuffer(from: image) else { return nil }
            cachedStandbyCard = buffer
            return buffer
        }

        /// CGImage → 32BGRA CVPixelBuffer（编码器输入格式），供待命画面用。
        private static func pixelBuffer(from image: CGImage) -> CVPixelBuffer? {
            var buffer: CVPixelBuffer?
            let attrs = [kCVPixelBufferCGImageCompatibilityKey: true,
                         kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary
            guard CVPixelBufferCreate(kCFAllocatorDefault, image.width, image.height,
                                      kCVPixelFormatType_32BGRA, attrs, &buffer) == kCVReturnSuccess,
                  let buffer else { return nil }
            CVPixelBufferLockBaseAddress(buffer, [])
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            guard let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer),
                                          width: image.width, height: image.height,
                                          bitsPerComponent: 8,
                                          bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)) else { return nil }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return buffer
        }

        func start() {
            report(CWL("正在连接极核仪表…"))
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                do {
                    let size = try connection.start()
                    guard active else { return }
                    report("仪表已连接 · \(size)，等待 CarPlay 画面…")
                    if standbyMode {
                        // 待命画面保活：握手和媒体协商已通过。进入待命画面即视为已开始投屏：
                        // defer 的 control 1 在这里补发，再按 5 FPS 推静态待命画面——仪表看到
                        // 视频在流就不会约 11 秒掐会话。原作者版就是一直推桌面视频保活的。
                        // 旧设计“连上、不推视频、等 SET 帧”已被实测推翻：主界面 SET 是仪表本地
                        // 处理，不发按键帧（日志 3c04b213、83682143；朋友 05:23 确认待命时
                        // “什么键都按了，但没有效果”）；不推视频的会话约 11 秒必被掐，
                        // 与 control 1 发没发无关。现在 SET 能到，是因为待命画面推着视频、
                        // 投屏进行中，按键才走 ECSDK 透传。
                        report(CWL("已连接，等待按 SET 进入投屏…"))
                        onLog(CWL("待命模式：已连接仪表，待命画面保活中，仪表按 SET 切回 CarPlay；也可点“直接开始投屏”"))
                        onStandby?(true)
                        lock.withLock { standbyParked = true }
                        ensureMirrorStarted()
                        onLog(CWL("进入待命画面保活（5 FPS）"))
                        var released = false
                        var disconnected: Error?
                        let cardSince = ProcessInfo.processInfo.systemUptime
                        var markersFired = Set<Int>()
                        while active && !released {
                            if lock.withLock({ standbyReleased }) { released = true; break }
                            do { try connection.checkHealth() } catch { disconnected = error; break }
                            logCardSurvivalMarkers(since: cardSince, fired: &markersFired)
                            do { try pumpStandbyCard(size: size) } catch { disconnected = error; break }
                        }
                        lock.withLock { standbyParked = false }
                        onStandby?(false)
                        if let disconnected {
                            let message = CWL("极核连接失败：{1}", [String(describing: disconnected.localizedDescription)])
                            onStandbyFailure?(message)
                            throw disconnected
                        }
                        guard active, released else { return }
                        onLog(CWL("待命模式：已开始投屏"))
                    }
                    if homeWaitMode {
                        // 回家访问：握手和媒体协商已通过。构建 47 路 P（原作者顺序）：
                        // control 1 已在 0x20000 分支里发出（先于辅通道 0x10/0x70，
                        // 不再 defer）；start() 只在 0x20000 到后才返回，所以到这里
                        // control 1 一定已发过——不再像构建 46 那样入口再补发一次
                        // （configMirror 路，实测没翻动 [0x71c]）。本次实测回答：
                        // 0x20000 时发的 control 1 能不能让 [0x71c] 变 4、屏上出 SET 入口、
                        // 会话不用探针视频也能活。探针关闭（见 homeWaitLoop）：干净测试，
                        // 不靠视频保活。恢复判定不变：只认重复 0x70 后有拉帧跟进。
                        report(CWL("回家访问：已连接，等仪表按 SET 回 CarPlay"))
                        onHomeWait?(true)
                        lock.withLock {
                            homeWaiting = true
                            homeWaitLoopStartedAt = ProcessInfo.processInfo.systemUptime
                            repeatMediaStarts = []
                        }
                        onLog(CWL("[回家访问] 已连接仪表，握手循环维持中（control 1 已在 0x20000 发出、探针关闭），等原生主界面按 SET"))
                        do {
                            try homeWaitLoop(size: size)
                        } catch {
                            lock.withLock { homeWaiting = false; homeWaitLoopStartedAt = nil }
                            onHomeWait?(false)
                            throw error
                        }
                        lock.withLock { homeWaiting = false; homeWaitLoopStartedAt = nil }
                        onHomeWait?(false)
                        guard active, lock.withLock({ homeReleased }) else { return }
                        onLog(CWL("[回家访问] 已恢复投屏"))
                    }
                    if isRelaying, sourceSize != size {
                        lock.withLock { usesRelay = false }
                        onLog("直传尺寸 \(sourceSize) 与仪表 \(size) 不同，本次改用兼容转码")
                        requestKeyframe()
                    }
                    if isRelaying {
                        onLog("极核使用 H.264 原码流直传，不执行手机端解码、缩放或编码；仪表兼容性需实测")
                        try runRelay(size: size)
                    }
                    if active {
                        onLog("极核使用兼容转码，CarPlay 源画面 \(sourceSize)，仪表输出 \(size)")
                        var first = true
                        var nextFrame = ProcessInfo.processInfo.systemUptime
                        // 待命画面存活标记用的循环局部状态（进入待命画面时起表）。
                        var cardSince = -Double.infinity
                        var cardMarkersFired = Set<Int>()
                        var wasParked = false
                        while active {
                            try connection.checkHealth()
                            // `*` 软退出停放：不再睡过去——改推待命画面保活（5 FPS），会话、
                            // 心跳、拉帧应答都保持；beginCasting() 放行后继续 live。
                            // 旧行为（停视频、不等拉帧）的问题：control 0 会让仪表关会话，
                            // 且不推视频的待命会话约 11 秒被掐（日志 2f59a4ad、3c04b213）。
                            if lock.withLock({ softParked }) {
                                if !wasParked {
                                    wasParked = true
                                    cardSince = ProcessInfo.processInfo.systemUptime
                                    cardMarkersFired = []
                                }
                                // 回家 fallback：control 0 已发 5 秒，会话仍在（仪表没按预期关会话，
                                // 可能卡住了）——主动断开进握手循环，不卡在待命画面上。
                                // 抛出的错由外层 catch 接住，homeWaitRequested 已置位，
                                // 会走 onHomeWaitFailure（不是待命重连）。
                                if lock.withLock({ homeWaitRequested }),
                                   ProcessInfo.processInfo.systemUptime - lock.withLock({ goHomeAt }) > 5 {
                                    onLog(CWL("[回家] control 0 已发 5 秒，会话仍在，主动断开进握手循环"))
                                    throw TailingError.closed
                                }
                                logCardSurvivalMarkers(since: cardSince, fired: &cardMarkersFired)
                                try pumpStandbyCard(size: size)
                                continue
                            }
                            wasParked = false
                            let ready = queue.sync { latest != nil }
                            if !ready { Thread.sleep(forTimeInterval: 0.05); continue }
                            let remaining = nextFrame - ProcessInfo.processInfo.systemUptime
                            if remaining > 0 { Thread.sleep(forTimeInterval: min(remaining, 0.04)); continue }
                            try connection.waitForH264Request()
                            nextFrame = ProcessInfo.processInfo.systemUptime + 1.0 / Double(frameRate.rawValue)
                            guard active else { break }
                            // 软退出恢复后第一帧强制关键帧（beginCasting 里置位）。
                            let forceKeyframeOnceNow = lock.withLock {
                                let forced = forceKeyframeOnce
                                forceKeyframeOnce = false
                                return forced
                            }
                            let result = queue.sync { () -> H264EncodedFrame? in
                                guard active, let image = latest else { return nil }
                                return encode(image, size: size, at: ProcessInfo.processInfo.systemUptime, forceKeyframe: first || forceKeyframeOnceNow)
                            }
                            guard let result else {
                                // Preserve the pending pull request until an encodable frame is available.
                                var recovered: H264EncodedFrame?
                                for _ in 0..<20 where active && recovered == nil {
                                    Thread.sleep(forTimeInterval: 0.05)
                                    recovered = queue.sync {
                                        guard let image = latest else { return nil }
                                        return encode(image, size: size, at: ProcessInfo.processInfo.systemUptime, forceKeyframe: true)
                                    }
                                }
                                guard let recovered else { throw TailingError.timeout(CWL("等待 H.264 编码画面")) }
                                try connection.sendH264(recovered.data)
                                first = false
                                reportFrameSent(size: size)
                                continue
                            }
                            try connection.sendH264(result.data)
                            first = false
                            reportFrameSent(size: size)
                        }
                    }
                } catch {
                    // 待命画面下会话死了：通知界面层走 onZeehoStandbyFailure 回退链
                    //（`*` 后待命重连、重连 3 次失败才回空闲监听探针），而不是静默收尾；
                    // 正常投屏中会话死了也一样：走 onOutputFailure 进空闲监听探针，
                    // 等仪表回来自动重连（以前只记日志就收尾，日志 7a2db8df 19:07:28
                    // 会话死后 70 秒无任何重连尝试，界面还显示“运行中”）。
                    // 回家访问下会话死是设计内的循环（仪表约 11 秒掐断就重连）：不记成“失败”，
                    // 只记一行握手循环标记，走 onHomeWaitFailure 无限重连。
                    let diedWhileParked = lock.withLock { softParked }
                    let diedWhileGoingHome = lock.withLock { homeWaitRequested }
                    if active {
                        if diedWhileGoingHome {
                            onLog(CWL("[回家访问] 会话已关闭（仪表掐断），重连握手中…"))
                            report(CWL("回家访问：握手循环维持中，等仪表按 SET 回 CarPlay"))
                        } else {
                            onLog(CWL("极核输出失败：{1}", [String(describing: error.localizedDescription)]))
                            report(CWL("极核连接失败：{1}", [String(describing: error.localizedDescription)]))
                        }
                    }
                    if diedWhileGoingHome {
                        onHomeWaitFailure?(CWL("[回家访问] 会话已关闭，正在重连握手…"))
                    } else if diedWhileParked {
                        onStandbyFailure?(CWL("[* 退出] 停放时仪表连接已断开，回到空闲监听"))
                    } else if active {
                        // 用户主动停掉时 active 为 false，不进探针。
                        onOutputFailure?(CWL("[重连] 会话已断开，正在等仪表回来自动重连"))
                    }
                }
                connection.close()
                queue.async { [self] in close() }
            }
        }

        private var active: Bool { lock.withLock { !cancelled } }

        func cancel() {
            lock.withLock { cancelled = true }
            relayCondition.lock(); relayCondition.broadcast(); relayCondition.unlock()
            connection.close()
        }

        func append(_ data: Data, keyframe: Bool) {
            if isRelaying {
                guard lock.withLock({ !cancelled && acceptingFrames }) else { return }
                appendRelay(data)
                return
            }
            let (accepted, needsKeyframe) = lock.withLock {
                guard !cancelled, acceptingFrames else { return (false, false) }
                if queued >= 6 {
                    let request = !skipping
                    skipping = true
                    return (false, request)
                }
                guard !skipping || keyframe else { return (false, false) }
                skipping = false
                queued += 1
                return (true, false)
            }
            if needsKeyframe { requestKeyframe() }
            guard accepted else { return }
            queue.async { [self] in
                defer { lock.withLock { queued -= 1 } }
                guard lock.withLock({ !cancelled && acceptingFrames }) else { return }
                decode(data, keyframe: keyframe)
            }
        }

        private func appendRelay(_ data: Data) {
            var needsKeyframe = false
            relayCondition.lock()
            defer {
                relayCondition.signal(); relayCondition.unlock()
                if needsKeyframe { requestRelayKeyframe() }
            }
            do {
                var picture: [Data] = []
                for unit in try AnnexB.units(in: data) {
                    if VideoCodec.h264.parameterSet(unit) != nil {
                        if relayParameters.absorb(unit) {
                            relayBuffer.reset(); relayValidated = false
                        }
                    } else { picture.append(unit) }
                }
                guard relayParameters.isComplete else { needsKeyframe = true; return }
                if !relayValidated {
                    let units = relayParameters.ordered.map { $0 as NSData }
                    let pointers = units.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }
                    var description: CMVideoFormatDescription?
                    let status = CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault,
                        parameterSetCount: pointers.count, parameterSetPointers: pointers,
                        parameterSetSizes: units.map(\.length), nalUnitHeaderLength: 4, formatDescriptionOut: &description)
                    guard status == noErr, let description else { throw ConfigurationError("H.264 直传参数无效（\(status)），请改用兼容转码") }
                    let dimensions = CMVideoFormatDescriptionGetPresentationDimensions(description,
                        usePixelAspectRatio: false, useCleanAperture: true)
                    let actual = InstrumentFrameSize(width: Int(dimensions.width.rounded()), height: Int(dimensions.height.rounded()))
                    guard actual == sourceSize else { throw ConfigurationError("H.264 源尺寸 \(actual) 与直传尺寸 \(sourceSize) 不同，请改用兼容转码") }
                    relayValidated = true
                    onLog("极核直传源规格：\(try relayParameters.codecString()) · \(actual)")
                }
                guard picture.contains(where: { [1, 5].contains(Int(VideoCodec.h264.nalType($0) ?? 0)) }) else { return }
                relayInputFrames += 1
                let keyframe = picture.contains { VideoCodec.h264.isRandomAccess($0) }
                var frame = Data()
                for unit in (keyframe ? relayParameters.ordered : []) + picture {
                    frame.append(contentsOf: [0, 0, 0, 1]); frame.append(unit)
                }
                needsKeyframe = relayBuffer.append(frame, keyframe: keyframe)
            } catch {
                relayError = error
            }
        }

        private func requestRelayKeyframe() {
            let now = ProcessInfo.processInfo.systemUptime
            relayCondition.lock()
            let needed = now - relayKeyframeRequestedAt >= 1
            if needed { relayKeyframeRequestedAt = now }
            relayCondition.unlock()
            if needed, active { requestKeyframe() }
        }

        private func nextRelayFrame() throws -> Data? {
            relayCondition.lock(); defer { relayCondition.unlock() }
            if let error = relayError { throw error }
            if let frame = relayBuffer.pop() { return frame }
            _ = relayCondition.wait(until: Date(timeIntervalSinceNow: 0.5))
            if let error = relayError { throw error }
            return relayBuffer.pop()
        }

        private func runRelay(size: InstrumentFrameSize) throws {
            var lastPicture = ProcessInfo.processInfo.systemUptime
            while active && isRelaying {
                try connection.checkHealth()
                guard let frame = try nextRelayFrame() else {
                    guard active, isRelaying else { break }
                    requestRelayKeyframe()
                    if ProcessInfo.processInfo.systemUptime - lastPicture >= 10 {
                        throw ConfigurationError("H.264 直传连续 10 秒未收到完整源画面，请查看锁屏前后日志或改用兼容转码")
                    }
                    continue
                }
                guard active else { break }
                let pullStarted = ProcessInfo.processInfo.systemUptime
                try connection.waitForH264Request()
                let writeStarted = ProcessInfo.processInfo.systemUptime
                try connection.sendH264(frame)
                let now = ProcessInfo.processInfo.systemUptime
                relayPullTime += writeStarted - pullStarted
                relayWriteTime += now - writeStarted
                lastPicture = now
                reportFrameSent(size: size)
            }
        }

        private func decode(_ data: Data, keyframe: Bool) {
            // 上游 36fa7ee：每帧 autoreleasepool，避免 IOSurface/CIImage 滞留致内存泄漏闪退。
            autoreleasepool {
                do {
                    var picture: [Data] = []
                    for unit in try AnnexB.units(in: data) {
                        if VideoCodec.h264.parameterSet(unit) != nil {
                            if parameters.absorb(unit) { waitingForIDR = true }
                        } else { picture.append(unit) }
                    }
                    if waitingForIDR {
                        // Throttle rebuilds while VideoToolbox is unavailable during a lock transition.
                        guard parameters.isComplete, keyframe, !picture.isEmpty else { return }
                        guard ProcessInfo.processInfo.systemUptime - lastCodecFailure >= 0.5 else {
                            requestKeyframe()
                            return
                        }
                        decoder?.invalidate()
                        decoder = try TailingH264Decoder(configuration: parameters.decoderConfigurationRecord(),
                            output: { [weak self] image in
                                guard let self else { return }
                                self.lock.withLock { self.decoded = image }
                            }, failure: { [weak self] error in
                                guard let self else { return }
                                self.lock.withLock { self.decodeError = error }
                            })
                        waitingForIDR = false
                    }
                    guard let decoder, !picture.isEmpty else { return }
                    try decoder.decode(AnnexB.lengthPrefixed(picture),
                        presentationTimeMicroseconds: Int64(ProcessInfo.processInfo.systemUptime * 1_000_000), isKeyframe: keyframe)
                    decoder.waitForFrames()
                    let (image, error) = lock.withLock {
                        defer { decoded = nil; decodeError = nil }
                        return (decoded, decodeError)
                    }
                    if let error { throw error }
                    if let image { latest = image; fresh = true }
                } catch {
                    decoder?.invalidate()
                    decoder = nil
                    lock.withLock { decoded = nil; decodeError = nil }
                    waitingForIDR = true
                    logCodecFailure(CWL("解码"), error)
                    requestKeyframe()
                }
            }
        }

        private func encode(_ image: CVPixelBuffer, size: InstrumentFrameSize, at now: Double, forceKeyframe: Bool) -> H264EncodedFrame? {
            // 上游 36fa7ee：同 decode，每帧 autoreleasepool。
            return autoreleasepool {
                do {
                    if !loggedSource {
                        loggedSource = true
                        let source = InstrumentFrameSize(width: CVPixelBufferGetWidth(image),
                                                         height: CVPixelBufferGetHeight(image))
                        onLog("极核源画面 \(source) → 输出 \(size)\(source == size ? "（一比一）" : "（\(source) 已缩放）")")
                    }
                    if encoder == nil {
                        guard now - lastCodecFailure >= 0.5 else { return nil }
                        encoder = try H264Encoder(width: size.width, height: size.height,
                                                  fps: frameRate.rawValue, bitrate: bitrate,
                                                  prioritizeQuality: prioritizeQuality,
                                                  profileLevel: profileLevel) { [weak self] result in
                            guard let self else { return }
                            self.lock.withLock { self.encoded = result }
                        }
                        lastKeyframe = -.infinity
                    }
                    guard let encoder else { return nil }
                    let fitted = try autoreleasepool { try fittedImage(image, to: size) }
                    try encoder.encode(fitted, presentationTime: CMTime(seconds: now, preferredTimescale: 1_000_000),
                                       forceKeyframe: forceKeyframe || lastKeyframe == -.infinity)
                    encoder.complete()
                    let result = lock.withLock {
                        defer { encoded = nil }
                        return encoded
                    }
                    let frame = try result?.get()
                    if frame?.isKeyframe == true { lastKeyframe = now }
                    return frame
                } catch H264EncoderError.frameDropped {
                    return nil
                } catch {
                    encoder?.invalidate()
                    encoder = nil
                    lastKeyframe = -.infinity
                    lock.withLock { encoded = nil }
                    logCodecFailure(CWL("编码"), error)
                    return nil
                }
            }
        }

        private func fittedImage(_ image: CVPixelBuffer, to size: InstrumentFrameSize) throws -> CVPixelBuffer {
            try canvas.fittedImage(image, width: size.width, height: size.height)
        }

        private func reportFrameSent(size: InstrumentFrameSize) {
            let now = ProcessInfo.processInfo.systemUptime
            if !sentPicture {
                sentPicture = true
                if isRelaying {
                    onLog("极核首帧已发送 · \(size) · H.264 直传 · 源目标 \(frameRate.rawValue) FPS · 码率由 CarPlay 决定")
                } else {
                    let actual = String(format: "%.1f", Double(bitrate) / 1_000_000)
                    onLog("极核首帧已发送 · \(size) · 兼容转码 · 目标 \(frameRate.rawValue) FPS · 码率 \(actual) Mbit/s")
                }
            }
            if let started = lastReply {
                counter &+= 1
                let duration = now - started
                if duration >= 5 {
                    let rate = Double(counter) / duration
                    // Jetsam 实测：2026-11-28 两次 TDSCarKit 都是 per-process-limit，
                    // 常驻约 426000 页（16 KB/页，约 6.6 GB）被杀，远超第二名微信
                    // 的 717 MB。按 2048×968 解码帧约 3 MB/帧算，25–60 FPS 下
                    // 每帧都留着就是约 80–180 MB/s 的增长，80 秒左右撞线。
                    // 每 5 秒跟 FPS 一起记一次 phys_footprint，下次日志能直接看到
                    // 内存是在前台涨、还是切后台/停画中画之后涨。
                    let footprint = Self.physFootprintMB()
                    let memory = footprint >= 0 ? String(format: " · 内存 %.0f MB", footprint) : ""
                    onLog(String(format: "极核实际发送 %.1f FPS，目标 %d FPS（%.1f 秒 / %u 帧）%@",
                                 rate, frameRate.rawValue, duration, counter, memory))
                    if footprint > 3000 {
                        onLog("内存已超 3000 MB，iOS 随时会以内存不足杀掉 App（上限约 6.6 GB），请先停掉投屏再重开，别等它闪退")
                    }
                    if isRelaying {
                        relayCondition.lock()
                        let inputs = relayInputFrames
                        let discarded = relayBuffer.discardedGroups
                        relayInputFrames = 0
                        relayCondition.unlock()
                        onLog(String(format: "极核直传输入 %.1f FPS，拉帧等待 %.1f ms/帧，写入 %.1f ms/帧，累计丢弃积压帧组 %d",
                            Double(inputs) / duration, relayPullTime * 1000 / Double(counter), relayWriteTime * 1000 / Double(counter), discarded))
                        relayPullTime = 0; relayWriteTime = 0
                    }
                    counter = 0
                    lastReply = now
                }
            } else {
                lastReply = now
                relayCondition.lock(); relayInputFrames = 0; relayCondition.unlock()
                relayPullTime = 0; relayWriteTime = 0
            }
            report("正在投屏 · \(size) · H.264 · 目标 \(frameRate.rawValue) FPS")
        }

        private func logCodecFailure(_ stage: String, _ error: Error) {
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastCodecFailure > 4 { onLog(CWL("极核{1}恢复：{2}", [String(describing: stage), String(describing: error.localizedDescription)])) }
            lastCodecFailure = now
        }

        private func report(_ message: String) {
            guard active, message != status else { return }
            status = message
            DispatchQueue.main.async { [weak self] in
                guard let self, self.active else { return }
                self.onState(message)
            }
        }

        /// Jetsam 看的就是这个数：当前进程的 phys_footprint（MB）。
        private static func physFootprintMB() -> Double {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
            let result = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
                }
            }
            guard result == KERN_SUCCESS else { return -1 }
            return Double(info.phys_footprint) / 1_000_000
        }

        private func fail(_ error: Error) {
            let message = CWL("极核输出失败：{1}", [String(describing: error.localizedDescription)])
            onLog(message)
            report(message)
            close()
        }

        func close() {
            lock.withLock { acceptingFrames = false }
            connection.close()
            decoder?.invalidate()
            decoder = nil
            encoder?.invalidate()
            encoder = nil
            latest = nil
            relayCondition.lock(); relayBuffer.reset(); relayCondition.broadcast(); relayCondition.unlock()
        }
    }
}
