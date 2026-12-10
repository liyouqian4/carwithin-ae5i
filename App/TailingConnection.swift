// Adapted from xmz28/ninebot_pro: NinebotPro/Networking/TailingConnection.swift
import Foundation

struct TailingPhoneInfo {
    let package: String
    let versionCode: Int
    let model: String
    let systemVersion: String
    let width: Int
    let height: Int
    let rotation: Int

    func display(mode: Int) -> [String: Any] {
        ["displayRotation": mode == 2 ? 0 : rotation,
         "width": mode == 2 ? min(width, height) : width,
         "height": mode == 2 ? max(width, height) : height,
         "enableAccessibility": false, "enableAOAHid": false, "mode": mode]
    }
}

struct TailingPorts {
    let control: UInt16
    let auxiliary: UInt16
    let video: UInt16
    let announcement: UInt16
    static let ios = TailingPorts(control: 10922, auxiliary: 10711, video: 10710, announcement: 10930)
}

/// 台铃 JPEG 和极核 H.264 共用的 PXC 投屏会话。
final class TailingConnection: @unchecked Sendable {
    private let localIP: String
    private var targetIP: String
    private let profile: TailingDisplayProfile
    private let phone: TailingPhoneInfo
    private let ports: TailingPorts
    private let identityProvider: () throws -> TailingIdentity
    private let log: (String) -> Void
    /// 车把按键事件出口：仪表 PXC 发来的按键帧经翻译器处理后从这里出去。
    /// 调用方（ZeehoOutput.Session）把它接到 NativeReceiver 的按键翻译器。
    /// nil = 只记日志、不转发（默认）。
    private let onKeyEvent: ((ZeehoKeyEvent) -> Void)?
    /// 媒体启动（0x70）到达回调：每次仪表发 0x70 都带上当前 uptime。
    /// 调用方（ZeehoOutput.Session）只在回家访问循环里用它——0x70 在握手时也会来一次，
    /// 调用方按时间过滤，只认循环开始后的“重复 0x70”。nil = 不通知（默认）。
    /// 注意是 var 不是 let：回调闭包捕获调用方的 Session，而 Session 在 init 完成前
    /// 不能被捕获（构建 40 因此编译失败），所以 Session 先传 nil 构造，再在赋值后挂回调。
    var onMediaStart: ((Double) -> Void)?
    private let condition = NSCondition()
    private var resources: [TailingSocket] = []
    private var timers: [DispatchSourceTimer] = []
    private var closed = false
    private var closeComplete = false
    private var failure: Error?
    private var identity: TailingIdentity?
    private var huid: String?
    private var signedHUID: Data?
    private var video: TailingSocket?
    private var reverseControl: TailingSocket?
    private var sentH264Prefix = false
    private var mediaStarted = false
    private var mediaSize: InstrumentFrameSize?
    /// 待命模式：握手时先不发 0x20590 control 1（开始投屏通知），只连上。
    /// 构建 37 实测（日志 3c04b213）已证实：不发 control 1 也一样约 11 秒被仪表掐会话，
    /// 超时与 control 1 无关。待命的真正问题是触发信号错了——主界面 SET 是仪表本地
    /// 处理（clickEnter 直接启动投屏活动），根本不会发 0x10350 按键帧给手机。
    /// 结论（构建 39）：待命画面保活——进入待命画面即补发 control 1 并按 5 FPS 推
    /// 静态待命画面（见 ZeehoOutput.ensureMirrorStarted / pumpStandbyCard），
    /// 投屏进行中按键才走 ECSDK 透传，SET 到时直接切回 live。
    private let deferMirrorStart: Bool
    /// 是否已发过 0x20590 control 1。`stopMirror` 只在发过时才发 control 0；
    /// 待命 defer 时还没发过，`stopMirror` 直接返回，不发无意义的 control 0。
    private var mirrorControlSent = false
    private var isZeeho: Bool { profile.isZeeho }
    private var dashboard: String { profile.isZeeho ? CWL("极核") : CWL("台铃") }

    init(localIP: String, targetIP: String, profile: TailingDisplayProfile, phone: TailingPhoneInfo,
         ports: TailingPorts = .ios, identityProvider: @escaping () throws -> TailingIdentity = TailingIdentity.load,
         onKeyEvent: ((ZeehoKeyEvent) -> Void)? = nil,
         deferMirrorStart: Bool = false,
         onMediaStart: ((Double) -> Void)? = nil,
         log: @escaping (String) -> Void) {
        self.localIP = localIP; self.targetIP = targetIP; self.profile = profile; self.phone = phone
        self.ports = ports; self.identityProvider = identityProvider; self.log = log
        self.onKeyEvent = onKeyEvent
        self.deferMirrorStart = deferMirrorStart
        self.onMediaStart = onMediaStart
    }

    @discardableResult
    func start() throws -> InstrumentFrameSize {
        let loaded = try identityProvider()
        condition.lock(); identity = loaded; condition.unlock()
        var discoveredSocket: TailingSocket?
        if targetIP.isEmpty && isZeeho {
            log("极核正在自动查找仪表 IP，本机 Wi-Fi 地址 \(localIP)")
            // 先直连最可能的仪表地址（跟作者 App 一样直连 192.168.0.1，3 秒超时），
            // 扫码刚绑完仪表可能还没完全就绪，子网扫描 0.4 秒容易错过；直连不上再全网段扫描。
            if let direct = try? TailingDiscovery.connectDirect(localIP: localIP, port: ports.announcement,
                track: { [self] in try tracked($0) }, check: { [self] in try checkHealth() }) {
                targetIP = direct.address
                discoveredSocket = direct.socket
                log("极核直连仪表 \(targetIP)，正在验证 PXC 投屏请求")
            } else {
                let discovered = try TailingDiscovery.connect(localIP: localIP, port: ports.announcement,
                    track: { [self] in try tracked($0) }, check: { [self] in try checkHealth() })
                targetIP = discovered.address
                discoveredSocket = discovered.socket
                log("极核发现仪表候选地址 \(targetIP)，正在验证 PXC 投屏请求")
            }
        }
        try checkHealth()
        // 先全部监听，再请求仪表反向连接；不使用所有网卡的通配地址。
        var listeners: [(UInt16, TailingSocket)] = []
        for port in [ports.control, ports.auxiliary, ports.video] {
            let server = try tracked(TailingSocket.create())
            try server.listen(localIP: localIP, port: port)
            listeners.append((port, server))
        }
        for (port, server) in listeners {
            DispatchQueue.global(qos: .userInitiated).async { [self] in accept(server, port: port) }
        }
        log("\(dashboard) TCP 已监听 \(localIP):\(ports.control)/\(ports.auxiliary)/\(ports.video)，正在协商")
        let announcement: TailingSocket
        if let discoveredSocket { announcement = discoveredSocket }
        else {
            announcement = try tracked(TailingSocket.create())
            try announcement.connect(localIP: localIP, remoteIP: targetIP, port: ports.announcement)
        }
        defer { announcement.close() }
        try announcement.write(TailingProtocol.control(0x70000010, payload: TailingProtocol.json([
            "phoneType": "iOS", "packageName": phone.package
        ])))
        let reply = try TailingProtocol.readControl { try announcement.readExactly($0, timeout: 3) }
        guard reply.command == 0x70000011,
              try TailingProtocol.object(reply.payload)["status"] as? Bool == true else {
            throw TailingError.protocolFailure(CWL("仪表未接受 iOS 投屏请求"))
        }
        let deadline = Date().addingTimeInterval(20)
        condition.lock()
        defer { condition.unlock() }
        while !closed && failure == nil && (signedHUID == nil || video == nil || !mediaStarted || (isZeeho && reverseControl == nil)) {
            if !condition.wait(until: deadline) { throw TailingError.timeout(CWL("媒体会话未就绪，请退出官方投屏并重新开启仪表投屏")) }
        }
        try checkLocked()
        guard let mediaSize else { throw TailingError.protocolFailure("仪表启动了视频但未协商画面尺寸") }
        if isZeeho {
            UserDefaults.standard.set(targetIP, forKey: TailingDiscovery.savedAddressKey)
            log("极核仪表连接地址 \(targetIP)，PXC 握手及媒体协商通过")
        }
        log("\(dashboard) 媒体协商完成，等待仪表逐帧请求")
        return mediaSize
    }

    @discardableResult
    func sendJPEG(_ jpeg: Data) throws -> (pullWait: TimeInterval, writeTime: TimeInterval) {
        let (socket, pullWait) = try readFrameRequest()
        let packet = try TailingProtocol.jpeg(jpeg)
        let writeStarted = ProcessInfo.processInfo.systemUptime
        do {
            try socket.write(packet)
        } catch {
            throw terminalError(or: TailingError.channel(CWL("发送 JPEG"), error))
        }
        return (pullWait, ProcessInfo.processInfo.systemUptime - writeStarted)
    }

    func waitForH264Request() throws {
        _ = try readFrameRequest()
    }

    /// 诊断用：视频通道是否有待读数据（不消费）。供待命循环判断仪表是否在拉帧，
    /// 只记日志用。视频 socket 未建立时返回 false，不抛错。
    func videoChannelHasData() -> Bool {
        condition.lock()
        let socket = video
        condition.unlock()
        guard let socket else { return false }
        return socket.readable(timeout: 0)
    }

    // 视频请求与发送由同一个会话任务顺序执行。
    func sendH264(_ accessUnit: Data) throws {
        let socket = try videoSocket()
        let packet = try TailingProtocol.h264(accessUnit, includePrefix: !sentH264Prefix)
        do {
            try socket.write(packet)
            sentH264Prefix = true
        } catch {
            throw terminalError(or: TailingError.channel(CWL("发送 H.264"), error))
        }
    }

    private func videoSocket() throws -> TailingSocket {
        condition.lock()
        defer { condition.unlock() }
        try checkLocked()
        guard let video else { throw TailingError.closed }
        return video
    }

    private func readFrameRequest() throws -> (TailingSocket, TimeInterval) {
        let socket = try videoSocket()
        let pullStarted = ProcessInfo.processInfo.systemUptime
        let request: TailingProtocol.Auxiliary
        do {
            request = try TailingProtocol.readAuxiliary { try socket.readExactly($0, timeout: 5) }
        } catch {
            throw terminalError(or: TailingError.channel(CWL("等待视频拉帧请求"), error))
        }
        let pullWait = ProcessInfo.processInfo.systemUptime - pullStarted
        guard request.command == 0x72, request.payload.isEmpty else {
            throw TailingError.protocolFailure(String(format: CWL("视频通道收到 0x%04x（%d 字节），预期空载荷 0x72"),
                                                     Int(request.command), request.payload.count))
        }
        return (socket, pullWait)
    }

    // MARK: - 轻量探测（`*` 退出后的空闲监听用）

    /// 裸连仪表 10930（不发任何数据）：只看监听端口在不在。无协议副作用，
    /// 适合每 2 秒轮询一次。返回 true = 端口能连上。
    static func probeAnnouncementPort(localIP: String, targetIP: String) -> Bool {
        do {
            let socket = try TailingSocket.create()
            defer { socket.close() }
            try socket.connect(localIP: localIP, remoteIP: targetIP, port: TailingPorts.ios.announcement, timeout: 0.5)
            return true
        } catch {
            return false
        }
    }

    /// 完整握手探测：连 10930，发 0x70000010，看 0x70000011 的 status 是否 true。
    /// 只握手不建会话。返回 true 只代表仪表接受投屏请求，不代表用户按了 SET——
    /// 调用方还要用静默期 + “消失重现”规则过滤。
    /// [未确认] 仪表退出投屏后 10930 是否还接受请求、status 是否变化；
    /// 若一直接受，探测看不到“重新就绪”，重连只能靠手动点启动（见 AE5I.md）。
    static func probeAnnouncement(localIP: String, targetIP: String) -> Bool {
        do {
            let socket = try TailingSocket.create()
            defer { socket.close() }
            try socket.connect(localIP: localIP, remoteIP: targetIP, port: TailingPorts.ios.announcement, timeout: 1.0)
            try socket.write(TailingProtocol.control(0x70000010, payload: TailingProtocol.json([
                "phoneType": "iOS", "packageName": Bundle.main.bundleIdentifier ?? "CarWithin"
            ])), timeout: 1.0)
            let reply = try TailingProtocol.readControl { try socket.readExactly($0, timeout: 2) }
            guard reply.command == 0x70000011,
                  let payload = try? TailingProtocol.object(reply.payload),
                  payload["status"] as? Bool == true else { return false }
            return true
        } catch {
            return false
        }
    }

    func checkHealth() throws {
        condition.lock()
        defer { condition.unlock() }
        try checkLocked()
    }

    private func terminalError(or fallback: Error) -> Error {
        do { try checkHealth() } catch { return error }
        return fallback
    }

    func close() {
        condition.lock()
        if closed {
            while !closeComplete { condition.wait() }
            condition.unlock()
            return
        }
        closed = true
        let sockets = resources
        let pendingTimers = timers
        let reverse = failure == nil ? reverseControl : nil
        resources.removeAll(); timers.removeAll()
        condition.broadcast()
        condition.unlock()
        pendingTimers.forEach { $0.cancel() }
        if let reverse {
            do {
                try sendMirrorControl(reverse, start: false, identifier: UInt32.max, timeout: 0.25)
                log(CWL("极核已发送停止投屏通知"))
            } catch {
                log(CWL("极核停止通知发送失败：{1}", [String(describing: error.localizedDescription)]))
            }
        }
        sockets.forEach { $0.close() }
        condition.lock()
        closeComplete = true
        condition.broadcast()
        condition.unlock()
    }

    private func tracked(_ socket: TailingSocket) throws -> TailingSocket {
        condition.lock()
        defer { condition.unlock() }
        if closed { socket.close(); throw TailingError.closed }
        resources.append(socket)
        return socket
    }

    /// 输入诊断：按字节打印仪表发来的输入帧，用来确认按键/触摸的真实格式。
    private func logInput(_ name: String, _ payload: Data) {
        let head = payload.prefix(48).map { String(format: "%02x", $0) }.joined(separator: " ")
        log("[输入诊断] \(name) \(payload.count) 字节: \(head)\(payload.count > 48 ? " …" : "")")
    }

    private func accept(_ server: TailingSocket, port: UInt16) {
        do {
            while true {
                let socket = try tracked(server.accept(remoteIP: targetIP))
                if isZeeho { log(CWL("极核 TCP{1} 已回连", [String(describing: port)])) }
                if port == ports.video {
                    condition.lock()
                    if video == nil && !closed { video = socket; condition.broadcast() }
                    else { socket.close() }
                    condition.unlock()
                } else {
                    DispatchQueue.global(qos: .userInitiated).async { [self] in
                        do {
                            if port == ports.auxiliary { try auxiliary(socket) }
                            else { try control(socket) }
                        } catch {
                            let channel = port == ports.auxiliary ? CWL("媒体控制 TCP{1}", [String(describing: port)]) : CWL("会话控制 TCP{1}", [String(describing: port)])
                            fail(TailingError.channel(channel, error))
                        }
                    }
                }
            }
        } catch { fail(error) }
    }

    private func control(_ socket: TailingSocket) throws {
        var reverseStarted = false
        var reportedUnsupported = false
        while true {
            // 连接在两条完整消息之间可以静默，收到半条消息后仍限制读取时间。
            var readingHeader = true
            let request = try TailingProtocol.readControl { count in
                defer { readingHeader = false }
                return try socket.readExactly(count, waitForFirstByte: readingHeader)
            }
            var payload = Data()
            // 诊断版（构建 38）：逐条记下控制通道的每条来信（跳过心跳回声 0x70000001，
            // 它每 2 秒一次、与诊断无关）。按 SET 那一刻线上传来什么，全凭这行判断。
            if request.command != 0x70000001 {
                log(String(format: "[诊断] 控制通道 0x%08x %d 字节", request.command, request.payload.count))
            }
            switch request.command {
            case 0x10000, 0x20000, 0x10740, 0x10040, 0x70000000:
                break
            case 0x10690 where isZeeho, 0x10780 where isZeeho:
                // 极核上报 FTP 速率和运行日志，投屏会话只确认收到。
                break
            case 0x103e0 where isZeeho:
                // 0x103e1 是收件确认。序列号校验结果使用独立命令。
                log(CWL("极核收到序列号校验请求，等待仪表继续媒体协商"))
            case 0x10010:
                let object = try TailingProtocol.object(request.payload)
                guard let name = object["HUName"] as? String, !name.isEmpty, name.utf8.count <= 128,
                      let huid = object["HUID"] as? String, !huid.isEmpty else {
                    throw TailingError.protocolFailure(CWL("仪表设备资料不完整"))
                }
                if isZeeho && name == "TL-DASH-V2" {
                    throw TailingError.protocolFailure(CWL("目标报告台铃 TL-DASH-V2，请检查仪表配置"))
                }
                if !isZeeho && name != "TL-DASH-V2" {
                    throw TailingError.protocolFailure(CWL("目标能力不是已支持的 TL-DASH-V2"))
                }
                condition.lock(); let identity = self.identity; condition.unlock()
                guard let identity else { throw TailingError.closed }
                let signature = try identity.sign(huid)
                payload = try TailingProtocol.json([
                    "pxcVersion": "1.0.2", "phoneUUID": identity.phoneID,
                    "phoneBrand": "iPhone", "phoneModel": phone.model,
                    "phoneOsVersion": phone.systemVersion, "phoneOs": "iOS",
                    "package": phone.package, "versionCode": phone.versionCode, "token": 0,
                    "pubkey": try identity.publicKey().base64EncodedString(),
                    "encryptedHUID": signature.base64EncodedString(), "bluetoothName": "",
                    "supportH264IFrame": isZeeho, "supportFunction": 128, "mirrorRequestReconnect": true
                ])
                try replyControl(socket, request, payload: payload)
                condition.lock()
                self.huid = huid; signedHUID = signature; condition.broadcast()
                condition.unlock()
                log(CWL("仪表报告 HUName={1}，已回应本机 RSA2048 身份", [String(describing: name.debugDescription)]))
                continue
            case 0x10450:
                let time = Int64(Date().timeIntervalSince1970 * 1_000)
                payload = try TailingProtocol.json([
                    "time": time, "currentTime": time + Int64(TimeZone.current.secondsFromGMT()) * 1_000,
                    "currentTimeZone": TimeZone.current.identifier
                ])
            case 0x80000010:
                // 与安卓修正一致：这是“不支持”回应，不是请求。可选状态不被支持时，
                // 仍等待身份、媒体配置与启动三个必要条件，不触发额外状态发送。
                if !reportedUnsupported {
                    reportedUnsupported = true
                    log(CWL("仪表报告不支持某项控制消息，继续核对必要媒体协商"))
                }
                continue
            case 0x20021, 0x20031, 0x204c1, 0x20491, 0x20051, 0x20591, 0x205a1, 0x70000001:
                continue // 回应不再回应，避免往返循环。
            case 0x10350 where isZeeho:
                // 车把按键帧：JSON {"code":…,"type":…}。先记日志（与之前行为一致），再解析转发。
                // 实测（固件 AE5_i 1.0.1）：只发 type 2 按下帧，不发 type 0 松开帧。
                // 2026-12-08 实测：连按 3 次只收到第 1 帧——仪表在等收件确认才发松开帧/下一帧。
                // 这里不再 continue，落到底部的 replyControl 回 0x10351 收件确认（空载荷，
                // 与 0x10000/0x20000 等只 break 的情况一致），让仪表继续发后续按键。
                logInput(String(format: "会话控制 0x%08x", request.command), request.payload)
                if let object = try? TailingProtocol.object(request.payload),
                   let code = object["code"] as? Int, let type = object["type"] as? Int {
                    onKeyEvent?(.pxcButton(code: code, type: type))
                } else {
                    log("0x10350 载荷不是 {code,type} JSON，已忽略")
                }
                break
            case 0x10490 where isZeeho:
                // SwitchFront：仪表要求切回 CarPlay 前台。
                // 这里不再 continue，落到底部的 replyControl 回 0x10491 收件确认（空载荷），
                // 与 0x10350 回 0x10351 同理；仪表等收件确认才继续下一步。
                logInput(String(format: "会话控制 0x%08x", request.command), request.payload)
                onKeyEvent?(.switchFront)
                break
            default:
                // 车上按键可能从这条通道下来。先记录原始帧，不认识的命令只记日志、不中断会话，
                // 方便确认真实字段格式（诊断用，不改变既有行为）。
                logInput(String(format: "会话控制 0x%08x", request.command), request.payload)
                continue
            }
            try replyControl(socket, request, payload: payload)
            if request.command == 0x20000 && !reverseStarted {
                reverseStarted = true
                try sendControl(socket, command: 0x204c0, identifier: 1, object: ["state": 0, "msg": ""])
                try sendControl(socket, command: 0x20020, identifier: 2, object: phone.display(mode: 2))
                try sendControl(socket, command: 0x20030, identifier: 3, object: phone.display(mode: 1))
                try socket.write(TailingProtocol.control(0x20050, identifier: 4))
                try sendControl(socket, command: 0x205a0, identifier: 5, object: ["isMaskVisible": false])
                if isZeeho {
                    if deferMirrorStart {
                        // 待命模式：先连上、不发 control 1。只设 reverseControl 并唤醒 start()，
                        // control 1 由待命画面入口补发（ZeehoOutput.ensureMirrorStarted）。
                        // 注意：不推视频的“已连接、未投屏”状态约 11 秒就会被仪表掐会话
                        // （日志 3c04b213），所以不能在这里停——必须立刻进待命画面保活。
                        condition.lock()
                        defer { condition.unlock() }
                        try checkLocked()
                        if reverseControl == nil {
                            reverseControl = socket
                            log(CWL("极核待命：已连接仪表，待命画面入口再发开始投屏通知"))
                            condition.broadcast()
                        }
                    } else {
                        try startZeehoMirror(socket)
                    }
                }
                startHeartbeat(socket)
            }
        }
    }

    private func replyControl(_ socket: TailingSocket, _ request: TailingProtocol.Control, payload: Data) throws {
        try socket.write(TailingProtocol.control(request.command &+ 1, identifier: request.identifier, payload: payload))
    }

    private func sendControl(_ socket: TailingSocket, command: UInt32, identifier: UInt32,
                             object: [String: Any]) throws {
        try socket.write(TailingProtocol.control(command, identifier: identifier, payload: TailingProtocol.json(object)))
    }

    private func startZeehoMirror(_ socket: TailingSocket) throws {
        condition.lock()
        defer { condition.unlock() }
        try checkLocked()
        guard reverseControl == nil else { return }
        try sendMirrorControl(socket, start: true, identifier: 6, timeout: 0.25)
        reverseControl = socket
        mirrorControlSent = true
        log(CWL("极核已发送开始投屏通知"))
        condition.broadcast()
    }

    /// 发 0x20590 {"control": 0} 让仪表回原生界面。
    /// 实测 control 0 会让仪表约 1 秒后关整个会话（日志 2f59a4ad、6aee447d），
    /// 所以只在“回家”时调它（待命画面下按 BACK → 回原生主界面，进回家访问模式）；
    /// `*` 软退出不调它，改走待命画面保活（ZeehoOutput.parkForSoftExit）。
    /// 只在会话还活着、且发过 control 1 时才发；待命 defer 时还没发过 control 1，
    /// 直接返回 false，不发无意义的 control 0。发失败只记日志、不抛错。
    /// - Returns: true = 已发出 control 0；false = 没发（没发过 control 1 或会话已死）。
    @discardableResult
    func stopMirror() -> Bool {
        condition.lock()
        let reverse = (failure == nil && mirrorControlSent) ? reverseControl : nil
        condition.unlock()
        guard let reverse else { return false }
        do {
            try sendMirrorControl(reverse, start: false, identifier: UInt32.max, timeout: 0.25)
            log(CWL("极核已发送停止投屏通知（control 0）"))
            return true
        } catch {
            log(CWL("极核停止通知发送失败：{1}", [String(describing: error.localizedDescription)]))
            return false
        }
    }

    /// 软退出后恢复：重发 0x20590 {"control": 1}，让仪表重新开始拉帧。
    /// 会话已关、失败或从未开始投屏时抛错，由调用方按连接失败处理。
    func restartMirror() throws {
        condition.lock()
        defer { condition.unlock() }
        guard let reverse = reverseControl, !closed, failure == nil else { throw TailingError.closed }
        try sendMirrorControl(reverse, start: true, identifier: 6, timeout: 0.25)
        mirrorControlSent = true
        log(CWL("极核已发送重新开始投屏通知"))
    }

    private func sendMirrorControl(_ socket: TailingSocket, start: Bool, identifier: UInt32,
                                   timeout: TimeInterval) throws {
        let payload = try TailingProtocol.json(["control": start ? 1 : 0])
        try socket.write(TailingProtocol.control(0x20590, identifier: identifier, payload: payload), timeout: timeout)
    }

    private func startHeartbeat(_ socket: TailingSocket) {
        // iOS 成功抓包中同屏状态只在启动时发送，反向连接随后用 0x70000000 保活。
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "com.hanlin.ninebotpro.tailing.status"))
        var identifier: UInt32 = isZeeho ? 7 : 6
        timer.schedule(deadline: .now() + 2, repeating: 2)
        timer.setEventHandler { [weak self, weak socket] in
            guard let self, let socket else { return }
            do {
                try socket.write(TailingProtocol.control(0x70000000, identifier: identifier))
                identifier &+= 1
            } catch { self.fail(TailingError.channel(CWL("发送会话保活"), error)) }
        }
        condition.lock()
        let stopped = closed
        if !stopped { timers.append(timer) }
        // 即便已经停止，也先激活再取消，避免释放未激活的 dispatch source。
        timer.resume()
        if stopped { timer.cancel() }
        condition.unlock()
    }

    private func auxiliary(_ socket: TailingSocket) throws {
        while true {
            // 此通道可能长时间空闲，停止通过 shutdown 唤醒。
            var readingHeader = true
            let request = try TailingProtocol.readAuxiliary { count in
                defer { readingHeader = false }
                return try socket.readExactly(count, waitForFirstByte: readingHeader)
            }
            var payload = Data()
            // 诊断版（构建 38）：逐条记下媒体通道的每条来信。0x70 重复出现、
            // 或按 SET 后出现新命令，是判断 SET 信号的关键。
            log(String(format: "[诊断] 媒体通道 0x%04x token \(request.token) %d 字节", request.command, request.payload.count))
            let response: UInt16
            switch request.command {
            case 0x10:
                guard request.payload.count >= 32 else {
                    throw TailingError.protocolFailure(CWL("媒体配置载荷不足 32 字节"))
                }
                let reported = InstrumentFrameSize(width: Int(request.payload.uint16LE(0)),
                                                   height: Int(request.payload.uint16LE(2)))
                guard let size = profile.outputSize(for: reported) else {
                    throw TailingError.protocolFailure("仪表媒体尺寸 \(reported) 与 \(dashboard) 配置不符")
                }
                let deadline = Date().addingTimeInterval(5)
                condition.lock()
                while signedHUID == nil && !closed {
                    if !condition.wait(until: deadline) { break }
                }
                let signature = signedHUID, huid = self.huid, identity = self.identity
                condition.unlock()
                guard let signature, let huid, let identity,
                      let echoed = Data(base64Encoded: request.payload.dropFirst(32), options: .ignoreUnknownCharacters),
                      echoed == signature else { throw TailingError.protocolFailure(CWL("媒体身份回显不匹配")) }
                try identity.verify(echoed, huid: huid)
                condition.lock()
                if mediaStarted, mediaSize != size {
                    condition.unlock()
                    throw TailingError.protocolFailure("仪表已改为 \(size)，请重新连接以切换编码尺寸")
                }
                mediaSize = size
                condition.unlock()
                // 记下仪表上报的尺寸，下次会话 CarPlay 源画面直接按这个出，满屏不留黑边。
                TailingDisplayProfile.rememberReportedSize(size)
                payload = TailingProtocol.mediaConfiguration(size: size, h264: isZeeho)
                response = 0x11
                log("媒体身份回显校验通过，仪表报告 \(reported)，回应 \(isZeeho ? "H.264" : "JPEG") / \(size)")
            case 0x70:
                condition.lock(); let ready = mediaSize != nil; condition.unlock()
                guard ready else { throw TailingError.protocolFailure(CWL("仪表在配置完成前请求媒体启动")) }
                try socket.write(TailingProtocol.auxiliary(0x71, token: request.token))
                condition.lock(); mediaStarted = true; condition.broadcast(); condition.unlock()
                // 回家访问诊断：每次 0x70 都通知调用方（带 uptime）；调用方只认循环开始后的重复 0x70。
                onMediaStart?(ProcessInfo.processInfo.systemUptime)
                continue
            case 0x40: response = 0x41
            case 0x30:
                response = 0x31; payload.appendLE(UInt32(5002)); payload.appendLE(UInt32(1))
            case 0x60:
                response = 0x61; payload = try TailingProtocol.json(["supportFunction": 0])
            case 0x20:
                // 仪表屏触摸/按键事件：eventType 4 时是按键（keyValue 在载荷偏移 8），先记日志再转发。
                logInput("反控触摸 0x20", request.payload)
                if request.payload.count >= 10, request.payload.uint16LE(0) == 4 {
                    onKeyEvent?(.systemKey(Int(request.payload.uint16LE(8))))
                }
                continue
            default:
                response = 0x7f02
                logInput(String(format: "媒体控制 0x%04x", request.command), request.payload)
            }
            try socket.write(TailingProtocol.auxiliary(response, token: request.token, payload: payload))
        }
    }

    private func checkLocked() throws {
        if let failure { throw failure }
        if closed { throw TailingError.closed }
    }

    private func fail(_ error: Error) {
        condition.lock()
        let shouldFail = !closed && failure == nil
        if shouldFail { failure = error }
        condition.unlock()
        if shouldFail { close() }
    }
}
