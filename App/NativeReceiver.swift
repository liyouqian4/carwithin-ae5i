import Foundation
import Network
import CoreGraphics

/// All listener/session state is confined to queue. UI callbacks are always main-thread.
final class NativeReceiver {
    private let queue = DispatchQueue(label: "TDSCarKit.receiver")
    private var listener: NWListener?
    private var listenerPort: UInt16?
    /// 自连测试进行中：下一个回环连接是自己的探针，不当 CarPlay 控制连接。
    private var selfProbePending = false
    private var connections: [UUID: NWConnection] = [:]
    private var sessions: [UUID: SessionState] = [:]
    /// Access units handed to the main thread but not yet consumed. Over the limit, the local
    /// display skips to the next keyframe instead of dropping arbitrary (dependent) P-frames.
    private var localInFlight = 0
    private var localSkipping = false
    private let maximumLocalInFlight = 12
    private var localVideoEnabled = true

    func setLocalVideoEnabled(_ enabled: Bool) {
        queue.async { [weak self] in
            self?.localVideoEnabled = enabled
            if !enabled { self?.localSkipping = false }
        }
    }
    /// 进程 CPU 时间（秒）。原属已删除的 TailingOutput.swift 的 TailingPerformanceDiagnostics，
    /// 仅诊断日志用（DEBUG）。
    private static func cpuTime() -> Double {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
        return Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1_000_000
            + Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1_000_000
    }

    #if DEBUG
    private var diagnosticStarted = ProcessInfo.processInfo.systemUptime
    private var diagnosticCPU = Self.cpuTime()
    private var diagnosticFrames = 0, diagnosticBytes = 0
    private var diagnosticPreviousArrival: Double?
    private var diagnosticGap = 0.0, diagnosticWork = 0.0, diagnosticMainDelay = 0.0, diagnosticMainWork = 0.0
    private func recordPerformance(arrival: Double, bytes: Int, work: Double) {
        diagnosticFrames += 1; diagnosticBytes += bytes
        if let previous = diagnosticPreviousArrival { diagnosticGap = max(diagnosticGap, arrival - previous) }
        diagnosticPreviousArrival = arrival; diagnosticWork = max(diagnosticWork, work)
        let elapsed = arrival - diagnosticStarted
        guard elapsed >= 5 else { return }
        let cpu = Self.cpuTime()
        log(String(format: CWL("接收性能：输入 %.1f FPS / %.0f KiB/s，最大帧间隔 %.0f ms，转发最大 %.1f ms，本机队列 %d，主线程排队/处理最大 %.1f/%.1f ms，CPU %.0f%%（单核100%%），热状态 %d，低电量模式 %d"),
            Double(diagnosticFrames) / elapsed, Double(diagnosticBytes) / elapsed / 1024,
            diagnosticGap * 1000, diagnosticWork * 1000, localInFlight,
            diagnosticMainDelay * 1000, diagnosticMainWork * 1000,
            (cpu - diagnosticCPU) / elapsed * 100, ProcessInfo.processInfo.thermalState.rawValue,
            ProcessInfo.processInfo.isLowPowerModeEnabled ? 1 : 0))
        diagnosticStarted = arrival; diagnosticCPU = cpu; diagnosticFrames = 0; diagnosticBytes = 0
        diagnosticGap = 0; diagnosticWork = 0; diagnosticMainDelay = 0; diagnosticMainWork = 0
    }
    #endif
    // forceKeyFrame state: throttled sends, resent every second until a keyframe arrives.
    private var keyframeWantedSince: DispatchTime?
    private var keyframeLastSent: DispatchTime?
    private var keyframeAttempts = 0
    private var keyframeReason = ""
    private var touchSlots = TouchSlots(count: CarPlayInfo.touchContacts)
    private var displaySize: (width: Int, height: Int)?
    private var nightMode: Bool?
    private var generation = UUID()
    private var airPlayIdentity: AirPlayCredentials?
    private let zeeho = ZeehoOutput()
    /// 车把按键翻译器：仪表 PXC 发来的按键帧 → CarPlay HID（`press()`）。
    /// 固件 AE5_i 1.0.1 实测只发按下帧、无松开帧，翻译器按单帧触发（见 ZeehoKeyTranslator）。
    private lazy var keyTranslator = ZeehoKeyTranslator(
        onControl: { [weak self] control in self?.press(control) },
        log: { [weak self] in self?.log($0) })
    var onZeehoState: ((String) -> Void)?
    /// 退出投屏：主线程回调，ReceiverViewController 接上后走“软退出到空闲监听”。
    var onExitCastingRequested: (() -> Void)?
    /// 待命模式状态变化（主线程回调）：true = 已连接、等 SET；false = 已开始投屏或已退出待命。
    var onZeehoStandby: ((Bool) -> Void)?
    /// 待命模式下会话中途断开（仪表断开等）：调用方回到空闲状态并提示。
    var onZeehoStandbyFailure: ((String) -> Void)?
    /// 待命画面下按 BACK = 回家：主线程回调，ReceiverViewController 接上后进回家访问模式。
    var onGoHomeRequested: (() -> Void)?
    /// 回家访问状态变化（主线程回调）：true = 已连接、握手循环维持中；false = 已回投屏或已退出回家访问。
    var onZeehoHomeWait: ((Bool) -> Void)?
    /// 回家访问模式下会话断开（仪表约 11 秒掐断）：调用方无限重连握手，直到回投屏或看门狗停。
    var onZeehoHomeWaitFailure: ((String) -> Void)?
    /// 正常投屏中会话死了（非回家访问、非 `*` 停放）：界面层进空闲监听探针等仪表回来。
    var onZeehoOutputFailure: ((String) -> Void)?
    /// Main thread: the CarPlay car button was tapped (requestUI).
    var onCarUIRequested: (() -> Void)?
    var onLog: ((String) -> Void)?
    var onListening: ((UInt16) -> Void)?
    var onControlConnected: (() -> Void)?
    var onVideo: ((Data, VideoCodec) -> Void)?
    var onFailure: (() -> Void)?
    /// 停帧恢复：源画面无新帧且关键帧请求无效时，主线程回调请求重启会话（模拟回前台源重启）。
    var onStallRestartRequested: (() -> Void)?
    // 停帧检测（构建72，上游1.3.0停帧恢复适配）：转码输出会重复编码旧帧，
    // 输出FPS正常不代表源画面在更新，必须看源访问单元到达与内容变化。
    private var stallTimer: DispatchSourceTimer?
    private var lastSourceUnitAt: TimeInterval?
    private var lastContentChangeAt: TimeInterval?
    private var lastContentHash: UInt64 = 0
    private var stallStage = 0
    private var stallSince: TimeInterval = 0
    private var staticKeyframeRequests = 0
    private var lastStaticRequestAt: TimeInterval = 0

    /// BMS updates are serialized with output startup; CoreGraphics images are
    /// immutable and reused by the instrument encoder until the next update.
    func setBMSOverlay(_ image: CGImage?, configuration: ANTBMSCardConfiguration) {
        queue.async { [weak self] in
            guard let self else { return }
            self.zeeho.setBMSOverlay(image, configuration: configuration)
        }
    }

    func start(configuration: ReceiverConfiguration, identity: AccessoryIdentity, advertise: Bool = true) {
        let listening = onListening
        queue.async { [weak self] in
            guard let self else { return }
            self.stopOnQueue()
            self.startStallMonitor()
            self.displaySize = (configuration.width, configuration.height)
            if let target = configuration.zeehoAddress {
                let phone = configuration.tailingPhoneInfo ?? TailingPhoneInfo(package: Bundle.main.bundleIdentifier ?? "CarWithin",
                    versionCode: Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0") ?? 0,
                    model: "iPhone", systemVersion: ProcessInfo.processInfo.operatingSystemVersionString,
                    width: configuration.width, height: configuration.height, rotation: 1)
                self.zeeho.start(localAddress: configuration.address,
                    targetAddress: configuration.zeehoAutomaticAddress ? "" : target,
                    profile: configuration.zeehoProfile, frameRate: configuration.zeehoFrameRate,
                    bitrateOverride: configuration.zeehoBitrate.bitsPerSecond,
                    encodeProfile: configuration.zeehoEncodeProfile,
                    videoMode: configuration.zeehoVideoMode,
                    sourceSize: InstrumentFrameSize(width: configuration.width, height: configuration.height), phone: phone,
                    onState: { [weak self] in self?.onZeehoState?($0) },
                    onLog: { [weak self] in self?.log($0) },
                    requestKeyframe: { [weak self] in self?.requestKeyFrame(reason: CWL("极核解码恢复")) },
                    onKeyEvent: { [weak self] event in self?.handleKeyEvent(event) },
                    standbyMode: configuration.zeehoStandbyMode,
                    onStandby: { [weak self] waiting in
                        DispatchQueue.main.async { self?.onZeehoStandby?(waiting) }
                    },
                    onStandbyFailure: { [weak self] message in
                        DispatchQueue.main.async { self?.onZeehoStandbyFailure?(message) }
                    },
                    homeWaitMode: configuration.zeehoHomeWaitMode,
                    onHomeWait: { [weak self] waiting in
                        DispatchQueue.main.async { self?.onZeehoHomeWait?(waiting) }
                    },
                    onHomeWaitFailure: { [weak self] message in
                        DispatchQueue.main.async { self?.onZeehoHomeWaitFailure?(message) }
                    },
                    onOutputFailure: { [weak self] message in
                        DispatchQueue.main.async { self?.onZeehoOutputFailure?(message) }
                    })
            }
            do { self.airPlayIdentity = advertise ? try AirPlayCredentials() : nil }
            catch { self.fail(CWL("AirPlay 身份创建失败：{1}", [String(describing: error.localizedDescription)])); return }
            if configuration.audioEnabled {
                do {
                    for bits: UInt64 in [0x10000000, 0x20000000, 0x40000000] {
                        let format = try ReceiverAudioFormat(bits: bits)
                        _ = try NativeAudioDecoder(format: format)
                        _ = try NativeOpusEncoder(rate: format.sampleRate)
                    }
                    self.log(CWL("原生 Opus 语音编解码器可用（16/24/48 kHz）"))
                } catch { self.fail(CWL("无线音频编解码器不可用：{1}", [String(describing: error.localizedDescription)])); return }
            }
            self.log(CWL("请求 {1}×{2} @ {3} FPS，{4}；音频{5}", [String(describing: configuration.width), String(describing: configuration.height), String(describing: configuration.maxFPS), String(describing: configuration.videoCodec.displayName), String(describing: configuration.audioEnabled ? CWL("已启用（PCM/AAC/Opus）") : CWL("已关闭"))]))
            self.listen(configuration: configuration, identity: identity, port: configuration.port, onReady: listening)
        }
    }
    private func listen(configuration: ReceiverConfiguration, identity: AccessoryIdentity, port: UInt16?, onReady: ((UInt16) -> Void)?) {
        let generation = self.generation
        do {
            let candidate = try NWListener(using: .tcp, on: port.flatMap(NWEndpoint.Port.init(rawValue:)) ?? .any)
            if let airPlayIdentity {
                let features = CarPlayInfo.features(audio: configuration.audioEnabled)
                let txt: [String: String] = ["deviceid": configuration.deviceID,
                    "features": String(format: "0x%x,0x%x", UInt32(truncatingIfNeeded: features), UInt32(truncatingIfNeeded: features >> 32)),
                    "flags": "0x4", "model": "TDSCarKit1,1", "srcvers": "509.11", "protovers": "1.1",
                    "pi": airPlayIdentity.identifier, "pk": airPlayIdentity.signingKey.publicKey.rawRepresentation.map { String(format: "%02x", $0) }.joined()]
                candidate.service = NWListener.Service(name: configuration.name, type: "_airplay._tcp", txtRecord: NWTXTRecord(txt))
                candidate.serviceRegistrationUpdateHandler = { [weak self] change in self?.log(CWL("Bonjour 注册状态：{1}", [String(describing: change)])) }
            }
            listener = candidate
            candidate.stateUpdateHandler = { [weak self, weak candidate] state in
                guard let self, let candidate, self.generation == generation, self.listener === candidate else { return }
                switch state {
                case .ready:
                    guard let actualPort = candidate.port?.rawValue else { self.fail(CWL("监听器未获得端口")); return }
                    self.listenerPort = actualPort
                    self.log(CWL("原生 RTSP 监听器已在全接口端口 {1} 就绪（含 127.0.0.1 回环）", [String(describing: actualPort)]))
                    DispatchQueue.main.async { onReady?(actualPort) }
                case .failed(let error):
                    if port != nil, case .posix(.EADDRINUSE) = error {
                        self.log(CWL("端口 {1} 已被占用，正在申请可用端口", [String(describing: port!)]))
                        candidate.cancel(); self.listener = nil
                        self.listen(configuration: configuration, identity: identity, port: nil, onReady: onReady)
                    } else { self.fail(CWL("监听器失败：{1}", [String(describing: error.localizedDescription)])) }
                default: break
                }
            }
            candidate.newConnectionHandler = { [weak self, weak candidate] connection in
                guard let self, self.generation == generation, self.listener === candidate,
                      self.connections.count < 8 else { connection.cancel(); return }
                if self.selfProbePending, case .hostPort(let host, _) = connection.endpoint, "\(host)" == "127.0.0.1" {
                    self.selfProbePending = false
                    self.log(CWL("[诊断] RTSP 监听器已 accept 自连探针，监听器正常；7000 不来是 iOS 没拨号"))
                    connection.cancel()
                    return
                }
                let id = UUID(); self.connections[id] = connection
                let state = SessionState(credentials: self.airPlayIdentity)
                self.sessions[id] = state
                if case .hostPort(let host, _) = connection.endpoint { state.peerAddress = "\(host)" }
                connection.stateUpdateHandler = { [weak self, weak connection] update in
                    guard let self, let connection else { return }
                    switch update {
                    case .ready:
                        self.log(CWL("收到控制连接（来自 {1}）", [state.peerAddress.isEmpty ? "?" : state.peerAddress]))
                        DispatchQueue.main.async { [weak self] in self?.onControlConnected?() }
                        self.receive(connection, id: id, state: state, configuration: configuration, identity: identity)
                    case .failed, .cancelled:
                        state.media?.stop(); self.sessions.removeValue(forKey: id); self.connections.removeValue(forKey: id)
                    default: break
                    }
                }
                connection.start(queue: self.queue)
            }
            candidate.start(queue: queue)
        } catch let error as NWError {
            if port != nil, case .posix(.EADDRINUSE) = error {
                log(CWL("端口 {1} 已被占用，正在申请可用端口", [String(describing: port!)]))
                listen(configuration: configuration, identity: identity, port: nil, onReady: onReady)
            } else { fail(CWL("无法创建监听器：{1}", [String(describing: error.localizedDescription)])) }
        } catch { fail(CWL("无法创建监听器：{1}", [String(describing: error)])) }
    }
    /// 监听器自连测试：自己连一次 127.0.0.1:监听端口。成功说明监听器在
    /// accept，CarPlay 不连 7000 是 iOS 会话管理器没受理；失败先修监听器。
    func selfProbe() {
        queue.async { [weak self] in
            guard let self, let port = self.listenerPort,
                  let endpointPort = NWEndpoint.Port(rawValue: port) else {
                self?.log(CWL("[诊断] 自连测试跳过：监听端口未知"))
                return
            }
            self.selfProbePending = true
            let probe = NWConnection(host: "127.0.0.1", port: endpointPort, using: .tcp)
            probe.stateUpdateHandler = { [weak self, weak probe] state in
                switch state {
                case .ready:
                    self?.log(CWL("[诊断] 自连 127.0.0.1:{1} 成功", [String(describing: port)]))
                    probe?.cancel()
                case .failed(let error):
                    self?.selfProbePending = false
                    self?.log(CWL("[诊断] 自连 127.0.0.1:{1} 失败：{2}，监听器可能没在 accept", [String(describing: port), String(describing: error)]))
                default: break
                }
            }
            probe.start(queue: self.queue)
            self.queue.asyncAfter(deadline: .now() + 2) { [weak self, weak probe] in
                if self?.selfProbePending == true {
                    self?.selfProbePending = false
                    self?.log(CWL("[诊断] 自连测试 2 秒无结果"))
                }
                probe?.cancel()
            }
        }
    }
    private func fail(_ message: String) {
        log(message); stopOnQueue()
        DispatchQueue.main.async { [weak self] in self?.onFailure?() }
    }
    /// 车把按键入口：待命画面显示时，SET（0x10350 code 4208 按下）是“切回 live”的触发器，
    /// 被待命消费掉，不再转发成 CarPlay 的 SELECT；切回 live 后，后续 SET 恢复原有行为。
    /// 关键：待命画面推着视频、投屏进行中，按键才走 ECSDK 透传到这里；不推视频的
    /// 待命态收不到任何按键帧（主界面 SET 是仪表本地处理，见 AE5I.md）。
    /// `*` 软退出停放时同理：仪表在待命画面上按 SET（0x10350 4208 或 0x10490 切前台）
    /// 都是“重新进入”的触发器，先恢复投屏；切前台还会照常发 CarPlay 主页（作者 App 同款）。
    private func handleKeyEvent(_ event: ZeehoKeyEvent) {
        if zeeho.isStandbyWaiting,
           case .pxcButton(let code, let type) = event, code == 4208, type != 0 {
            log(CWL("待命模式：仪表按了 SET，开始投屏"))
            zeeho.beginCasting()
            return
        }
        if zeeho.isSoftParked,
           case .pxcButton(let code, let type) = event, code == 4208, type != 0 {
            log(CWL("[* 退出] 仪表按了 SET，重新开始投屏"))
            zeeho.beginCasting()
            return
        }
        if zeeho.isSoftParked, case .switchFront = event {
            log(CWL("[* 退出] 仪表按 SET（切回前台），重新开始投屏"))
            zeeho.beginCasting()
            // 不 return：继续走翻译器发 CarPlay 主页（作者 App 同款行为）。
        }
        // 待命画面下按 BACK = 回家：发 control 0 回原生主界面，进回家访问模式。
        // 投屏态 BACK 仍是 CarPlay 返回键（下面走翻译器），不动。
        // 0x10350 1044 与 0x20 0x0414 是同一按压的两路帧：两路都拦截，goHome() 内有锁，
        // 只执行一次；第二路到时直接返回 false，不重复发 control 0、不重复回调界面层。
        if zeeho.isStandbyWaiting || zeeho.isSoftParked {
            if case .pxcButton(let code, let type) = event, code == 1044, type != 0 {
                log(CWL("[回家] 待命画面下按 BACK，回原生主界面"))
                if zeeho.goHome() {
                    DispatchQueue.main.async { [weak self] in self?.onGoHomeRequested?() }
                }
                return
            }
            if case .systemKey(let value) = event, value == 0x0414 {
                log(CWL("[回家] 待命画面下按 BACK（0x20 通道），回原生主界面"))
                if zeeho.goHome() {
                    DispatchQueue.main.async { [weak self] in self?.onGoHomeRequested?() }
                }
                return
            }
        }
        // 待命画面显示时，上下键没有可翻的界面：记日志，不转发成 CarPlay 上下曲，
        // 免得在待命画面上按上下键时后台乱切歌。
        //（原作者版实测：会话活着时仪表什么键都送。）
        if zeeho.isStandbyWaiting || zeeho.isSoftParked,
           case .pxcButton(let code, let type) = event, code == 4176 || code == 4177 {
            if type != 0 { log(CWL("待命画面（等 SET）：忽略上下键，不切歌")) }
            return
        }
        keyTranslator.handle(event)
    }

    /// 待命模式：用户点“直接开始投屏”时调用。
    func beginCasting() { zeeho.beginCasting() }

    /// 只停仪表输出（PXC 会话）：发停止投屏通知、关 PXC，
    /// 不动本机 CarPlay 会话（NWListener + AirPlay 会话 + sameDevice 都留着）。
    /// 和 `stop()`（全停）不同：这里不碰 listener / sessions / generation。
    /// 注意：`*` 退出已改走软退出（parkZeehoOutput），这里是硬停输出，备用。
    func stopZeehoOutput() { queue.async { [weak self] in self?.zeeho.stop() } }

    /// `*` 软退出：切待命画面保活（不发停止投屏通知、不停视频循环），会话保持；
    /// 不动本机 CarPlay 会话（NWListener + AirPlay 会话 + sameDevice 都留着），
    /// 仪表显示待命画面，按 SET（0x10350 / 0x10490 切前台）可直接切回 live。
    /// 和 `stopZeehoOutput()`（硬停输出、关 PXC）不同：这里不关连接。
    func parkZeehoOutput() { queue.async { [weak self] in self?.zeeho.park() } }

    /// 是否正显示待命画面（`*` 软退出停放中，或开局待命等 SET）：供 `*` 重按忽略用；直接读会话状态，不经过队列。
    func isZeehoParked() -> Bool { zeeho.isSoftParked || zeeho.isStandbyWaiting }

    /// 是否正在投屏（视频在流），供省电看门狗用；直接读会话状态，不经过队列。
    func isActivelyCasting() -> Bool { zeeho.isCasting }

    func stop() { queue.async { [weak self] in self?.stopOnQueue() } }
    private var activeMedia: CarPlayMediaSession? { sessions.values.first(where: { $0.media != nil })?.media }
    /// All fingers currently held by `source` (normalized 0…1); an empty list releases them.
    func touches(source: String, _ points: [TouchPoint]) {
        queue.async { [weak self] in
            guard let self, let size = self.displaySize else { return }
            let report = self.touchSlots.update(source: source, points: points)
            guard !report.isEmpty else { return }
            let contacts = report.map { entry in
                CarPlayInfo.TouchContact(slot: entry.slot,
                    x: UInt16(clamping: Int((min(max(entry.x, 0), 1) * Double(max(size.width - 1, 0))).rounded())),
                    y: UInt16(clamping: Int((min(max(entry.y, 0), 1) * Double(max(size.height - 1, 0))).rounded())),
                    down: entry.down)
            }
            self.activeMedia?.touch(contacts)
        }
    }
    func press(_ control: CarPlayControl) {
        // 退出投屏：会话动作，不发给 CarPlay；不在 activeMedia 守卫后面——
        // 退出本身就是要停掉会话，媒体会话异常时也要能退。真正的状态切换
        //（软退出到空闲监听）由 ReceiverViewController 的 onExitCastingRequested 接手。
        if control == .exitCasting {
            log(CWL("收到 * 退出投屏"))
            DispatchQueue.main.async { [weak self] in self?.onExitCastingRequested?() }
            return
        }
        queue.async { [weak self] in
            guard let self, let media = self.activeMedia else { self?.log(CWL("CarPlay 尚未连接，无法发送「{1}」", [String(describing: control.title)])); return }
            let knobUp = CarPlayInfo.knobReport()
            switch control {
            case .home: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(home: true), release: knobUp)
            case .back: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(back: true), release: knobUp)
            case .select: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(select: true), release: knobUp)
            case .knobPrevious: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(wheel: -1), release: knobUp)
            case .knobNext: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(wheel: 1), release: knobUp)
            case .previous: media.pressHID(CarPlayInfo.HID.media, Data([CarPlayInfo.MediaKey.previous.rawValue]), release: Data([0]))
            case .playPause: media.pressHID(CarPlayInfo.HID.media, Data([CarPlayInfo.MediaKey.playPause.rawValue]), release: Data([0]))
            case .next: media.pressHID(CarPlayInfo.HID.media, Data([CarPlayInfo.MediaKey.next.rawValue]), release: Data([0]))
            case .siri: media.requestSiri()
            case .hookSwitch: media.pressHID(CarPlayInfo.HID.telephony, Data([CarPlayInfo.TelephonyKey.hookSwitch.rawValue]), release: Data([0]))
            case .exitCasting: break // 已在上方拦截，不会走到这里；补全 switch 穷举
            }
        }
    }
    /// Day/night appearance for CarPlay. Remembered across sessions and sent once the event channel is up.
    func setNightMode(_ night: Bool) {
        queue.async { [weak self] in
            guard let self, self.nightMode != night else { return }
            self.nightMode = night
            self.sessions.values.forEach { $0.media?.setNightMode(night) }
        }
    }
    /// Thread-safe entry for decoders (local display, browser viewers) that need a fresh keyframe.
    func requestKeyFrame(reason: String) {
        queue.async { [weak self] in self?.requestKeyFrameOnQueue(reason: reason) }
    }
    private func requestKeyFrameOnQueue(reason: String) {
        let now = DispatchTime.now()
        if keyframeWantedSince == nil { keyframeWantedSince = now; keyframeAttempts = 0; keyframeReason = reason }
        // 250 ms throttle: several viewers recovering together share one request.
        if let last = keyframeLastSent, now.uptimeNanoseconds - last.uptimeNanoseconds < 250_000_000 { return }
        sendKeyFrameRequest()
    }
    private func sendKeyFrameRequest() {
        guard keyframeWantedSince != nil else { return }
        guard let media = sessions.values.first(where: { $0.media?.hasEventChannel == true })?.media else { return }
        keyframeAttempts += 1
        keyframeLastSent = .now()
        guard media.requestKeyFrame() else { return }
        if keyframeAttempts == 1 { log(CWL("已请求关键帧（{1}）", [String(describing: keyframeReason)])) }
        guard keyframeAttempts < 8 else {
            log(CWL("iPhone 未响应关键帧请求（已重试 {1} 次），等待自然关键帧", [String(describing: keyframeAttempts)]))
            keyframeWantedSince = nil; return
        }
        let run = generation
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.generation == run, self.keyframeWantedSince != nil else { return }
            self.sendKeyFrameRequest()
        }
    }
    private func keyframeArrived() {
        guard let since = keyframeWantedSince else { return }
        keyframeWantedSince = nil
        let ms = (DispatchTime.now().uptimeNanoseconds - since.uptimeNanoseconds) / 1_000_000
        log(CWL("关键帧已到达（{1} ms，{2} 次请求）", [String(describing: ms), String(describing: keyframeAttempts)]))
    }
    private static func containsRandomAccess(_ accessUnit: Data, codec: VideoCodec) -> Bool {
        (try? AnnexB.units(in: accessUnit))?.contains { codec.isRandomAccess($0) } ?? false
    }
    func discardZeehoRenderCaches() {
        queue.async { [weak self] in self?.zeeho.discardRenderCaches() }
    }
    private static func contentHash(_ data: Data) -> UInt64 {
        var hash: UInt64 = 1469598103934665603
        func mix(_ byte: UInt8) { hash ^= UInt64(byte); hash &*= 1099511628211 }
        mix(UInt8(truncatingIfNeeded: data.count)); mix(UInt8(truncatingIfNeeded: data.count >> 8))
        let n = data.count
        for range in [0..<min(n,256), max(0,n/2-128)..<min(n,n/2+128), max(0,n-256)..<n] {
            for i in range { mix(data[data.startIndex + i]) }
        }
        return hash
    }
    private func recordSourceUnit(_ data: Data) {
        let now = ProcessInfo.processInfo.systemUptime
        lastSourceUnitAt = now
        let hash = Self.contentHash(data)
        if hash != lastContentHash {
            lastContentHash = hash
            lastContentChangeAt = now
            staticKeyframeRequests = 0
        }
        if stallStage > 0 {
            log(CWL("[停帧] 源画面已恢复更新"))
            stallStage = 0
        }
    }
    private func startStallMonitor() {
        stallTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(200))
        timer.setEventHandler { [weak self] in self?.checkSourceStall() }
        stallTimer = timer
        timer.resume()
    }
    private func checkSourceStall() {
        guard zeeho.isCasting, let lastUnit = lastSourceUnitAt else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastUnit >= 5 {
            // 后台/锁屏时iOS停更CarPlay源：无访问单元到达是确定停帧（静态画面也会持续来帧）。
            if stallStage == 0 {
                stallStage = 1; stallSince = now
                log(CWL("[停帧] 源画面已 {1} 秒无新帧，请求关键帧恢复", [String(Int(now - lastUnit))]))
                requestKeyFrameOnQueue(reason: CWL("停帧恢复"))
            } else if stallStage == 1, now - stallSince >= 3 {
                stallStage = 2
                log(CWL("[停帧] 关键帧请求后仍无新帧，重启会话模拟回前台恢复"))
                DispatchQueue.main.async { [weak self] in self?.onStallRestartRequested?() }
            }
            return
        }
        // 帧在来但内容不变：可能是静态地图，只限次要关键帧，绝不重启（防误触发）。
        if let changed = lastContentChangeAt, now - changed >= 30,
           staticKeyframeRequests < 3, now - lastStaticRequestAt >= 30 {
            staticKeyframeRequests += 1; lastStaticRequestAt = now
            log(CWL("[停帧] 源画面内容 {1} 秒未变（静态画面不重启），请求关键帧确认 {2}/3",
                    [String(Int(now - changed)), String(staticKeyframeRequests)]))
            requestKeyFrameOnQueue(reason: CWL("停帧确认"))
        }
    }
    private func stopOnQueue() {
        stallTimer?.cancel(); stallTimer = nil
        lastSourceUnitAt = nil; lastContentChangeAt = nil; stallStage = 0; staticKeyframeRequests = 0
        generation = UUID(); listener?.cancel(); listener = nil
        zeeho.stop()
        #if DEBUG
        diagnosticStarted = ProcessInfo.processInfo.systemUptime
        diagnosticCPU = Self.cpuTime()
        diagnosticFrames = 0; diagnosticBytes = 0; diagnosticPreviousArrival = nil
        diagnosticGap = 0; diagnosticWork = 0; diagnosticMainDelay = 0; diagnosticMainWork = 0
        #endif
        localSkipping = false; keyframeWantedSince = nil; keyframeLastSent = nil; keyframeAttempts = 0
        touchSlots.reset()
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
        sessions.values.forEach { $0.media?.stop() }; sessions.removeAll()
    }
    private final class SessionState {
        var parser = RTSPParser()
        var authenticated = false
        var setup: PairSetup?
        var verify: PairVerify?
        var cipher: ControlCipher?
        var media: CarPlayMediaSession?
        var peerAddress = ""
        init(credentials: AirPlayCredentials?) {
            if let credentials {
                setup = PairSetup(identifier: credentials.identifier, signingKey: credentials.signingKey) {
                    try credentials.saveController($0, key: $1)
                }
                verify = PairVerify(identifier: credentials.identifier, signingKey: credentials.signingKey) {
                    try? credentials.controller($0)
                }
            }
        }
    }
    private func receive(_ connection: NWConnection, id: UUID, state: SessionState,
                         configuration: ReceiverConfiguration, identity: AccessoryIdentity) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 32768) { [weak self] data, _, complete, error in
            guard let self, self.connections[id] != nil else { return }
            do {
                if let data, !data.isEmpty {
                    var input = data
                    while true {
                        let plaintext = try state.cipher?.receive(input) ?? input
                        guard let request = try state.parser.append(plaintext, maximumRequests: 1).first else { break }
                        self.log(CWL("{1} {2} [{3} 字节]", [String(describing: request.method), String(describing: request.target.prefix(100)), String(describing: request.body.count)]))
                        let response = try self.respond(request, state: state, configuration: configuration, identity: identity)
                        let encoded = response.encoded(for: request)
                        let wire = try state.cipher?.encrypt(encoded) ?? encoded
                        connection.send(content: wire, completion: .contentProcessed { [weak self] error in
                            if let error { self?.log(CWL("控制通道写入失败：{1}", [String(describing: error.localizedDescription)])); connection.cancel() }
                        })
                        input = Data()
                        if state.cipher == nil, let keys = state.verify?.keys {
                            // M4 is plaintext. Only subsequent bytes use the negotiated record keys.
                            state.cipher = ControlCipher(readKey: keys.read, writeKey: keys.write)
                            input = state.parser.takeBufferedData()
                            self.log(CWL("Pair-Verify 已通过，已启用加密控制"))
                        }
                    }
                }
                if complete || error != nil { connection.cancel(); self.connections.removeValue(forKey: id) }
                else { self.receive(connection, id: id, state: state, configuration: configuration, identity: identity) }
            } catch {
                self.log(CWL("控制连接被拒绝：{1}", [String(describing: error)])); connection.cancel(); self.connections.removeValue(forKey: id)
            }
        }
    }
    private func respond(_ request: RTSPRequest, state: SessionState, configuration: ReceiverConfiguration,
                         identity: AccessoryIdentity) throws -> RTSPResponse {
        switch (request.method, request.target.components(separatedBy: "?")[0]) {
        case ("OPTIONS", _): return RTSPResponse()
        case ("SETUP", _):
            guard state.cipher != nil, state.authenticated, let secret = state.verify?.mediaSecret else {
                throw ProtocolError.malformed(CWL("在配件会话通过验证前收到 SETUP"))
            }
            if state.media == nil {
                let media = CarPlayMediaSession(queue: queue, secret: secret, peerAddress: state.peerAddress,
                                                audioEnabled: configuration.audioEnabled, hevc: configuration.videoCodec == .h265)
                media.onLog = { [weak self] in self?.log($0) }
                if let nightMode { media.setNightMode(nightMode) }
                media.onVideo = { [weak self] data, codec in
                    guard let self else { return }
                    #if DEBUG
                    let diagnosticArrival = ProcessInfo.processInfo.systemUptime
                    defer { self.recordPerformance(arrival: diagnosticArrival, bytes: data.count,
                        work: ProcessInfo.processInfo.systemUptime - diagnosticArrival) }
                    #endif
                    self.recordSourceUnit(data)
                    let keyframe = Self.containsRandomAccess(data, codec: codec)
                    if keyframe { self.keyframeArrived() }
                    if configuration.zeehoAddress != nil {
                        self.zeeho.append(data, codec: codec, keyframe: keyframe)
                    }
                    guard self.localVideoEnabled else { return }
                    if self.localSkipping {
                        guard keyframe, self.localInFlight < self.maximumLocalInFlight / 2 else { return }
                        self.localSkipping = false
                    } else if self.localInFlight >= self.maximumLocalInFlight, !keyframe {
                        self.localSkipping = true
                        self.requestKeyFrameOnQueue(reason: CWL("本机显示积压"))
                        return
                    }
                    self.localInFlight += 1
                    DispatchQueue.main.async { [weak self] in
                        #if DEBUG
                        let mainStarted = ProcessInfo.processInfo.systemUptime
                        #endif
                        self?.onVideo?(data, codec)
                        #if DEBUG
                        let mainElapsed = ProcessInfo.processInfo.systemUptime - mainStarted
                        #endif
                        self?.queue.async { [weak self] in
                            if let self {
                                self.localInFlight = max(0, self.localInFlight - 1)
                                #if DEBUG
                                self.diagnosticMainDelay = max(self.diagnosticMainDelay, mainStarted - diagnosticArrival)
                                self.diagnosticMainWork = max(self.diagnosticMainWork, mainElapsed)
                                #endif
                            }
                        }
                    }
                }
                state.media = media
            }
            return RTSPResponse(body: try state.media!.setup(request.body), contentType: "application/x-apple-binary-plist")
        case ("RECORD", _):
            guard state.media != nil else { throw ProtocolError.malformed(CWL("在 SETUP 前收到 RECORD")) }
            log(CWL("已接受 CarPlay RECORD，正在等待视频"))
            return RTSPResponse()
        case ("POST", "/pair-setup"):
            guard state.cipher == nil, let setup = state.setup else { throw ProtocolError.malformed(CWL("pair-setup 不可用")) }
            let fields = try TLV8.decode(request.body)
            log(CWL("Pair-Setup 状态 {1}，方法 {2}", [String(describing: fields[6]?.first ?? 0), String(describing: fields[0]?.first.map(String.init) ?? CWL("缺失"))]))
            let body = try setup.handle(request.body)
            if setup.complete { log(CWL("Pair-Setup 已完成，已保存通过验证的控制端")) }
            return RTSPResponse(body: body, contentType: "application/pairing+tlv8")
        case ("POST", "/pair-verify"):
            guard state.cipher == nil, let verify = state.verify else { throw ProtocolError.malformed(CWL("pair-verify 不可用")) }
            return RTSPResponse(body: try verify.handle(request.body), contentType: "application/pairing+tlv8")
        case ("GET", "/info"), ("POST", "/info"):
            let info = CarPlayInfo.build(configuration)
            return RTSPResponse(body: try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0),
                                contentType: "application/x-apple-binary-plist")
        case ("POST", "/auth-setup"):
            let body = try MFiSAP.respond(to: request.body, identity: identity)
            state.authenticated = true
            log(CWL("已生成 MFiSAP 响应，正在等待 iPhone 接受"))
            return RTSPResponse(body: body)
        case ("POST", "/feedback"):
            if let feedback = try state.media?.feedback() {
                return RTSPResponse(body: feedback, contentType: "application/x-apple-binary-plist")
            }
            return RTSPResponse()
        case ("POST", "/command"):
            guard state.cipher != nil else { throw ProtocolError.malformed(CWL("验证完成前收到 command")) }
            if let command = try PropertyListSerialization.propertyList(from: request.body, format: nil) as? [String: Any] {
                let type = command["type"] as? String ?? CWL("未知")
                log(CWL("CarPlay 命令：{1}；字段：{2}", [String(describing: type), String(describing: command.keys.sorted().joined(separator: ", "))]))
                if type == "requestUI" {
                    let url = (command["params"] as? [String: Any])?["url"] as? String
                    // "videoplayback:" is the parked-video player, which CarWithin does not offer.
                    if url == nil || url?.hasPrefix("videoplayback") == false {
                        DispatchQueue.main.async { [weak self] in self?.onCarUIRequested?() }
                    }
                }
                if type == "modesChanged", let params = command["params"] as? [String: Any] {
                    for resource in params["resources"] as? [[String: Any]] ?? [] {
                        let fields = ["resourceID", "entity", "permanentEntity"].compactMap { key -> String? in
                            guard let value = resource[key] as? NSNumber else { return nil }
                            return "\(key)=\(value)"
                        }
                        log(CWL("CarPlay 资源：{1}", [String(describing: fields.joined(separator: ", "))]))
                    }
                }

            }
            return RTSPResponse()
        case ("TEARDOWN", _):
            // Log only protocol structure, never arbitrary values or credentials.
            if let values = try? PropertyListSerialization.propertyList(from: request.body, format: nil) as? [String: Any] {
                let types = (values["streams"] as? [[String: Any]])?.compactMap { ($0["type"] as? NSNumber)?.intValue }
                log("CarPlay TEARDOWN details: keys=\(values.keys.sorted().joined(separator: ",")); streams=\(types.map { String(describing: $0) } ?? "absent (entire media session)")")
            } else {
                log("CarPlay TEARDOWN details: no property-list dictionary; bytes=\(request.body.count)")
            }
            if try state.media?.teardown(request.body) == true {
                state.media = nil
                log("CarPlay TEARDOWN: all media stopped; control connection may remain open")
            }
            return RTSPResponse()
        default:
            log(CWL("尚未实现：{1} {2}；未占用会话", [String(describing: request.method), String(describing: request.target.prefix(80))]))
            return RTSPResponse(status: 501, reason: "Not Implemented")
        }
    }
    private func log(_ message: String) { DispatchQueue.main.async { [weak self] in self?.onLog?(message) } }
}
