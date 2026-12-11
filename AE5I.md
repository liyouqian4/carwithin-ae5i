# CarWithin AE5i 专用版（fork 说明）

基于上游 CarWithin 1.0.6（build 18），为 2026 款极核 AE5i（TDQ0211Z）单独做的分支。
许可证 AGPL-3.0：公开发布必须继续开源，保留原作者 xmz28 的署名和许可。

## 朋友的仪表到底是什么

- 车：2026 款 ZEEHO / 极核 AE5i 电动自行车，型号 TDQ0211Z，48V 400W，最高设计车速 25 km/h。
- 仪表：HUID `F042AT870500829`，HUName `ZEEHO-b73faa`，仪表软件 V1.01.11，
  硬件 HW.1.02.00，MCU `CF_AE5iMA12266`，中控 V1.10.02。
- 日志文件：`CarWithin-diagnostics.txt`（朋友 2026-11-28 20:05–21:01 的实测，1.0.6 原版）。

## 日志定下来的三个事实

1. **AE5i 原厂固件每次都上报 1024×488，帧率参考 30**，走 PXC 端口 10922/10711/10710，
   和 AE2 / AE4i 同一路。不是 2048×968，也不是 1024×480。
   2026-12-07 朋友刷了第三方 AE5_i 1.0.1（全屏投屏、按键透传、60 FPS）后，
   仪表改报 **1024×600**，旧版 App 会报“仪表媒体尺寸 1024×600 与极核配置不符”
   而拒绝连接。`TailingDisplayProfile.outputSize` 现接受 1024×488 和 1024×600
   两种上报尺寸，按上报尺寸一比一出；其他尺寸仍直接拒绝。
2. **AE4i 入口是错的**：源画面 2048×968 再缩到 1024×488，码率 15 Mbit/s，
   实际只有约 22 FPS。AE2 入口（1024×480 拉伸到 1024×488，2.5 Mbit/s）
   反而跑了 4 分钟最稳，实际约 22.5–22.9 FPS。
3. **“后台被杀”不是 App 被 iOS 杀死**：日志里 App 一直在打日志、1.5 秒自动重连。
   真正断的是三件事：
   - 仪表 10 秒没来拉帧就超时（`等待仪表逐帧拉取画面`），会话断开重连；
   - 画中画两次没自动打开（`iOS 未自动开启画中画`），锁屏切换时
     VideoToolbox 解码失败 `-12903`，靠请求关键帧恢复；
   - 春风 6.2 寸入口（端口 10922/10921/10920）也能连上，但 10 秒就 TCP 断开
     （错误 54），别用。
   2026-11-28 21:06 朋友补充：**约 1 分 20 秒画中画消失，仪表 CarPlay 也断了**。
   根因在上游代码：`willResignActive()` 里极核入口（`pausesLocalPreviewWhenInactive`）
   切后台时主动停掉画中画和本机预览，只剩静音音频保活；音频一断，
   `onStopped` / `onFailure` 里“后台且没有后台保持就停止 CarPlay”就会停掉
   整个会话，仪表 10 秒拉不到帧就断开。AE5i 分支已改：**不走这条路**，
   切后台时画中画留着，和静音音频两条腿保活（见下）。

## 这个分支改了什么

- `App/TailingDisplayProfile.swift`：新增 `zeehoAE5i`，首选尺寸 **1024×488**，
  码率倍数 1（自动码率约 2.5 Mbit/s）。`outputSize(for:)` 只认仪表上报的
  1024×488，其他尺寸直接拒绝，不悄悄缩放——选错入口或固件变了就当场报错，
  别出黑画面。
  - 2026-12-08：`outputSize(for:)` 也接受 **1024×600**（第三方 AE5_i 1.0.1
    全屏投屏）。CarPlay 源画面跟上次仪表上报的尺寸走
    （`rememberedSize`，UserDefaults 持久化 `zeehoLastDisplayWidth/Height`），
    媒体协商拿到尺寸后 `rememberReportedSize` 记下来；没记过默认 1024×488。
    仪表换固件改尺寸后，第一次仍按旧尺寸出（留黑边），本次协商更新记录，
    下次会话即满屏——源尺寸必须在会话开始前定好，当次改不了。
- `App/ReceiverViewController.swift`：输出菜单新增 **“极核 AE5i 6.2 寸（1024×488）”**，
  排在 AE4i 后面；复用 AE4i 的帧率 / 码率 / 档位控件，默认 **25 FPS / 自动码率 /
  Baseline**，自动查找仪表 IP。**但 AE5i 不进 `pausesLocalPreviewWhenInactive`**：
  切后台时不暂停本机预览、不停画中画（上游极核入口会停，见上），画中画 +
  静音音频两条腿保活。
- `App/ZeehoOutput.swift`：AE5i 会话启动时打一行日志
  `AE5i 专用：1024×488 一比一 · 目标 25 FPS · 码率 … Mbit/s · 兼容转码`，
  下次直接从日志核对参数。
- `.github/workflows/ios-build-ae5i.yml`：GitHub Actions 云端编译（macos-latest），
  出未签名 IPA，7 天有效。没有 Mac 也能编。
- 设置页里加了一条建议：别开 60 FPS（实测 AE4i 入口 60 FPS 时实际只有约 50 FPS
  且更易断）；锁屏前先在系统设置 → 通用 → 画中画里开“自动开启画中画”。

## 待确认：约 3 分钟闪退 → 已确认：iOS 内存杀（Jetsam）

朋友 2026-11-28 21:14 发来两份 `JetsamEvent-2026-11-28-*.ips`，并说没找到
CarWithin 开头的崩溃文件。两份报告一致，**不是代码崩溃，是 iOS 内存杀**：

- 20:12:14：`TDSCarKit`（就是 CarWithin）`reason: per-process-limit`，
  `rpages: 425991`（16 KB/页，约 **6.6 GB** 常驻），`lifetimeMax: 426015`，
  当时全机最大进程，第二名微信才 717 MB。
- 21:00:12：同样 `TDSCarKit`，`per-process-limit`，`rpages: 426014`，
  约 6.6 GB。21:00:12 正好是日志里 FPS 正常、随后 7 秒无日志、21:00:19
  重新初始化的那个断点。

增长速度：从会话开始到撞线约 40–80 秒，约 80–180 MB/s。按 2048×968
解码帧约 3 MB/帧算，25–60 FPS 下每帧都留着就是这个量级——所以 AE4i
的 2048×968 + 15–30 Mbit/s 死得最快，低码率 AE2 撑了快 4 分钟。
静态检查了一圈，各路队列都是有上限的（`ZeehoOutput.append` 最多排 6 帧、
`H264Surface.pending` 最多 30 帧 / 16 MB、浏览器 GOP 缓存最多 24 MB、
客户端积压最多 16 MB），**没找到那个每帧留 3 MB 的地方**，不能硬指
某一段代码是漏点。

AE5i 分支的应对（已做）：
- 1024×488 一比一：`fittedImage` 尺寸相同时直接返回原帧，**不分配
  2 MB 的 BGRA 缩放缓冲**；码率 2.5 Mbit/s；不走 AE4i 的
  `prioritizesEncodingQuality`（那档不设 `MaxFrameDelayCount 0`，编码器
  可以延迟帧）。
- 每 5 秒的 FPS 日志里加了 **phys_footprint 内存数**，超 3000 MB 时
  额外打一行警告。下次日志能直接看到内存是在前台涨、还是切后台 /
  停画中画之后涨，再定位漏点。
- 画中画留不留是个权衡：留着多一条保活腿，但本机显示层在后台也
  在解码；如果下次日志显示内存是开着画中画时涨的，就改回切后台
  停预览。

## 灵动岛状态显示（下一步，没做完）

已和用户确认要加，但**这个分支里还没做**，原因：灵动岛 / Live Activity 的界面
必须单独做一个 Widget 扩展 target，而这个仓库的工程是
`Tools/generate_project.py` 自动生成的，只有一个主 target；没有 Mac/Xcode
验证就改生成器，很容易把整个编译搞坏。

设计（等崩溃日志和云端编译结果一起再接）：
- 状态只显示，不保活：`投屏中 · 25 FPS · 已运行 X 分钟`，点一下跳回 App；
  断了变 `已断开`。保活还是靠静音音频 + 画中画。
- 主工程里加 `ActivityKit` 管理器（开始 / 每 5 秒随 FPS 日志更新 / 结束），
  界面放 Widget 扩展里，生成器要加第二个 target。
- 只有 iPhone 14 Pro 及更新机型有灵动岛，其他机型只在锁屏显示实时活动。

## 编译（云端，无 Mac）

```sh
# 推到自己的 GitHub 仓库 ae5i 分支，Actions 自动编
git push origin ae5i
# 或在 Actions 页手动跑 ios-build-ae5i.yml
```

产物是未签名 IPA，下载后在 Windows 上用 Sideloadly / AltStore
以免费 Apple ID 签名安装（7 天有效，计入 3 个自签 App 上限）。

## 构建号（区分每次构建，2026-12-08）

每次 Actions 构建都会打上唯一尾号，App 里和日志里都能看到，不用再靠文件名区分：

- CI 在打包时把 `CFBundleVersion`（构建号）写成 GitHub Actions 的运行号（`GITHUB_RUN_NUMBER`），把提交短哈希写进 Info.plist 的 `AE5iBuildCommit`，产物 IPA 和工件名也带上这两样，例如 `CarWithin-AE5i-unsigned-r42-6c3b877.ipa`。
- App 主界面“关于”里的版本行显示为 `版本 1.0.6-ae5i（42 · 6c3b877）`，发布详情页的“当前安装”同样。
- 诊断日志每次启动接收时先打一行 `版本 1.0.6-ae5i 构建 42 · 6c3b877`，再打“画面计划”，所以导出的日志自带构建身份。
- 本地构建（没有 CI 盖章）没有提交哈希，只显示构建号。

本地有 Mac 时按上游 `SOURCE-BUILD.md`：

```sh
python3 Tools/generate_project.py
xcodebuild -project TDSCarKit.xcodeproj -scheme TDSCarKit \
  -configuration Release -sdk iphoneos CODE_SIGNING_ALLOWED=NO \
  -derivedDataPath build/source
```

注意：源码不含 MFi 配件认证身份，编译能过，但真机 CarPlay 连接需要有效身份，
见 `SOURCE-BUILD.md`（从已安装的 IPA 提取或自行导入，不要提交到公开仓库）。

## 测试方法

1. 手机连仪表 Wi-Fi，仪表开 MotoPlay 投屏。
2. 选 **极核 AE5i 6.2 寸（1024×488）**，默认 25 FPS / 自动码率 / Baseline，点启动。
3. 出画面后锁屏 10 分钟，看仪表是否持续更新、灵动岛（暂无）/ 画中画是否在。
4. 把 设置 → 诊断与实验 → 日志 整段发回来，重点看：
   `AE5i 专用：…`、`极核首帧已发送`、`极核实际发送 … FPS`、
   `画中画`、`解码失败`、`仪表连接超时` 这几行。

## MFi 身份导入（2026-11-28 22:07 补充）

源码版 IPA 里没有内置 MFi 身份（`certificate.p7b` / `leaf.cer` / `private.x963`），
所以装好后开始按钮是灰的，提示“尚未导入有效的 MFi 身份”。身份文件在官方
1.0.6 IPA 里就有：解压 `CarWithin-1.0.6-unsigned.ipa`，在
`Payload/TDSCarKit.app/` 下能找到这三个文件（607 / 558 / 97 字节，已核实）。
不要把这三个文件提交进公开仓库。

本分支加了两处，免去启动参数：
- `App/Info.plist`：`UIFileSharingEnabled` + `LSSupportsOpeningDocumentsInPlace`，
  手机“文件”App 里会出现 CarWithin 文件夹。
- `App/ReceiverViewController.swift`：设置 → 诊断与实验 → 诊断信息里，身份未载入
  时出现“导入 MFi 身份”按钮，点一下就从 `Documents/IdentityImport/` 读三个文件，
  存进本机 Keychain，开始按钮随即恢复可用。

朋友操作顺序：新版装好打开一次 → 电脑上从 1.0.6 IPA 里取出三个文件发到手机 →
“文件”App → 我的 iPhone → CarWithin → 新建 IdentityImport 文件夹 → 三个文件
移进去 → CarWithin 设置 → 诊断与实验 → 导入 MFi 身份 → 成功后选 AE5i 入口测试。

## 实测结果（2026-11-29 07:28，朋友新日志 CarWithin-diagnostics-b7573bd5.txt）

- MFi 身份导入成功（22:34:32，Keychain 载入，ECDSA 自检通过）。第一次导入失败
  是因为 certificate.p7b 还没放进文件夹（22:30:55），放好后一次成功。
- AE5i 入口全程打通：仪表在 192.168.0.1，PXC 握手及媒体协商通过，
  “极核源画面 1024×488 → 输出 1024×488（一比一）”，首帧已发送，
  目标 25 FPS、码率 2.5 Mbit/s、兼容转码。
- 内存稳住了：开播后每 5 秒一行，54 MB → 63 MB（约 50 秒），
  相对之前 AE4i 的 80–180 MB/s、6.6 GB 被 Jetsam 杀掉，基本是平的。
  帧率稳定在 22.6–22.9 FPS（目标 25，仪表拉帧速度所限，和之前 AE2 入口一致）。
- 画中画 07:28:43 开启，之后没有关闭记录。
- 小插曲：前两次启动报“自动查找未发现仪表”，因为手机一开始连着家里
  Wi-Fi（192.168.66.243），切到仪表 Wi-Fi（192.168.0.50）后才找到；
  07:28:25 那次超时后是正常停止并自动重连，不是闪退。
- 未验证完：这份日志只播了约 1 分钟（导出时还在跑），锁屏 10 分钟
  的长测还没做，需要朋友锁屏继续跑 10 分钟再导一份日志。

## 实测结果（续，2026-11-29 07:28–07:35，同一时段长日志 CarWithin-diagnostics-b7a76d14.txt）

- 同一次投屏连续跑了约 6 分半（07:28:34 首帧 → 07:35:06 最后一行 FPS），
  帧率稳定 22.6–23.0 FPS，内存一直在 54–68 MB 之间锯齿波动，没有单调上涨。
  旧版 3 分钟冲到 6.6 GB 被 Jetsam 杀掉的问题已解决。
- 后台保活有效：日志里十几次“App 已进入后台，CarPlay 继续运行”，
  每次之后帧还在继续发，仪表没有出现连接超时。
- 已知小毛刺：每次进后台都会触发一次 VideoToolbox 解码失败 -12903
  （偶尔还有编码提交失败 -12903），画面卡约 1 秒，App 自己要关键帧恢复
  （82 ms / 约 1 s 到达），帧率短暂掉到约 20 再回到 22.8。这是 iOS 后台
  切换解码会话的老问题，自愈，不导致断开。
- 待确认：这 6 分半里锁屏状态不明；日志在 07:35:10 以 App 重新启动的
  行收尾，可能是朋友打开 App 导出日志，不能据此判断是手动停止还是掉线。
  仍需一次明确的锁屏 10 分钟长测，并确认结束方式是手动停止。

## 实测结果（锁屏长测通过，2026-11-29 18:09–18:27，CarWithin-diagnostics-514c8236.txt）

- 朋友按清单跑的锁屏长测，画中画是关着测的。
- 18:09:37 第一次启动又连着家里 Wi-Fi（192.168.1.14），超时失败；
  切到仪表 Wi-Fi 后 18:09:57 重启，首帧 18:09:58。
- 18:10:07 进后台（锁屏）→ 18:26:53 回到前台导出日志，
  后台连续约 16 分 46 秒，204 行 FPS 记录不断，帧率稳定 22.4–22.9。
- 内存 46–56 MB 为主，18:16:05–18:17:05 曾涨到 81→94 MB，
  随后自己降回 48 MB——锯齿波动，不是泄漏，峰值也在通过标准内。
- 整个晚上只有一次 -12903 解码失败（18:10:07 进后台时），自愈；
  仪表一次没超时，没有停止记录，导出时还在跑。
- 结论：锁屏长测通过。画中画关闭的情况下，光靠静音保活也能扛住
  锁屏 17 分钟。满足分享计划，可以发 v1.0.6-ae5i 公开版。

## 60 FPS 测试（2026-11-29 18:38–18:43，CarWithin-diagnostics-5634acb4.txt）

- 朋友把帧率改到 60 FPS 跑了约 5 分钟，目标 60 FPS · 码率 6.0 Mbit/s。
- 实际帧率 47–53，多数时间约 52 FPS——达不到满 60，但稳定不断。
- 内存 48–63 MB 为主，峰值 89 MB 后自己降回 55 MB，无泄漏迹象。
- 后台切换 3 次，一次 -12903 解码失败（进后台时），自愈；
  仪表没超时，没断线，导出时还在跑。
- 结论：60 帧能用，实际约 52 帧；想满 60 可能是仪表拉取或编码上限，
  不是内存问题。默认 25 帧已够用，60 帧当可选档位。

## AE5i 私人版（2026-11-29 晚，仅 AE5i，分支 ae5i）

- 朋友私人使用，不与大众版本相同：删掉九号 / 台铃 / 春风 / 摩托车 /
  CarLife / 浏览器 / AirPlay / iPad 投送等所有其他车型和输出，只留 AE5i。
- 改动（相对多车型 AE5i 分支）：
  - `TailingDisplayProfile` 只剩 `.zeehoAE5i`（1024×488 一比一，25 FPS，
    码率自动 2.5 Mbit/s）；`ZeehoCanvas` 已删。
  - `HeadUnitOutput` 只剩 `.zeehoAE5i`；`outputMode` 是常量，不再选车型。
  - `NativeReceiver` 只留 Zeeho 输出；`ReceiverConfiguration` 只留 AE5i 字段
    （`zeehoProfile` 默认 `.zeehoAE5i`）。
  - `ReceiverViewController` 只有一条启动流程（本机 CarPlay → AE5i 仪表），
    设置页只剩 Wi-Fi、输出设置（AE5i）、画面（图标大小）、外观、声音
    （iPhone 输出）、驾驶位、车辆、电池、后台与画中画、诊断与实验。
  - 删掉 33 个文件（九号 / 春风 / 摩托车 / 台铃 / CarLife / CarLink /
    Zeeho62Legacy / VideoOutputServer / 浏览器页面 / HTTPS / 蓝牙引导等）；
    `EasyConnDiscovery.swift` 留着（PxcConnection 引用它，AE5i 不走那条分支）。
  - `ZeehoOutput` 永远兼容转码（`usesRelay = false`）；`TailingProtocol`
    的 SE Plus 扩展回复已删。
  - 显示名改成 CarWithin AE5i，版本 1.0.6-ae5i（build 19），和 1.0.6 区分。
  - 权限文案按 AE5i 改写；Bonjour 服务去掉已不发布的 `_tds-carkit._tcp`。
  - 朋友要求（2026-11-29 19:16）：首页本机前面的汽车图标改成电动车
    （`car.side.fill` → `scooter`）；极核仪表连接卡片上的“连接设置”按钮
    删掉（设置里右上角齿轮 → 输出设置已有，不重复）。
  - 朋友的旧设置保留：帧率 / 码率 / 档位仍读 `zeehoAE4iFrameRate` 等旧 key，
    升级后不用重设；MFi 身份在 Keychain 里，同一 Bundle ID + 同一 Apple ID
    签名重装不用再导。
- 仍保留：AirPlay 配对身份（本机 CarPlay 会话需要它）、静音音频保活 +
  画中画、ANT BMS 卡片、MFi 身份导入按钮、文件共享、本机传输能力测试。
- 构建：同以前，推送到 main 后 GitHub Actions（ios-build-ae5i.yml）编译，
  产物 `CarWithin-AE5i-unsigned`，保留 7 天。
- 推送后三次编译修复（2026-11-29 晚）：
  - 桥接头 `TDSCarKit-Bridging-Header.h` 还引用已删的 `ikcp.h`（提交 72d3abc 删掉该行）。
  - `NinebotH264Encoder.swift` 不能删：`ZeehoOutput` 用它的 `H264Encoder` /
    `H264EncodedFrame` / `H264EncoderError`；它依赖的 `H264AnnexB`（原在已删的
    `NinebotProtocol.swift`）已移进本文件，错误改抛 `H264EncoderError` 的新 case；
    `NativeReceiver` 的 `TailingPerformanceDiagnostics.cpuTime()` 改成本地私有方法。
  - 重构时误删了 `ReceiverViewController` 的两个声明：`restartingAutomatically`
    （网络自动重连计数）和 `zeeho62AutomaticSwitch`（“自动查找仪表 IP”开关，
    AE5i 仍用它决定走 PXC 自动发现还是手动填 IP），已补回。
- 首页卡片收紧（2026-11-29 晚，朋友反馈两张卡片太大，挡住下面连上后才出现的
  本机预览框）：标题 32→28、图标 48→36、卡片内边距和间距收小、启动按钮变矮、
  说明文字缩短（本机卡片说明改成一句话，极核仪表连接卡片的说明去掉重复的
  “先点启动”一句）。

## 发布版打包 MFi 身份（2026-11-30，用户决定）

- 发布用的 IPA 里直接带上 MFi 身份，别人装上就能连，不用再导那 3 个文件。
- 身份文件**不进公开仓库**：3 个文件（certificate.p7b 607 B / leaf.cer 558 B /
  private.x963 97 B）取自官方 1.0.6 IPA，打成 tar.gz 再 base64，存为仓库
  Secret `MFI_IDENTITY_B64`（Settings → Secrets and variables → Actions）。
- `.github/workflows/ios-build-ae5i.yml` 在编译后、打包前把 3 个文件拷进
  `.app` 根目录（和官方 IPA 同样位置），再 zip 成 IPA。Secret 没设置时
  构建会直接报错，不会悄悄出一个没身份的包。
- 注意：打包身份后，`ios-update.json` 的 size / sha256 要按新 IPA 重新算，
  旧的安装包（run 46269970054）作废，用新构建的那个发 Release。

## 改名与界面清理（2026-11-29 晚，用户要求）

- 名字与图标由 Muse 设计：App 叫**极核 CarPlay**（桌面名、导航栏、关于卡片），
  设备名默认**极核 AE5i**（iPhone 设置 › 通用 › CarPlay 里显示的名字，
  旧版叫 CarWithin AE5i；朋友已保存的名字不受影响，只影响新安装的默认值）。
- 新图标：深蓝底 + 青色电动滑板车 + 车把上的发光仪表屏 + 闪电，
  已替换 `App/Assets.xcassets/AppIcon.appiconset/AppIcon.png`（1024×1024）。
  CarPlay 主屏的车辆按钮、设置里的“显示车辆按钮”图标也从汽车换成电动车。
- 关于页：GitHub 项目本来就已经指向我们自己的仓库
  （`https://github.com/liyouqian4/carwithin-ae5i`，不用改）；
  “版本记录”“赞赏与支持”两行删掉；“检查更新”保留，但改到查我们自己的
  发布（`AppReleaseService` 的仓库地址和 API 从 xmz28/CarWithin 改成
  liyouqian4/carwithin-ae5i；`ReleaseVersion` 比较时忽略 `-ae5i` 后缀）。
  注意：检查更新要能查到东西，发布时必须附带 `ios-update.json`
  （product 填 "CarWithin"，version 与 tag 一致，build 递增），否则会报
  “当前公开版本尚未提供 ios-update.json”。Copyright © 2026 xmz28 保留
  （AGPL 要求保留原作者署名）。
- 设置 › 支持：关注作者的抖音链接改成 **muse.ai**（显示 muse.ai）；
  “请我喝杯咖啡”删掉；“反馈与建议”（问卷星链接）改成**意见反馈**，
  点开直接发邮件到 liyouqian4@gmail.com（主题已填“极核 CarPlay 意见反馈”，
  正文提示附上诊断日志）。诊断与实验、关于保留。
- `SupportViews.swift` 里的 DeveloperSupportViewController /
  ContributionsViewController 现在没入口了，但文件还留着，能编译，不用管。

## 车把按键透传（2026-12-07，固件 AE5_i 1.0.1 实测后合入）

- 仪表固件 AE5_i 1.0.1 确实会转发车把按键：诊断日志
  `CarWithin-diagnostics-db067bfa.txt` 里有两条 `[输入诊断] 会话控制 0x00010350`，
  都是 `{"code":4177,"type":2}`（下键按下）。原厂 V1.01.11 一条都不发。
- 接线：`TailingConnection`（PXC 会话，不是 `PxcConnection`）收 0x10350 / 0x10490 /
  辅通道 0x20 type-4 → `ZeehoOutput.Session` 转发 → `NativeReceiver` 持有的
  `ZeehoKeyTranslator`（`App/ZeehoKeyTranslator.swift`，由 ZYNPG_JH 安卓版移植，
  常量、码表、默认映射照搬安卓版）→ 现成的 `NativeReceiver.press()`（HID / Siri）。
- 默认映射：上=旋钮上一项、下=旋钮下一项、SET=选择、BACK=返回；
  `*` 短按退出投屏（2026-12-07 新增，见下节“`*` 键短按退出投屏”）、
  双击播放/暂停、长按 Siri。
- 实测适配：固件**只发 type 2 按下帧，不发 type 0 松开帧**，
  所以每条按下帧只触发一次动作，不启动计时器连发（否则一次点按会多发最多 30 次）；
  `*` 键的短按/双击/长按全部按超时兜底（280ms / 450ms）。
  按住连发靠固件重复发按下帧实现。`[输入诊断]` 日志行保留，方便以后查帧。
- 待确认：朋友一次测试里只收到下键两条，上（4176）、BACK（1044）、SET（4208）
  一条都没到——可能是两次会话都只有 20 秒左右就 TCP 54 断了（按键时会话已断），
  也可能是 BACK 被仪表本地消费（按 BACK 退出 CarPlay 回主界面，帧不转发）。
  需一次干净的逐键测试（一次一键、间隔 2 秒、记下每个键的时间）再确认哪些键会转发。

## 扫码自动连车机 Wi-Fi + 待命模式（2026-12-07，未真机验证）

- 扫码页：首页“极核仪表连接”卡片上加了“扫码连接”入口，用
  `AVFoundation` 相机扫仪表上的二维码（`App/ZeehoQRScan.swift`，
  `Info.plist` 加了 `NSCameraUsageDescription`）。
  只接受 `zhbackend.zeehoev.com` 的 `/app_download/` 链接且必须带
  ssid + pwd，其他内容一律拒绝并提示。二维码原文和 Wi-Fi 密码
  不记日志、不存任何地方，密码只用于当次入网调用。
  扫码页下方还有“从相册选择二维码”按钮：相机对不上焦时，先用系统
  相机拍一张仪表二维码照片，再从相册选它识别（`PHPicker`，不需要
  相册权限，照片只用来当场识别，不保存；识别不到会提示换一张更清晰
  的正对照片，直播扫码继续）。相册识别先用 Vision（对屏幕摩尔纹、
  倾斜更稳），再用 CoreImage 兜底。直播扫码读错不报错、不关页，解析
  通过才交出，读错只等 1.6 秒再试；相机开了连续自动对焦/曝光、弱光
  增强和 Pro 机型近焦放大（与作者 App 一致）。
- 2026-12-07 深夜实测教训：朋友从相册选仪表二维码照片连报 5 次“不是极核二维码”，
  但把那张照片离线解码后确认它就是正确的绑定码（极核域名/path、ssid、pwd 参数齐全）。
  直接解码原图会失败（拍屏摩尔纹），阈值化后才能解出——说明问题不在码本身，
  而在 App 的解码器对拍屏照片太脆弱，读错一两个字符就解析失败。
  已改：相册识别改为多版本尝试（原图 → 中央裁切放大 → 黑白高对比 →
  黑白高对比+裁切放大，每个版本先 Vision 再 CoreImage）；解析前去首尾空白；
  解析失败的日志只记安全摘要（长度、前缀是否匹配、ssid/pwd 参数名是否齐全，
  不含任何参数值和原文），下次再失败能分清是读错还是扫错。直播扫码也改了：
  之前读错一次就整页报错，作者 App 是读错只等 1.6 秒再试、读对才交出，
  已按作者的做法改过来，相机还加了连续自动对焦/曝光、弱光增强和近焦放大。
  待真机验证。
- 自动连 Wi-Fi：`NEHotspotConfigurationManager` 入网，
  `joinOnce = false`（持久加入，iOS 把 ZEEHO 网络记进系统已知网络，
  以后靠近车机自动连）。权限 `com.apple.developer.networking.HotspotConfiguration`
  已加进 `App/TDSCarKit.entitlements`（原有 wifi-info 保留）。
- 2026-12-09 假成功修复（日志 51abc3d8）：朋友删掉已存的
  ZEEHO-b73faa 后扫码，日志两次报“绑定完成”，但手机实际没连上
  （截图仍是 5G）。根因：`apply()` 回调 error==nil 只表示 iOS 接受了
  加入请求，不保证真的连上；App 从不验证。已改：`ZeehoWiFiJoiner.join`
  在 apply 成功后轮询验证 15 秒（SSID 对上，且本机拿到 192.168.0.x
  地址；读不到 SSID 时退到子网判断），没连上就报失败、不存绑定、
  不弹“绑定成功”，失败提示改为重扫或手动连接。验证失败记进诊断日志
  （只记 SSID 名，不记密码）。23:08 那次“成功”不能证明密码对，因为
  当时手机里本来就存着这个 Wi-Fi。测试：删掉已存 Wi-Fi 后重扫，
  密码读错时应明确报失败；读对时 15 秒内报成功并能投屏。
  注意接线：`CODE_SIGN_ENTITLEMENTS` 指向 `$(TDS_WIFI_ENTITLEMENTS)`，
  这个变量在 `generate_project.py` 里早已定义为 `App/TDSCarKit.entitlements`
  （CI 每次重新生成工程时都会带上），不是这次新加的；本次没动接线。
  CI 是 unsigned 构建，加 entitlement 不影响编译；权限真正生效靠
  轻松签重签时用的配置文件——卖家称已在签名用的 App ID 上打开
  Hotspot Configuration，但是否已重新生成配置文件并重签尚未确认，
  必须装重签后的新包才能验证。
- 2026-12-09 扫码后点启动仍弹 Wi-Fi 密码绑定（已实施，用户 03:31 批准）：
  扫码绑定只存 SSID/MAC/机型进 ZeehoBindingStore，不碰 WiFiPresetStore，
  不填 ssidField/passwordField，不把密码存 Keychain。而 startReceiver 里
  needsNetworkDetails 硬编码 true，车机网络又不是开放网络，所以
  passwordField 为空就一定弹设置页的 Wi-Fi 编辑页（revealSettings(wifi: true)），
  让用户手动“绑定” Wi-Fi 密码。已改（ReceiverViewController.joinScannedWiFi）：
  绑定成功后把密码存进 Keychain（WiFiCredentials.save，钥匙串不可用时只留
  本次运行内存，失败记日志但不拦绑定成功）并建预设（WiFiPresetStore.upsert，
  信道 36、非开放网络）、填好字段（applyWiFiPreset），点启动直接过。
  等于改掉了“密码只用于当次入网，绝不保存”的设计，但密码存在 iOS 钥匙串里，
  和手动输入后保存是一回事。失败提示里“看状态栏有没有 Wi-Fi 图标”也改了，
  改为“在设置 > 无线局域网里确认有没有打勾”（车机 Wi-Fi 没外网时状态栏
  本来就不显示 Wi-Fi 图标，用户 03:30 纠正）。
- 一次绑定：扫码+入网成功后，把 SSID（以及 MAC / 机型，仅用于显示）
  存进 UserDefaults；密码存进 iOS 钥匙串并建好 Wi-Fi 预设
  （2026-12-09 用户批准），点“启动本机 CarPlay”直接过，不再弹密码绑定。
  首页扫码入口在已绑定时显示
  “已绑定：ZEEHO-b73faa”，不再提示扫码；只有未绑定、或点“重新绑定”
  时才扫。之后每次骑行：iOS 自动连 Wi-Fi → App 自动发现 PXC →
  待命模式等按 SET，不需要再扫码。
- 2026-12-09 用户问（先记下，不改）：初始界面没扫码，为什么已显示
  “已绑定：ZEEHO-b73faa”？因为绑定是 App 自己存在 UserDefaults
  （zeehoBoundSSID）里的，之前某次扫码成功后就一直留着，打开 App
  就读出来显示。系统设置里删掉 Wi-Fi 只删 iOS 的已知网络，不清 App
  的绑定记录。所以“已绑定”只表示以前扫码成功过，不代表手机现在连着
  这个 Wi-Fi 或系统里还存着它。以后可考虑打开 App 时核对绑定的 SSID
  是否还在系统已知网络里，不在就提示重新绑定或清掉显示。
- 待命模式（默认关）：设置 → 输出设置 → “待命模式：按 SET 再投屏”
  （UserDefaults 键 `zeehoStandbyMode`）。开启时，PXC 握手和媒体协商
  成功后进入待命画面保活：补发 control 1，按 5 FPS 推静态待命画面
  （深色底 + “按 SET 进入 CarPlay” + “极核 CarPlay”，现场画、无图片），
  界面显示“已连接，等待按 SET 进入投屏”，并出现“直接开始投屏 / 取消待命”
  两个按钮。待命画面推着视频、投屏进行中，仪表按 SET 的键帧
  （0x10350，code 4208）经 ECSDK 透传到达，开始投屏，这次 SET 被待命消费掉，
  不再转发成 CarPlay 的 SELECT；切回 live 后，后续 SET 恢复原有行为。
  会话中途断开（TCP 54 等）时回到空闲状态并提示原因；点“取消待命”
  或主界面的“停止 CarPlay”也能退出待命。关闭待命时，连上就直接投屏，
  与原来行为一致。
- 实现位置：`App/ZeehoOutput.swift`（`Session.start` 里握手成功后进待命画面
  循环：补发 control 1、5 FPS 推待命画面、15/30/60 秒记存活标记；
  `pumpStandbyCard` 每 0.2 秒应答一次拉帧；`beginCasting()` 切回 live
  并强制下一帧为关键帧）；`App/NativeReceiver.swift`（`handleKeyEvent`
  拦截待命中的 SET，`beginCasting()` 供“直接开始投屏”调用）；
  `App/ReceiverViewController.swift`（扫码入口、绑定状态、待命开关、
  待命按钮）；`App/ReceiverConfiguration.swift`（`zeehoStandbyMode` 字段）。

### 测试步骤（朋友真机）

1. 装重签后的新包（确认卖家已重新生成配置文件并重签，旧包没有热点权限）。
2. 第一次：打开 App，点首页“扫码连接”，扫仪表上的二维码，
   在系统提示里点“加入”，看到“绑定成功”；首页应显示“已绑定：ZEEHO-b73faa”。
   然后点“启动本机 CarPlay”，确认能投屏。
3. 第二次（验证免扫码）：把车机断电重开 / 手机离开再靠近车机，
   不扫码，直接点“启动本机 CarPlay”，确认 iOS 自动连上车机 Wi-Fi 并投屏。
4. 待命模式：设置 → 输出设置 → 打开“待命模式：按 SET 再投屏”，
   点“启动本机 CarPlay”，确认连上后仪表显示待命画面（“按 SET 进入 CarPlay”）、
   App 显示“已连接，等待按 SET 进入投屏”；等 30 秒以上确认会话没掉
   （日志里应有“待命保活：会话仍活着，已 30 秒”）；按仪表 SET，确认切回
   CarPlay；再按 SET，确认恢复成 CarPlay 的选择；点“直接开始投屏”确认
   不用按 SET 也能进；待命时点“取消待命”确认回到空闲。
5. 入网失败时：App 会显示系统返回的错误；如果手机已经连上车机 Wi-Fi，
   直接点启动即可（不用重复扫码）。

### 待确认（需真机验证）

- 不发视频帧时，仪表是否一直保持已连接状态并显示 SET 入口——这是待命模式的
  核心假设。已验证：不行。2026-12-09 04:55 实测（日志 2f59a4ad）：待命握手发了
  control 1 却不推视频，仪表 10 秒后关会话。原先推测“原作者版不掉是因为没发
  control 1”，2026-12-09 05:20 实测（日志 3c04b213，构建 37）已推翻：待命握手
  不发 control 1（TailingConnection.deferMirrorStart），待命会话还是约 11 秒被
  仪表关闭。超时与 control 1 无关。
- SET 键帧在待命态是否一定到达——已验证：不推视频时不到。主界面上的 SET 是仪表本地处理
  的（DashTheme01::clickEnter，[0x748]==2 时直接启动投屏活动），根本不会发
  0x10350 4208 按键帧给手机；只有投屏进行中按键才经 ECSDK 透传。朋友 2026-12-09
  05:23 确认待命时“什么键都按了，但没有效果”。待命等 SET 按键帧的设计是错的。
  2026-12-09 17:00 用户批准改走待命画面保活：待命时也推视频（静态待命画面，
  5 FPS），让会话一直处于“投屏进行中”，按键帧就能透传过来，SET 到时切回 live。
  诊断版（构建 38）还抓到一个佐证：待命刚连上时视频通道出现待读数据
  （日志 83682143，16:54:29），仪表在待命时可能已在拉帧（0x72）。
- 轻松签重签是否真的把 Hotspot Configuration 权限带进包里（卖家只说
  “打开的”，是否重新生成配置文件并重签尚未确认）。
- 扫码后系统是否弹“加入 Wi-Fi”确认框（iOS 版本行为），以及已在车机 Wi-Fi
  上时重复扫码是否直接成功。

## 60 FPS 内存增长修复（2026-12-07，未真机验证）

- 原因（见 `60FPS_MEMORY.md`）：60 FPS + 1024×488→1024×600 缩放时，
  `InstrumentVideoCanvas.fittedImage` 每帧 `CVPixelBufferCreate` 一个新的
  2.46MB IOSurface 缓冲，且发送循环没有 `autoreleasepool`，CoreImage 临时对象
  攒到会话结束才释放。15 秒内 63MB → 324MB。四条帧队列都查过，都有上限，
  不是它们的问题，这次没动队列逻辑。
- 修复 1（`App/InstrumentVideoCanvas.swift`）：`fittedImage` 改成
  `CVPixelBufferPool` 复用。尺寸不变时直接返回原图（fast path 保留）；
  尺寸变化时重建 pool（32BGRA、目标宽高、IOSurfaceProperties 空字典）；
  每帧从 pool 取缓冲再渲染。创建/取缓冲失败仍抛 `CanvasError.allocation(status)`。
  池子不会无限长：`encode()` 每帧后调 `complete()` 同步等编码完成，同一时间
  最多 1–2 个缓冲在编码器手里。
- 修复 2（`App/ZeehoOutput.swift` `encode()`）：只改缩放那一步，
  `let fitted = try autoreleasepool { try fittedImage(image, to: size) }`，
  再把 fitted 传给 `encoder.encode`。`fittedImage` 返回的是 CF 对象（像素缓冲），
  不受 pool 影响；改动只影响 CoreImage 临时对象的释放时机。其他行没动。

### 验证方法（朋友真机）

1. 码率改回自动档再测（上次手动选了 12Mbps，自动档 60 FPS 下是 6Mbps）。
2. 跑一次 60 FPS、1024×600，看日志里每 5 秒一行的内存数：15 秒内稳在
   60–90MB 就是修好了；如果还往 200MB 以上爬，说明还有别的分配源，
   再拿 Instruments 的 Allocations 看。

## 车机蓝牙自动唤醒 + 快捷指令（2026-12-07，未真机验证）

目标：像汽车那样，上车蓝牙一连，后台 App 被叫起来，自动切车机 Wi-Fi、
开始投屏 CarPlay，不用掏手机。原作者 ZYNPG_JH App 的“车机蓝牙自动唤醒”
分三层，这里做了两层：BLE 唤醒 + 快捷指令拉起。经典蓝牙触发没做，
原因：iOS 没有干净的系统 API 告诉 App“某台经典蓝牙设备连上了”，
只有 AVAudioSession 音频路由变化——那是任何音频设备切换都会触发的信号，
分辨不出是不是车机，也唤不醒被结束的 App。

- BLE 唤醒（`App/ZeehoBLEWake.swift`，单例 `ZeehoBLEWake.shared`）：
  单独一个带 restore identifier（`"zeeho-ble-wake"`）的 `CBCentralManager`，
  不复用 ANT BMS 那个（`App/ANTBMSClient.swift`，无状态恢复）。
  `AppDelegate.application(_:didFinishLaunchingWithOptions:)` 里尽早创建，
  系统因蓝牙事件冷启动 App 时 `centralManager(_:willRestoreState:)` 才能
  把恢复的蓝牙对象交回来；界面还没建好时到的唤醒事件排队
  （`pendingWake`），`SceneDelegate` 接上回调后 `drainPendingWake()` 补发。
  `Info.plist` 已有 `bluetooth-central` 后台模式和
  `NSBluetoothAlwaysUsageDescription`，不需要新 entitlement。
- 绑定：只存 peripheral identifier + 名字进 UserDefaults，不存任何密码。
  扫描只认 `CFMOTO-` 前缀名和/或广播里带 FFE0 service 的设备；
  ZEEHO App 连着车机蓝牙时车机可能不广播，扫描页提示先退出极核 App 再扫，
  同时用 `retrieveConnectedPeripherals(withServices: [FFE0])` 列出系统层
  已连上的设备。已绑设备用 `retrievePeripherals(withIdentifiers:)` 重连，
  不只依赖扫描。断开后保持一个待连接（`connect` 本身是挂起等待，不轮询），
  车子再通电广播时系统自动连上，`didConnect` 即唤醒事件；不自动重连死循环，
  失败 5 秒后重试一次即可。
- 唤醒流程（`ReceiverViewController.handleBLEWake()`）：蓝牙连上后先查
  当前 Wi-Fi 是否已是绑定的车机 SSID（`NEHotspotNetwork.fetchCurrent`，
  复用现有的 Wi-Fi 名检测），是就直接启动；不是就每 0.5 秒查一次，
  最多等 15 秒 iOS 自动加入；等不到就发一条本地通知提醒手动点一下进屏。
  唤醒时绝不存、不传 Wi-Fi 密码：iOS 首次加入后已记住该网络，等自动加入即可。
  已在运行就不重起。所有唤醒事件写诊断日志（`[蓝牙唤醒]` 前缀），
  方便朋友导出日志验证。
- 强杀后的限制：iOS 不会为蓝牙事件拉起被划掉的 App。强杀后台后蓝牙唤醒失效，
  需手动打开一次 App，或配好快捷指令自动化兜底（见下）。设置页里如实写了
  这条限制，不承诺做不到的事。
- 快捷指令层（`App/ZeehoStartIntent.swift` + `Info.plist`）：
  App Intent“启动极核 CarPlay”（AppIntents，`openAppWhenRun`）和
  URL Scheme `zeeho-carplay://start`（不要用原作者的 `zynpgjh`）。
  `SceneDelegate.scene(_:openURLContexts:)` 收到 `zeeho-carplay://start`
  后启动投屏；Intent 执行时通过通知 + UserDefaults 标记把启动请求递进 App，
  `ReceiverViewController` 在 `viewDidAppear` / `becameActive` /
  通知回调里消费（通知先到或标记兜底，两边都盖住）。
  设置页里写了配自动化的方法：iPhone「快捷指令」→「自动化」→ 新建，
  触发条件选「蓝牙」连接车机蓝牙（CFMOTO- 开头）时，动作为
  「运行『启动极核 CarPlay』」（App 动作）或「打开 URL：zeeho-carplay://start」。
  配好后即使 App 被清理，上车连蓝牙也能前台拉起。
- 开关默认关（UserDefaults 键 `zeehoBLEWakeEnabled`，opt-in），
  默认的自动投屏行为一点不变。启动走同一条路：
  `ReceiverViewController.startReceiver(automatic:)`（手动点启动和自动启动
  共用，见下节），自动启动时不在后台弹设置页，验证失败只记日志 + 发通知。
- “新的一程”：断开 ≥30 秒后的重连算新的一程（车子断电重开），清掉
  “用户已退出”抑制（见下节），恢复自动启动；短于 30 秒的瞬断不清除。
  30 秒是启发值，[未确认]。

### 测试步骤（朋友真机）

1. 设置 → 车机蓝牙自动唤醒 → 点“扫描车机 BLE 蓝牙设备”，靠近车机、
   确认车已通电，列表里出现 CFMOTO-1332，点一下绑定；再打开总开关。
   （搜不到时先退出极核 App 再扫。）
2. 后台测试：App 切后台（别划掉），车断电，等 30 秒以上，再通电。
   看 CarPlay 是否自动出现，日志里应有 `[蓝牙唤醒] 车机蓝牙已连接，唤醒启动投屏`。
3. 强杀恢复：划掉 App，手动打开一次，确认蓝牙唤醒恢复（管理器重新接上待连接）。
4. 快捷指令：按设置页里的方法配好自动化，划掉 App，车断电重开，
   看上车连蓝牙时 App 是否被前台拉起并开始投屏。
5. 唤醒失败时：日志里看是没等到 Wi-Fi（15 秒超时发了通知）还是蓝牙没连上，
   把诊断日志导出来。

### 待确认（需真机验证）

- 后台被蓝牙叫起来后，静音音频会话能否在后台成功激活（`keepAlive.start()`），
  以及 CarPlay 会话在后台启动是否完整——这是后台唤醒最可能卡住的一步。
- FFE0 是否真的出现在车机蓝牙广播里（反编译结论，广播里是否带它尚未真机确认）；
  如果广播里没有 FFE0 且名字也不是 CFMOTO- 开头，扫描会漏掉。
- 断开 30 秒算“新的一程”是否合理（启发值）；以及车子断电后蓝牙到底多久才断开。
- 快捷指令自动化里“蓝牙连接车机”触发条件能否精确选到 CFMOTO-1332
  （iOS 快捷指令的蓝牙触发是否按设备区分）。

## `*` 键短按退出投屏（2026-12-07，未真机验证）

- `*`（code 4144 / 0x1030）短按 = 退出投屏（大退），回仪表原生界面，
  能看电量、里程这些数据。双击播放/暂停、长按 Siri 保持不动。
  实测依据：之前会话掉线（TCP 54）后车机就是回到未连接的二维码主界面，
  所以停投屏就能回原生界面。
- 接线：翻译器 `ZeehoKeyTranslator` 的 `customShort` 默认改成 `.exitCasting`
  （`App/ZeehoKeyTranslator.swift`）；`NativeReceiver.press()` 在
  `activeMedia` 守卫之前拦截 `.exitCasting`，不发给 CarPlay，
  经 `onExitCastingRequested` 交给
  `ReceiverViewController.stopFromStarKey()`；停投屏复用已有的停止逻辑，
  不另写一套（只停仪表输出，见下）。
- 软退出，不是全停：`NativeReceiver.stopZeehoOutput()` 只停仪表输出——
  `ZeehoOutput.stop()` → `TailingConnection.close()` 先发 0x20590
  `{"control": 0}` 停止投屏通知、再关 PXC（干净退出，区别于 TCP 54 异常掉线）。
  本机 CarPlay 会话（sameDevice + NWListener + AirPlay 会话）留着，
  App 回到“空闲监听”，这样仪表上按 SET 重新进入时 App 还能接回来；
  全停会把本机 CarPlay 也停掉，仪表 SET 就叫不回来了。
- 抑制：`*` 退出后置位 UserDefaults `zeehoUserExitedCasting`，
  蓝牙唤醒 / 其他自动启动不再自己连回来。抑制在以下情况解除：
  任何一次成功启动（`startReceiver` 里统一清掉——手动点启动、
  仪表 SET 重连、新的一程蓝牙唤醒都是启动）；待命模式下按 SET 走的也是
  启动路，同样清掉。抑制只拦 App 自己主动发起的重连，
  仪表 SET 发起的重连不受影响。
- 空闲监听（`ReceiverViewController` 的探针，每 2 秒一次）：
  第一层裸连仪表 10930（不发数据，只看监听在不在）；第二层完整握手
  （发 0x70000010，看 0x70000011 的 status 是否 true），只在“刚由断变通”
  或每 10 秒做一次，避免每 2 秒发一次投屏请求打扰仪表。
  重连三条缺一不可：(1) 退出后 5 秒静默期已过（退出瞬间的残留广播不算）；
  (2) “消失重现”——先有至少 2 次连续探不到（≥4 秒不可达），才认定仪表是
  “走开又回来”（用户按了 SET），而不是一直就在线；(3) 完整握手成功。
  重连走整条启动路（`startReceiver(automatic: true)`，清抑制、重建配置、
  重连仪表）。仪表一直在线时不自动重连，靠手动点「重新进入 CarPlay」
  （`*` 退出后首页按钮变成这个）；重连失败留在空闲监听，计数清零，
  等下一次“消失重现”再试，避免每 2 秒重试、反复发失败通知。
  全停（点“停止 CarPlay”）时探针也停掉。

### 回 CarPlay 的完整流程（用户原话：不用碰手机）

CarPlay 中按 `*` → 仪表显示待命画面（“按 SET 进入 CarPlay”）→
按 SET → 回到 CarPlay。`*` 后 App 不发 control 0、不关会话，
待命画面一直推着视频，会话活着、按键继续透传，SET 到时直接切回 live。

### 测试步骤（朋友真机）

1. CarPlay 中按 `*`：确认仪表显示待命画面（“按 SET 进入 CarPlay”），
   手机 App 状态栏显示“已退出投屏（按 *）”，首页按钮变成“重新进入 CarPlay”；
   等 30 秒，确认会话没掉（日志里应有“待命保活：会话仍活着，已 30 秒”）。
2. 在仪表上按 SET：确认回到 CarPlay；
   日志里应有 `[* 退出] 仪表按了 SET，重新开始投屏` 和
   `待命画面：收到恢复，切回 live CarPlay 视频`。
3. 再按一次 `*` 退出，这次点手机上的「重新进入 CarPlay」，确认手动重连也行。
4. `*` 退出后车断电、等 30 秒以上、再通电：确认蓝牙唤醒恢复自动启动
   （新的一程清抑制），而不是一直被抑制拦住。
5. 待命画面已显示时再按一次 `*`：确认没反应、不刷日志（已退出，无需重复停放）。

### 待确认（需真机验证）[未确认]

- 之前 TCP 54 异常掉线后，车机回到二维码界面按 SET 连不上；`*` 是干净退出
  （发了停止投屏通知），车机状态可能不一样，朋友实测为准，不要假设一定行。
- 仪表退出投屏后 10930 是否还接受投屏请求、0x70000011 的 status 是否变化：
  如果一直接受（从没消失），探针看不到“重新就绪”，App 不会自动重连，
  只能靠手动点「重新进入 CarPlay」；如果退出后 10930 就不再接受请求，
  探针也看不到“重新就绪”，同样靠手动重连。两种情况下手动重连都应能工作，
  实测时记下日志里探针的每一步（裸连通/断、握手成功/失败）再定。
- `*` 退出后，本机 CarPlay 会话（sameDevice）留在后台继续跑视频解码，
  是否多耗电、以及仪表原生界面下 iPhone 的 CarPlay 是否有异常表现。

## `*` 改软退出 + SET 直接回来（2026-12-08，已真机验证一半）

作者 App 查完发现：它根本没有“退出”这个动作——`*` 默认开应用市场、
BACK 只在 CarPlay 里导航，会话从来不断；会话断了还有自动重连循环。
加上用户确认：作者 App 扫码绑定后，二维码界面确实变成了
“按 SET 进入投屏界面”（绑定/未绑定两个状态，仪表自己画的，手机没发过这行字）。
咱们 fork 原来的 `*` 是全退出（发停投屏 + 关 PXC），仪表掉回未绑定、
二维码又出来，那个界面按 SET 又不发帧，所以回不去。这次改成软退出，
再改成待命画面保活（2026-12-09，用户已批准）：

- `*` 短按 = 软退出：不再发 0x20590 `{"control": 0}`（实测 control 0 会让仪表
  关整个会话，日志 6aee447d），改切待命画面保活：会话、心跳、视频循环都保持，
  只把画面换成静态待命卡（5 FPS，深色底 + “按 SET 进入 CarPlay” + “极核 CarPlay”，
  现场画、无图片）。接线不变：翻译器 `.exitCasting` → `NativeReceiver.press()` →
  `onExitCastingRequested` → `ReceiverViewController.stopFromStarKey()`，
  只是里面改调 `receiver.parkZeehoOutput()`（`ZeehoOutput.park()` →
  `Session.parkForSoftExit()`），不再调 `stopZeehoOutput()`。
- 恢复：待命画面推着视频、投屏进行中，仪表按 SET 发 0x10350 SET（4208）
  或 0x10490 切前台，都是恢复触发器。`NativeReceiver.handleKeyEvent` 里停放时拦截：
  SET（4208 按下）直接 `beginCasting()`；0x10490 也 `beginCasting()`，
  再照常发 CarPlay 主页（作者 App 同款）。
  `Session.beginCasting()` 切回 live，并强制下一帧为关键帧
  （待命画面是 IDR-only 的静态帧，live 第一帧若是 P 帧会拿待命画面当参考帧解出重影；
  control 1 只在还没发过时补发，待命画面入口已补发过的不再重复）。
- 0x10490 回执补上：原来 `TailingConnection` 里 0x10490 走了 `continue`，
  没回 0x10491，跟之前 0x10350 漏回 0x10351 一模一样的问题；
  改成 `break`，落到底部 `replyControl` 回 0x10491（空载荷）。

### 实测：只发 control 0 保不住会话（日志 6aee447d，2026-12-08 晚）

朋友装了软退出版，19:55:46 按 `*`，三行软退出日志都打出来了，
但**同一秒**仪表关了会话（`极核输出失败：媒体控制 TCP10711：仪表会话已关闭`），
停放的会话当场死亡，之后 0x10350/0x10490 按键帧一个都没再来
（全日志 254 帧都在 `*` 之前）。结论：**仪表把 control 0 当成整个会话结束，
不是视频暂停**——“会话保持”只在仪表配合时才成立，它不配合。
（另：POST /feedback [0 字节] 投屏时也是 0 字节，那是手机侧空心跳，不是信号。）

改法见下节：待命画面保活（2026-12-09，用户已批准）——`*` 不再发 control 0，
改推待命画面保活会话。

### 改法：待命画面保活（2026-12-09，用户已批准）

上面“`*` 后立刻待命重连”的推理是错的，2026-12-09 白天已证伪：
原作者版 SET 重进通，不是因为“会话先起来、SET 才有路”，而是因为原作者
`*` 后根本不关会话、一直推桌面视频——会话活着、视频在流，按键才继续透传。
我们之前“连上、不推视频、等 SET 帧”的待命，会话约 11 秒就被仪表掐掉，
SET 帧永远等不到（日志 3c04b213、83682143）。所以改成待命画面保活：

- `*` 不再发 control 0：`parkForSoftExit()` 只置 `softParked`，改推静态待命画面
  （`pumpStandbyCard`，5 FPS）；会话、心跳、视频循环都保持，仪表显示待命画面
  （深色底 + “按 SET 进入 CarPlay” + “极核 CarPlay”，现场画、无图片）。
  仪表按 SET（投屏进行中，0x10350 4208 经 ECSDK 透传）或 0x10490 切前台，
  或点 App 里“直接开始投屏”/“重新进入 CarPlay”，`beginCasting()` 切回 live
  视频并强制下一帧为关键帧。待命画面已显示时重复按 `*` 直接忽略。
- 开局待命（`zeehoStandbyMode` 或 `*` 后待命重连的 `forceStandby`）同样推待命画面：
  进入待命画面即视为已开始投屏，defer 的 control 1 在这里补发
  （`ensureMirrorStarted()`，复用 `restartMirror()`），再推画面。
- 编码：待命画面每次都经现有 `encode()` 重编码（不是缓存一帧复发），每帧强制关键帧
  （IDR-only，静态内容下 IDR 很小、零帧间依赖）；拉帧先全部消费掉再发一帧，
  避免仪表拉帧快于 5 FPS 时请求积压反压；仪表不拉帧时只等、不报错。
- 省电语义不变：待命画面仍算“没在投屏”（`isCasting` 为 false），
  30 分钟无 live 投屏仍自动停；会话在待命画面下死了，仍走
  `checkHealth` → `onZeehoStandbyFailure` 回退链（待命重连最多 3 次，之后回退探针）。
- 诊断日志：`进入待命画面保活（5 FPS）`、`待命画面首帧已发送`、
  `待命保活：会话仍活着，已 15/30/60 秒`（各记一次）、
  `待命画面：收到恢复，切回 live CarPlay 视频`。
- 待命等 SET / `*` 停放时，上下键（4176/4177）没有可翻的界面：
  只记日志，不转发成 CarPlay 上下曲，免得在待命画面上按上下键时后台乱切歌。
- 兜底：待命重连 3 次都失败才回退空闲监听探针；用户也可点
  「重新进入 CarPlay」手动重连。点「重新进入 CarPlay」或全停时，
  软退出标记（`softParkedAfterStar`）会清掉。
- 未验证：仪表认不认待命画面（会不会只认 CarPlay 画面、把静态卡当成断流掐掉）；
  待命画面下仪表按 SET 是发 0x10350 4208，还是只发 0x70 / 0x72；
  SET 按一次能不能进，还是要按两次（原作者版按了两次）。

### 测试步骤（朋友真机）

1. CarPlay 中按 `*`：确认仪表显示待命画面（“按 SET 进入 CarPlay”），
   不是原生主界面也不是二维码；手机 App 状态栏显示“已退出投屏（按 *）”，
   首页按钮变成“重新进入 CarPlay”。
2. 等 30 秒以上再按 SET：确认会话没掉（日志里应有
   “待命保活：会话仍活着，已 30 秒”），按 SET 直接回到 CarPlay，不用摸手机；
   日志里应有 `[* 退出] 仪表按了 SET，重新开始投屏` 和
   `待命画面：收到恢复，切回 live CarPlay 视频`；画面应立刻回来（关键帧）。
   如果按一次没反应，再按一次（原作者版按了两次）。
3. 待命画面上按上下键：确认日志里没有切歌，后台音乐没乱切。
4. 再按一次 `*` 退出，这次点手机上的「重新进入 CarPlay」，确认手动重连也行；
   待命画面已显示时再按一次 `*`，确认没反应、不刷日志。
5. `*` 退出后等久一点（1 分钟以上）再按 SET：确认待命画面还留着、SET 还能回来；
   如果回不来，把日志发回来，看是会话死了（应有待命重连日志）
   还是仪表掐了待命画面。

## 车机 Wi-Fi 丢失自停（2026-12-08，未真机验证）

日志 3b83b654 的教训：05:00 `*` 退出后，App 在后台活了 10 多个小时
（05:00 → 15:46），本地 CarPlay 会话一直跑（POST /feedback 每 2 秒一次），
静音保活还自己反复恢复（15:15、15:20 两次）——只等一个可能再也不来的探针。
必须有断电自停。

### 关键发现：车机 Wi-Fi 熄火后也不断（2026-12-08 晚）

朋友 17:52 截图：停车 2 个多小时后手机还连着 ZEEHO-b73faa。
查了 1.0.1 固件（`ae5i-firmware-capture/fs`）：

- Wi-Fi P2P 热点开机启动一次（`init.rc` 的 `startAp_p2pl` 是 oneshot，
  调 `nw_control --ebp2p / --ebp2pg`），之后**没有任何脚本、服务会关它**——
  关热点的命令（`--dbp2p / --dbap`）在固件里一次也没被调用。
- `easyconnect_config.xml`（1.0.1 改全屏的那个文件）里一行 Wi-Fi 都没有；
  仪表 Qt 主程序里也没有待命/休眠/关 Wi-Fi 的逻辑。
- 结论：**不是 1.0.1 改了 Wi-Fi 休眠——这套固件本来就没有 Wi-Fi 休眠。**
  熄火后仪表进待命（屏灭、Linux 还活着，给远程解锁/定位/App 留着），
  Wi-Fi 就一直开着。1.0.1 的改动（按键透传、全屏、60 帧）根本不碰 Wi-Fi/电源。
  没原厂包可对差，这是从 1.0.1 包内机制得出的结论，不是两版逐字节对比。
- 后果：只靠“手机离开车机 Wi-Fi”判断没在骑车**不够**——车停在家里、
  手机还在车边时，Wi-Fi 永远不断，App 会停一整晚。所以自停必须再加一条
  与 Wi-Fi 无关的触发条件（下面第 2 条）。

### 自停规则（两条，任一满足就全停）

1. **Wi-Fi 丢失 20 分钟**：连续 20 分钟没连上车机 Wi-Fi
   （既不在绑定 SSID 上，也不在 192.168.0.x 子网），记日志
   `[省电] 已 20 分钟没连上车机 Wi-Fi，自动停止接收`，调 `stop()` 全停
   （接收、探针、保活都停）。想再骑时手动点启动，或等蓝牙唤醒。
2. **30 分钟没有投屏**：连续 30 分钟没有在投屏（`*` 软退出停放、
   开局待命等 SET、探针空等、会话一直没连上），记日志
   `[省电] 已 30 分钟没有投屏，自动停止接收`，同样全停。
   判断依据是会话状态（`ZeehoOutput.isCasting`：会话在、没在待命等 SET、
   没被 `*` 停放），不靠 Wi-Fi。骑行中视频一直在流，不会误触发。
   注意：待命模式等 SET 超过 30 分钟也会停——想等更久只能重开 App 再等。
- 看门狗（`ReceiverViewController.startAutoStopWatchdog`）：`startReceiver` 里启动，
  每 30 秒查一次；`stop()` 里停掉。
- 20 分钟、30 分钟是定值（`wifiAbsentTimeoutSeconds = 1200`、
  `idleTimeoutSeconds = 1800`），想改时长只改这两处。
  最初是 5/10 分钟，2026-12-08 晚按送外卖改长：朋友离车送餐可能 10 分钟，
  5/10 分钟会在送餐途中就停掉；20/30 分钟留一倍余量，相对之前整晚不关，
  半小时的后台耗电可忽略。

### 停掉后回来自动连（送外卖回车时）

- 自停本身不设“用户已退出”抑制（`zeehoUserExitedCasting` 只在按 `*` 时设），
  `stop()` 也不拆蓝牙唤醒——蓝牙唤醒一直留着。
- 回来时：手机重新连上车机蓝牙 CFMOTO-1332；只要断开超过 30 秒就算新的一程，
  唤醒时会清掉 `*` 的抑制，等 Wi-Fi（最多 15 秒）后自动启动投屏，不用摸手机。
- 前提：App 里开着“车机蓝牙自动唤醒”，且绑了 CFMOTO-1332；App 不能是被手动划掉的
  （划掉后蓝牙唤醒要重开一次 App 才恢复，快捷指令自动化可兜底）。
  这条回连路径还没真机验证过：建议先测一次——停掉 App、走开 1 分钟、回来，
  看 CarPlay 是不是自己起来了。

## 待命画面下按 BACK 回原生设置（2026-12-09，用户已批准，未真机验证）

- 目标：骑车时手机放口袋里，全程只用车把按键——`*` → 待命画面 → BACK 回原生主界面
  → 下×4 进设置调动能回收 → 上×4 回导航 → SET 回 CarPlay，不碰手机。
  报告：`~/workspace/ae5i-firmware-capture/work/native-settings-access.md`。
- 改法（只改 App，不改固件）：
  1. 待命画面下按 BACK = 回家：发 `0x20590 {"control": 0}`，仪表约 1 秒后关会话、
     回原生主界面。投屏态 BACK 仍是 CarPlay 返回键，不动。两路 BACK 帧都拦截
     （`0x10350` 1044 和 `0x20` type-4 `0x0414`），`goHome()` 内有锁，只执行一次。
  2. control 0 后进回家访问模式：后台 PXC 握手循环维持连接，只握手、不发 control 1、
     不推视频、不推待命画面；仪表约 11 秒掐一次会话，死后自动重连，无限循环。
     重连不会把用户从设置页拉走（`[0x748]==2` 劫持只发生在导航页，设置页是 13）。
     看门狗不变：回家访问计为无投屏，30 分钟无 live 投屏仍自动停。
  3. 恢复靠持续拉帧检测：原生 SET 本地处理、不发 `0x10350` 4208，手机靠仪表开始拉
     视频帧 `0x72` / 重复媒体启动 `0x70` 判断用户按了 SET；必须持续拉帧
     （≥3 次、首尾跨 ≥0.2 秒、2 秒窗口内）或 `0x70` 重发后有拉帧跟进，才切回 live。
     单次可读事件、单个 `0x70` 都不恢复。构建 39 的恢复触发（SET 4208、`0x10490`）
     和待命画面保活原样保留。
- 诊断日志（`[回家]` / `[回家访问]` 前缀，与待命画面的 `[待命画面]` / `[* 退出]` 区分）：
  每次会话的握手、首次 `0x72` 拉帧时间、每次 `0x70` 到达时间（进入 home-wait 后第几秒、
  第几次）、重连轮数。用来确认 SET 信号到底是 `0x72` 还是 `0x70`。
- 兜底：control 0 已发 5 秒会话仍在（仪表没按预期关会话），主动断开进握手循环；
  握手循环重连启动失败（Wi-Fi 掉了等）回空闲监听探针；Wi-Fi 切换重启时保留回家访问状态。
- 能耗不在设置页，在“我的 ZEEHO”页（侧栏第 4 项）；蓝牙改参不可行（ZYNPG 里无写设置命令）。

### 测试步骤（朋友真机，需先重装新构建的 IPA——原作者 App 和我们的 App 刚被删了）

1. 重装新 IPA，连上车机 Wi-Fi，正常投屏。
2. 按 `*` → 待命画面（蓝底“按 SET 进入 CarPlay”）；再按 BACK → 应回原生主界面。
3. 下×4 进设置，调动能回收（关闭/标准/增强任选一档），上×4 回导航，按 SET → 应回 CarPlay。
   全程不碰手机。SET 若正好落在重连间隙没反应，等 1–2 秒再按一次。
4. 设置页停留 2 分钟：期间握手循环应每约 11 秒掐断重连一次，日志里 `[回家访问]` 轮数
   递增，设置页不被拉走、不弹窗。
5. 导出诊断日志：确认首次 `0x72` 拉帧时间和 `0x70` 到达时间，回答 SET 信号是哪个。

### 构建 41 实测（2026-12-09 19:28，日志 `CarWithin-diagnostics-c799bfad.txt`）

- 通的：扫码直连、投屏（22.2 FPS）、`*` → 待命画面、BACK（`0x20` 0x0414）→ control 0 →
  第 1 轮重连握手约 1 秒完成，进 home-wait（不推视频、不发 control 1）。
- 断的：第 1 轮会话 19:28:56 被仪表约 10 秒掐断后没有第 2 轮，App 停在原地直到
  19:29:27 停止。原因：重连出的新会话 `homeWaitRequested` 仍是 false（只在
  `goHome()` 里置位），死后走了“输出失败”分支，没调 `onHomeWaitFailure`。
  修复（构建 42，本地未推）：`Session.init` 里 `homeWaitRequested = homeWaitMode`。
- SET 信号仍没抓到：进 home-wait 后 0.1 秒来了一次 `0x72` 拉帧，之后再没有拉帧，
  `0x70` 每轮都到（纠正：先前“0x70 重复也没有”是 grep 漏检——直接读日志确认 `媒体通道 0x0070` 每轮都有）；
  单次拉帧是握手后仪表的一次探针。
  下次需朋友在原生主界面按 SET 时看有没有连续拉帧 / `0x70`。
- 另：待命画面实际 12.1 FPS（目标 5）是计量假象（构建 39 已确认），不用管；
  `*` 后有一次 H.264 压缩失败 -12905，自动恢复了，不影响。

### 构建 42 实测（2026-12-09 20:18–20:20，日志 `CarWithin-diagnostics-48c7ccc9.txt`，含旧构建 41 部分）

- 修复实测通过：BACK 回家后握手循环第 1–7 轮，每约 10–11 秒重连一轮，轮数一直递增，
  不再断在原地。20:20:36 第 7 轮握手中朋友自己停了 App（“后台保持已关闭”），不是故障；
  本次 home-wait 共约 63 秒，不到 2 分钟。
- SET 信号仍没抓到：每轮进 home-wait 后 0.0–0.1 秒只来一次 `0x72` 拉帧，之后再无拉帧；
  `0x70` 每轮都到（纠正：先前“0x70 一次也没有”是 grep 漏检——`媒体通道 0x0070` 在
  20:19:33、20:19:43、20:19:54、20:20:05、20:20:15、20:20:26 各出现一次，0x10 媒体配置
  每轮也都有）；`0x10350` 按键帧在 BACK 之后一条也没有（原生导航键仪表本地处理，
  本来就不会发给手机）。单次拉帧像是握手后仪表的一次探针。
- 机制研究（2026-12-09 20:26–21:10，报告 `work/set-return-mechanism.md`）：仪表每轮 home-wait
  都会自己启动镜像（仪表驱动路 OnPhoneAppInfoHandler，因手机回 `supportFunction: 128` 未置
  bit 0x40000000 而触发：0x10+0x70，手机回 0x71，DataService 已跑），只等一帧来消费——拉帧是
  ack 驱动，手机不推视频就不再拉；约 10 秒掐会话针对无视频流，不是镜像未启动。真正断掉的是
  镜像状态上报链：`onMirrorStatus(1)` 从不报给主界面模块，`[0x71c]` 到不了 4（置 4 的唯一来源
  是 `OnMirrorStatusHandler` 的 status==1），所以屏上一直是二维码、SET 本来就没用。
- 路径排序：路 A 第一——固件补丁让 SET 在二维码屏也启动投屏活动（1 字节补丁 0xb22ee，
  须备车验证；最大不确定点是活动启动后有无手机可识别的新信号，镜像已启动时 `startMirror`
  走 configMirror 路，不重发 0x70、不新建 DataService）；路 C 第二——home-wait 里回应 0x72
  探针推一帧探路+保活，低风险，先验证 ack 续拉和 `[0x71c]` 是否变 4，单独不能完成按 SET 回
  CarPlay；路 B 不推荐——手机发 control 1，无法感知用户何时调完设置，会提前把人拉走。
  建议顺序：先路 C 实测，再路 A 备车验证。

### 构建 43：路 C 探针（2026-12-09 20:51，用户点头“先做路 C”）

- 改动（`App/ZeehoOutput.swift`，相对构建 42）：`homeWaitLoop(size:)` 里回应拉帧推一帧待命画面
  （复用待命卡编码，IDR-only，≤5 FPS，1:1 应答；节流中不消费请求，避免读了请求却不给帧）。
  探路期间不以“持续拉帧”恢复——拉帧是我们喂出来的，恢复会发 control 1 把设置页用户拉走；
  只认重复 0x70 后有拉帧跟进。日志：首帧记“[探针] 回应拉帧，推一帧待命画面”，每 10 次拉帧
  记“[探针] 拉帧持续中：已收 X 次，回应 Y 帧”。
- 验证三件事：拉帧会不会续上（ack 驱动）、会话会不会活过约 11 秒、[0x71c] 会不会变 4（屏上出 SET 入口）。
  注意：若 [0x71c] 变 4，`slot_SetECActivieState(4)` 会自动拉起投屏活动，可能把设置页用户切走——
  实测须以屏上表现核对。
- 构建 43 本身不负责“按 SET 回 CarPlay”：探针不恢复 live；若屏上出现 SET 入口、朋友按 SET 后
  活动启动，手机侧目前没有可识别的触发信号（configMirror 路不重发 0x70），下个构建再接。

### 构建 43 实测（2026-12-09 22:33，日志 `CarWithin-diagnostics-5b8c8192.txt`）——无结论，证据被刷屏冲掉

- 日志 5209 行里前 5092 行全是同一行：“[探针] 拉帧读取失败（已忽略）：等待视频拉帧请求：
  仪表会话已关闭”，22:33:34–35 约 1 秒内刷了 5092 行。诊断日志上限 512 KB（`LocalDiagnosticLog`，
  满了轮转到 previous.log），刷屏把投屏、`*`、BACK、第 1–2 轮的全部记录都挤没了；全文件里
  一条“[探针] 回应拉帧”/“首次拉帧”都没有，探针到底有没有发出过一帧，无法判定。
- 刷屏机制（已定位）：视频通道 EOF 后 `recv` 返回 0 → `TailingError.closed`；但 `readable()` 用
  `poll(POLLIN)`，EOF 的 socket 永远“可读”；`checkHealth()` 只看连接级 closed/failure 标志，
  视频通道单独 EOF 不置位，所以一直“健康”。`pumpProbeFrame` 读失败 → 记日志 → 返回 0 →
  循环继续，约 5000 次/秒。约 1 秒后会话彻底关闭才退出，第 3 轮重连握手开始。
- 尾部（22:33:42–49）是一段正常直播（22.5 FPS，63 MB，朋友 22:33:49 自己停了 App），不是探针证据。
- 结论：路 C 三个问题一个都没验证到。先修刷屏 bug（构建 44）再重测。

### 构建 44：修探针刷屏 bug（2026-12-09 22:xx，用户未单独点头——修的是构建 43 引入的 bug，重测的前提）

- 改动（`App/ZeehoOutput.swift`，相对构建 43）：新增 `isSessionClosed(_:)`（.closed 本身或包在
  .channel 里的 .closed）；`pumpProbeFrame` 读/写失败先判 closed → 直接抛出去走重连（不再记日志
  返回 0），其它失败（超时等）记日志节流（1 秒一行）+ 睡 0.5 秒；`homeWaitLoop` 的读失败 catch
  同样先判 closed → 抛；`pumpStandbyCard` 的拉帧消费 catch 同样先判 closed → 抛（同款隐患）。
  超时不是致命错：会话可能只是安静（没拉帧），要继续等，仪表约 11 秒掐断后自然重连。

### 构建 45：画中画默认改为关闭（2026-12-09 23:xx）

- 用户每次新版都卸载重装（UserDefaults 全清），所以默认值就是实际值；之前默认是“离开 App 时”
  （timing 1），每次重装都要手动关。
- 改动（`App/ReceiverViewController.swift` 一处）：`pictureInPictureEnabled` 的默认值 `true` → `false`，
  新安装时 `pictureInPictureTiming` 回落为 0（关闭），自动画中画不再开；手动点 App 里的“画中画”
  按钮仍可用，设置里也可再改回“离开 App 时”/“出画面后立即”。
- 老版本已存过 `pictureInPictureEnabled=true` 的仍走迁移（timing 1），不强制改；但用户每次都卸载，
  所以实际每次都是新默认值。

### 构建 45 实测（2026-12-10 01:27–01:29，日志 `CarWithin-diagnostics-2bbba0ca.txt`）——探针技术上通了，但路 C 走不通

- 开头两次连接失败（01:27:26、01:27:37）：PXC 握手+媒体协商都过了，iOS 一直连不上 7000，
  9 秒/6 秒后会话关闭——老毛病仪表卡死；重启后 01:28:20 连上，直播 23.2 FPS。
- 探针三问答了两问：回家访问第 1 轮（01:28:40）首帧 0.0 秒就到，拉帧持续：10→80 次/79 帧，
  约 18 秒，会话活过 11 秒掐断线——拉帧是 ack 驱动、推帧能保活，都证实了；第 2 轮（01:29:04）
  同样 30 次拉帧。构建 44 的刷屏修好了，日志干净。
- 但致命问题：BACK 回主界面后 1 秒（01:28:39→40，第一帧探针画面一发出去），仪表就切回
  投屏画面（黑底待命画面），主界面待不住——推视频本身就会把仪表拉回投屏画面。朋友随后
  连按 BACK 约 5 次（01:28:46–55，0x20 通道 1044 回声）、SET 约 9 次（01:28:56–59），
  都没用；`*`（01:28:59）进待命、SET（01:29:00）才回 live。路 C 保住了会话，丢了“待在设置里”。
- 新发现：推视频时原生 SET 会透传到手机（01:28:56–59 共约 9 次 0x10350 4208 到达），
  但 home-wait 不处理 SET，所以全被忽略；不推视频时（构建 42）SET 根本不到手机。
  透传的前提是 EC 状态 4（有视频在流），和固件分析一致。
- 第二次 BACK 回家（01:29:14）后重连退化：第 1 轮同秒就死，第 2–7 轮只连上 CarPlay 控制（7000），
  PXC 媒体（10711/0x70）一次都没来，探针一次没跑，每轮约 6–7 秒死；第 8–23 轮在 01:29:48–50
  两秒内连死 16 次（有的在 iAP2 认证阶段就死），01:29:28 还出现“端口 7000 已被占用”改走 63462。
  朋友 01:29:50 停了 App。重连循环没有退避，仪表不响应时会空转猛冲——下个构建无论走哪条路都该修。
- 结论：路 C 技术验证通过，但和目标冲突——想待在原生设置里就不能推视频，不推视频会话
  11 秒就死。只剩路 A（固件补丁，二维码屏按 SET 直接启动投屏活动，备车仪表先验）能同时满足
  两头；或退回构建 42 行为（主界面能待住，但 SET 回不来）。

### 构建 46：home-wait 里补发 control 1（路 P），探针关闭（2026-12-10 01:44，用户点头“先试构建 46”）

- 背景纠正：用户问“原作者为什么可以，固件也是一样的”。核对后结论是路 A 不是唯一路——
  原作者的 App 是手机发 control 1（路 P）启动镜像，走状态上报链、[0x71c] 变 4，屏上显示
  “按 SET 进入投屏界面”，按 SET 是固件原厂行为；作者 05:03 照片证实会话能在 SET 入口屏上
  活几分钟、不用推视频。fork 是让仪表自己启动镜像（路 D），镜像启动了但状态 1 从不上报，
  [0x71c] 一直不是 4，屏上一直是二维码。fork 之前 home-wait 故意不发 control 1（defer），
  构建 37 只证实了“不发也一样 11 秒被掐”，没验过 control 1 对 [0x71c] 的影响。
- 改动（`App/ZeehoOutput.swift`）：
  - home-wait 入口：握手完成后立刻 `connection.restartMirror()` 补发 control 1（每轮一次），
    日志 `[回家访问] 已补发 control 1（路 P），等仪表上报状态 4（屏上出 SET 入口）`；失败只记
    日志、不中断本轮（会话真死了由 checkHealth 发现）。恢复时 beginCasting 仍按原逻辑补发
    control 1（mirrorDeferred 未动），不改已验证的恢复路径。
  - 探针关闭：`homeWaitProbeEnabled = false`（开关留着，代码不动）。homeWaitLoop 只看、不读、
    不回应拉帧——拉帧请求留在 socket 里；首次拉帧记一次，每 10 秒记一次存活
    `[回家访问] 等待中：已等 X 秒（control 1 已发、探针关闭）`。恢复判定不变：只认重复 0x70
    后有拉帧跟进；SET 键帧在 home-wait 里不触发恢复（设置页里 SET 是本地确认键，见下）。
  - 注意：握手时仪表已自己发 0x10+0x70 启动过镜像（路 D），所以这次 control 1 走 configMirror
    分支——状态 1 报不报、[0x71c] 变不变 4，是本次实测要回答的问题。0x10 重复出现已有
    `[诊断] 媒体通道 0x0010` 日志，不用另加回调。
- 改动（`App/ReceiverViewController.swift`）：重连退避——上轮活不到 2 秒就死时，等满 2 秒再起
  下一轮（主队列 asyncAfter，期间回投屏/停 App 会跳过）；正常约 11 秒一轮的不受影响。修构建 45
  实测后半段 2 秒内连死 16 轮的空转猛冲。
- 待实测（朋友）：重装 → 正常投屏一次 → `*` → BACK 回家 → 看屏：是二维码还是“按 SET 进入
  投屏界面”？待 2 分钟：会话活过 11 秒了吗（日志里“等待中”读数）？若出 SET 入口：下×4 进设置、
  调动能回收、待一会儿、上×4 回导航、按 SET，看能不能回 live，并导出日志。日志里查：
  `[回家访问] 已补发 control 1`、重复 0x70、重复 0x10（`[诊断] 媒体通道 0x0010`）、
  视频通道重连——按 SET 后出现的新信号就是恢复触发器。
- 若 control 1 翻不动状态 4（屏上还是二维码、会话仍 11 秒死），路 P 不通，退回路 A 固件补丁
  （复位方案分析在后台继续跑）；若翻动了但按 SET 后手机收不到恢复信号，下一步按日志里出现
  的新信号接恢复触发器。
- 编译成功 2026-12-10 01:51 PST：产物 CarWithin-AE5i-unsigned-r46-cf2c42f，2,288,239 字节
  （约 2.18 MB），SHA-256 290389bd26c86e311a0e85baaf67a089dce06217dd073903ba61a794d1fcf744
  （产物名/大小/SHA 用 API 的 digest 字段核对过一致）；待朋友实测。
- 构建 46 实测（2026-12-10 04:13–04:16，日志 `CarWithin-diagnostics-c8636634.txt`，2461 行）——
  路 P（0x10/0x70 之后补发 control 1）不通：
  - 全程 3 个会话：会话 1（04:13:52–04:14:00，首帧后 8 秒被停）、会话 2（04:14:01–04:15:21，
    live 23 FPS）、home-wait 第 1–22 轮（04:15:21–04:16:32）。会话 1 04:14:00“后台保持已关闭/
    CarPlay 接收已停止”后会话 2 立即重起，原因未确认（朋友手动停/重进的可能大）。
  - `*`→待命→SET 恢复→BACK 回家这条线本身通的：04:15:12、04:15:15、04:15:20 三次 `*` 进待命
    画面，SET 两次切回 live，04:15:21 待命画面下 BACK 发 control 0 回原生主界面。
  - 第 1 轮（04:15:21–32）：握手全通，04:15:22 补发 control 1（全日志仅此一次），0x72 首拉帧
    0.0 秒到，10 秒存活日志后仪表在 04:15:32 掐断。屏上仍是二维码（用户确认），SET 入口没出。
    结论：0x10/0x70 之后、configMirror 路上补发的 control 1 翻不动 [0x71c]→4。
  - 第 2 轮（04:15:32，同秒死）：PXC 回连了（10922×2、0x10010、0x20000 都有），但媒体 0x10
    再没来，死在握手里，没进 home-wait、没再发 control 1。
  - 第 3–22 轮：仪表再没回连过 10922（全日志 10922 回连只在第 1、2 轮各 2 次），每轮手机侧
    CarPlay 会话照常重起（新 RTSP SETUP）——这就是用户看到的“小窗口 CarPlay 一直在刷新”：
    本地会话一遍遍重建，仪表侧 PXC 早死了。第 22 轮后朋友 04:16:32 停了 App。
    重测前必须先给仪表断电重启（疑似第 1 轮掐断后仪表 PXC 卡住不再发起回连）。
  - home-wait 期间零个 SET 4208 键帧、零个重复 0x70（第 1 轮初次 0x70 之后再没来过）——
    原生 SET 本地消费、不发键帧，再次证实；恢复信号无从谈起。
  - 退避 bug（构建 46 引入，我的错）：`lastHomeWaitRoundStartedAt` 只在进入 home-wait
    （handleZeehoHomeWait(true)）时刷新；没进来的轮次死时用的是第 1 轮的旧时间戳，算出来
    “活了约 10 秒”≥2 秒，于是直接重连——全日志零次“等 X 秒再重连”。修法：轮次启动时
    （startNextHomeWaitRound）就刷新时间戳，而不是只在进入时刷新。
  - 附带确认（非构建 46 回归）：04:14:06–11 旋钮下/上+SET 选了 CarPlay 主屏的车辆按钮，
    04:14:15/16/17/27/28 五次 requestUI“点按了 CarWithin 车辆按钮”，手机 App 被拉到前台
    显示设置页（用户截图 04:19）。这是 fork 固有设计（CarPlay 主屏车辆按钮 → requestUI →
    onCarUIRequested → 拉起手机 App），BACK 键本身只是 CarPlay 内返回；04:14:13–56 的
    aux 0x20 BACK（0x0414）是车把 BACK 按键事件。04:21 截图“正在显示 CarPlay”+“仪表连接
    超时”是同一分裂：手机侧本地 CarPlay 会话每轮都起来，小窗口自然一直在刷新，仪表侧 PXC
    死了——“正在显示”只代表手机，不代表仪表。
  - 下一步（未点头）：构建 47——home-wait 里不 defer，0x20000 一到就发 control 1（原作者
    顺序，先于 0x10），探针仍关；同时修退避计时点；重测前仪表断电重启。若 47 也翻不动，
    路 P 彻底死，改走抓包（Surge + ZYNPG_JH，看原作者线上顺序与仪表收到 control 1 后的
    首回包）或路 A 固件补丁（方案 B-主）。
- 路 A 复位方案设计完成 2026-12-10 02:07（报告 work/route-a/reset-design.md，反汇编分析，未改文件未刷机）：核心纠正——方案 A 不是主方案。`showEasyConnect` 本来每次调用都重启投屏（与模块态无关）；闪退发生在它之前（`initModule` 构造 widget → `initWidget` 读残留态 6 → `activeStateChanged(6)` → 退出），所以方案 A 只能把态洗成 2、用户要按两次 SET。推荐主方案 B-主（CF.so）：`initWidget` 的 0x415dc 处把读到的 6 钳制为 0 再调 `activeStateChanged`（等长替换 + 14 字节空洞 0x350c8，未用 PLT 存根 downloadSignal），一次 SET 即进，BACK 的态 6→退出路径不受影响；不能直接 NOP 掉态 6 分支（会破坏 BACK 回家）。方案 A 字节也已定（module.so 0x1d6d0 跳 22 字节空洞 0x13c68，调 Entereasyconnect），但只作备选。框架活动启动时不调 Activate(true)（onStart/onStop 是空函数）；残留态最可能是 6（[推断]，若实际是 -3/-2 则无需任何补丁）。另纠正 OK_ENTRY_PATCH.md 一处：Activate(false) 调的是 ruleTriggerActivity(true,2)，不是 (true,1)。手机侧信号[推断]：重进后 0x72 拉帧由偶发探测变持续拉流，但阈值需备车实测。路 A 仍是备选，等构建 46 实测结果。

### 构建 47：home-wait 里 0x20000 一到就发 control 1（原作者顺序），修退避计时（2026-12-10 05:03，用户点头推送）

- 背景：Surge 抓包已死。朋友 04:51 实抓 58.5 秒（扫码进桌面、退出、等待、再进入，流程
  确实走了），导出的 `2026-12-10-045100.pcap`（122,437 字节，380 个包）里一个投屏包都
  没有——0 个包碰 192.168.0.x，0 个包在 10922/10711/10710/10930/7000 上，全是后台上网
  流量（443 + DNS，走 Surge 隧道地址 198.18.0.1）。结论：Surge 的 Raw L3 抓包只看进 VPN
  隧道的流量，手机↔车机走车机 Wi-Fi 直连、不进隧道；重抓也没用。三个抓包问题（control 1
  与 0x10/0x70 的线上顺序、仪表收到 control 1 后的首回包、按 SET 瞬间的新命令）仍无答案，
  改由构建 47 直接验证。
- 改动（3 处，相对构建 46）：
  1. `App/ZeehoOutput.swift`：`deferMirrorStart: standbyMode || homeWaitMode` →
     `deferMirrorStart: standbyMode`。home-wait 会话不再 defer，0x20000 分支直接调
     `startZeehoMirror` 发 control 1（identifier 6），先于辅通道 0x10/0x70——原作者顺序。
     开局待命（`*` 后）仍 defer，control 1 由待命画面入口补发，不动。
  2. `App/ZeehoOutput.swift`：home-wait 入口删掉构建 46 的 `restartMirror()` 事后补发。
     删的依据：`TailingConnection.start()` 要等 `reverseControl != nil` 才返回，而
     `reverseControl` 只在 0x20000 分支里置位——到入口时 control 1 一定已发过，再发就是
     重复（作者只发一次）。`mirrorDeferred` 不动：SET 恢复时 `beginCasting()` 仍会重发
     control 1（已验证过的恢复路径）。
  3. `App/ReceiverViewController.swift`：`startNextHomeWaitRound` 开头刷新
     `lastHomeWaitRoundStartedAt`（修构建 46 的退避 bug：原来只在进入 home-wait 时刷新，
     没进来的轮次拿旧时间戳算“活了约 10 秒”，退避全程零次生效）。
- 探针仍关（`homeWaitProbeEnabled = false`），干净测试。
- 实测（2026-12-10 05:35–05:37，日志 `CarWithin-diagnostics-8a3693ec.txt`，499 行）——**长按 BACK 路线走通，home-wait 就此退役**：朋友没走 `*` 待命 → BACK 这套，改用直播 CarPlay 时**长按 BACK** 退原生、调设置、按 SET 回 CarPlay，全程走通。会话 05:35:29–05:37:03 连续存活约 94 秒，直播约 22–23 FPS、内存 29–41 MB；全程未发 control 0、无 home-wait、无重连、无 11 秒掐断。机制对照：NinebotDash 日志 + 视频已证实，长按 BACK 是仪表原生退回主界面（短按 BACK 才是转发给手机的 CarPlay 内返回），手机侧不发 control 0，会话活着、视频继续推，SET 一按就回来——和 NinebotDash 主题↔原生切换同一套。注意：本次是全新会话（control 1 本就在 0x20000 发），构建 47 的 home-wait control 1 时机问题**未验证、也不再需要验证**。附带：短按 BACK 仍反复触发 CarPlay 车辆按钮拉起手机设置（05:35:45–05:36:53 多次 requestUI），已知行为未改；App 切后台时 VideoToolbox -12903 解码失败三次，均自动关键帧恢复（80–1000 ms）。

### 构建 48：车辆按钮默认关闭，`*` 短按改接听/挂断（2026-12-10 05:46–05:56，用户点头）

- 背景：构建 47 实测（日志 `CarWithin-diagnostics-8a3693ec.txt`）里短按 BACK 九次触发 requestUI，把手机 App 拉到前台打开设置页。原因：BACK 映射本身没错（`.back`），但 CarPlay 主屏顶层按 BACK 会激活车辆按钮（OEM 图标，`enhancedRequestCarUI`），iOS 发 requestUI，`onCarUIRequested` 拉起设置页。骑车时手机在口袋里，这个按钮只有坏处（还会引起 VideoToolbox -12903 解码失败、关键帧恢复）。另：长按 BACK 回原生已实测走通，`*` 短按的退出投屏（待命画面）不再需要；用户先说短按改 Siri，后发截图定稿为短按接听/挂断、双击播放/暂停、长按 Siri（骑车时手机在口袋里，短按接听/挂断最实用）。
- 改动（4 处）：
  1. `App/ReceiverViewController.swift`：`carButtonSwitch.isOn` 默认 `true` → `false`（附注释）。新装默认不显示车辆按钮，`config.oemIconPNG` 为空，CarPlay 主屏上没有这个按钮，BACK 触发不了 requestUI。老版本已存过 `carButton=true` 的仍显示，不强制改；设置 → 车辆 → 显示车辆按钮可随时再打开，下次启动 CarPlay 生效。
  2. `App/ZeehoKeyTranslator.swift`：`*` 短按默认 `.exitCasting` → `.hookSwitch`（附注释，含字段注释与文件头注释）。短按改成接听/挂断电话（走电话 HID，`media.pressHID`）；双击仍是播放/暂停，长按仍是 Siri。点按后等 280ms 双击窗口再发接听/挂断，按住 450ms 直接出 Siri。老版本已存过键位映射的不受影响（每次卸载重装默认值就是实际值）。待命画面本身不动（App 内待命开关仍可进），只是 `*` 不再是进入待命的键。
  3. `App/CarPlayControls.swift`：`exitCasting` 的注释去掉“`*` 短按”说法（已不是短按默认），纯注释改动。
  4. 扫掉残留注释（纯注释，无行为变化）：`App/ZeehoKeyTranslator.swift` 的 init 参数注释与 `handleCustomLeftButton` 注释还写着“短按退出投屏”；`App/NativeReceiver.swift` 的 `onExitCastingRequested` 注释与 `press()` 拦截注释同理。`exitCasting` 本身保留（设置里仍可选），待命画面与 home-wait 也不删（App 内待命开关仍可进）——构建 48 只改默认，不动结构。
- 待朋友实测：装构建 48，进 CarPlay，短按 BACK 应只做 CarPlay 内返回，不再拉起手机设置页；短按 `*` 应接听/挂断电话（来电时接听，通话中挂断），长按 `*` 仍唤醒 Siri。
- 状态：已推 2026-12-10（commit 7e70292）；CI 运行 #48 成功（run ID 48562870954）：产物 CarWithin-AE5i-unsigned-r48-7e70292，2,288,474 字节（约 2.18 MB），SHA-256 c3538e79e61504ddb90a1a7e39b30ba6532fae15410ce2686c02974ba2888579（artifacts API digest 核实）；待朋友实测。

### Native 风格重构（2026-12-10 晚，用户指定）

- 风格来源：https://stringers.io/styles/cards/native.md（Native，iOS 当代自带风：暖白画布 + 顶部冷雾与暖光、磨砂玻璃面板、系统字体、特大中等字重数字、一处琥珀色）；参考图 https://stringers.io/styles/refs/native.jpg（四屏日光应用）。
- `DESIGN.md`（项目根目录）：风格的提炼版（非原文转载，含完整 token 数值与本项目落点表）。
- `App/DesignTokens.swift`（新建，统一 token）：颜色（浅/深动态）、字号、圆角（8/24/26/28）、间距、玻璃面板、主/次按钮、44pt 工具栏圆钮、透明顶栏、氛围背景（冷雾 + 暖光）、列表分组玻璃底、0.5pt 细线；另含 SwiftUI 颜色与按钮样式。
- 主屏（ReceiverViewController）：画布暖白 + 氛围背景；顶栏透明，设置钮改 44pt 玻璃圆；标题 34pt 粗；状态点与图标改琥珀；hero 面板与连接卡片改 26pt 玻璃；启动按钮改唯一主按钮（glow 填充、墨字）；扫码/全屏等改主/次胶囊；日志改 well 底 24pt 圆角；控制条改玻璃胶囊墨字形；设置页改大标题 + 透明顶栏。
- 设置页（SettingsUI）：彩色图标块改裸字形 ink-2；insetGrouped 改 plain + 画布 + 氛围底；每组一块 26pt 玻璃面板，行 54/66pt，分隔线左缩进 60pt，行尾值等宽数字；分组头 15/600 ink-2；删除红改 error 色；无图标动作行改墨字。
- 次要界面已改完并核对：SupportViews、AppReleaseViews、BMS 各视图、扫码、字段顺序，同一套 token；12 个文件相对 fork/main 共 +1086/-221 行；grep 已确认 12 个文件无 systemBlue/Green/Orange/Teal/Purple、grouped 背景、insetGrouped 残留。AppReleaseViews 的描边按钮并入玻璃胶囊次按钮（规范无描边按钮）；BMS 趋势图注“蓝线”改“琥珀线”。
- 未改行为：全部按钮、开关、菜单、扫码、投屏、日志、画中画、按键映射的触发与数据流原样保留。车机内 CarPlay 车辆按钮图标（蓝渐变）不在手机界面改动范围内，未动。
- 状态：已推 2026-12-10（commit 1a3724b）；CI 成功（run ID 48697663718）：产物 CarWithin-AE5i-unsigned-r49-1a3724b，2,299,501 字节（约 2.19 MB），SHA-256 db1f5bbea56ace38c639880c3e76df04e547716b869c8e3ed9c57b5bd3ee5078（artifacts API digest 核实）。
- 构建 49 实测（2026-12-10 19:02–19:08，日志 `CarWithin-diagnostics-7a2db8df.txt`）：正常使用、按键穿透、返回主菜单都没问题；但朋友送外卖离车后回来不会重连——19:07:28 会话因 Wi-Fi 超出范围死掉（输出失败：等待视频拉帧请求超时），之后 70 秒无任何重连尝试，见构建 50。同一份 App 运行的长日志 `CarWithin-diagnostics-0a0275f9.txt`（19:02:52–19:56:32）另有一场 19:38:03–19:56:32 的会话：视频连续推了 18.5 分钟（每 5 秒一条 FPS 统计，约 50 FPS，零断档，内存约 64 MB），19:56:32 才手动停——证明长按 BACK 退原生、几分钟后按 SET 回来能通，是因为会话根本没断过（视频一直推，约 10 秒掐会话的超时不触发；BACK 和 SET 都是仪表本地处理，日志里没有任何按键帧）。19:29–19:34 朋友在 fork 里连开了 4 次蓝牙扫描（构建 49 只认 CFMOTO-，b73faa 扫不出来），这是构建 51 要修的。

### 构建 50：离车回来自动重连（2026-12-10 晚，日志 7a2db8df 驱动；已推 2026-12-10，commit d7f6b48；CI 成功，运行 #50 run 48706224568；产物 CarWithin-AE5i-unsigned-r50-d7f6b48，2,301,068 字节，SHA-256 f0339daf3c4c20d753cfebfc5363d17432415b30096e05bafbcb489ab95ce762，已核实）

- 原因（已从日志 + 代码确认，三处）：
  1. 正常投屏中会话死掉没有重连路：`ZeehoOutput` 输出循环 catch 里回家访问走无限握手、` * ` 停放走待命重连/探针，正常模式只记日志就收尾；界面还显示“运行中”，成僵尸态。`watchStartupAddress` 只看启动后 45 秒、有画面就退出，回来时没人看 Wi-Fi。
  2. 探针的“消失重现”规则在离车场景下永远不成立：手机走远只剩 5G 时本机 Wi-Fi 地址是 nil，`checkExitedIdleProbe` 直接 return、不计 streak，回来时 streak 是 0。
  3. 蓝牙唤醒也没兜住：日志里零行蓝牙——开关默认关、每次重装设置全清，朋友装构建 49 后没重开也没重绑 CFMOTO-1332；而且就算开了，`handleBLEWake` 见 `running` 就直接拒（僵尸态 running 仍是 true）。
- 改动（3 个文件，相对 fork/main 构建 49 后 +44/-10 行）：
  1. `App/ZeehoOutput.swift`：新增 `onOutputFailure` 回调；输出循环 catch 里正常模式（非回家访问、非停放、active）调它；`start` 与 `Session.init` 透传。
  2. `App/NativeReceiver.swift`：新增 `var onZeehoOutputFailure`，主队列转发。
  3. `App/ReceiverViewController.swift`：接上后进空闲监听探针（`enterExitedIdleListening`）+ 状态“连接已断开，回来后自动重连”；探针里本机无 Wi-Fi 地址也算一次“消失”（streak++），回来握手成功就 `startReceiver(automatic: true)`；`handleBLEWake` 在 `exitedIdle` 时不再被 `running` 挡住（等 Wi-Fi 的两处 guard 同改）。
- 不变：看门狗 20 分钟没 Wi-Fi / 30 分钟没投屏自停仍兜底（离车超 20 分钟就全停，回来靠蓝牙唤醒——前提是开着开关且绑了 CFMOTO-1332）；`*` 停放、回家访问、探针“消失重现”的原有规则不动；仪表一直在线时的瞬断仍靠手动重进（探针不误触发）。
- 待朋友实测：装构建 50，投屏后离车送一单（约 10 分钟），回来不碰手机，看 CarPlay 是否自己回来；导出日志确认有没有“[重连] 会话已断开，进空闲监听等仪表回来自动重连”和“仪表重新就绪（按 SET 后），正在重新进入 CarPlay…”。

### 构建 51：蓝牙唤醒也认 ZEEHO-b73faa（2026-12-10 晚，原作者 App 日志驱动；已推 2026-12-10，commit 157f4b4；CI 成功，运行 #51 run 48707545504；产物 CarWithin-AE5i-unsigned-r51-157f4b4，2,299,816 字节，SHA-256 5757052c9035c2357cbcd73fb09a43c12a994eb8e293b330057708c21985e3c2，已核实）

- 纠正：我 19:25 回答“唤醒靠加密蓝牙 CFMOTO-1332、不是音乐蓝牙”只对了一半——那是咱们 fork 的做法。朋友 19:30:56 发来的 ZYNPG_JH 日志证明原作者 App 绑的是 ZEEHO-b73faa：19:31:30“已绑定车机唤醒 BLE 蓝牙：ZEEHO-b73faa（并开启自动启动 CarPlay）”，19:31:31“蓝牙触发自动唤醒：车机 BLE「ZEEHO-b73faa」已连接”（当时投屏已在运行，重复触发被忽略）。
- 机制澄清：ZEEHO-b73faa 有经典蓝牙（音乐音频）和 BLE（B555 数据服务）两面；经典蓝牙连上确实唤不醒 App（iOS 无干净 API，代码注释原话），但 BLE 一侧的“连上”事件可以——原作者 App 就是拿它当唤醒源。唤醒只要连接事件，不读数据。
- 为什么原作者选 b73faa：它看得见、连得上；1332 被系统占着当钥匙、不广播，扫描页经常看不到，绑定那一步在真机上还没走通过。FFE0 只在 APK 反编译里出现，真机上从没确认过。
- 改动（2 个文件，相对 fork/main 构建 50 后 +21/-6 行）：`App/ZeehoBLEWake.swift` 前缀改数组 `["CFMOTO-", "ZEEHO-"]`（扫描、已连找回、发现准入三处同改），已连找回再加 B555 服务（`0000B555-D6D8-C7EC-BDF0-EAB1BFC6BCBC`，nRF 实测值）；`App/ReceiverViewController.swift` 设置页文案同改（扫描页、绑定说明、快捷指令说明、看门狗注释）。已绑 1332 的不用重绑（按 identifier 认，不按名字）。
- 附带：该日志里 19:30:56“端口 7000 已被占用，正在申请可用端口”，原作者 App 改走 63463——当时咱们 fork 很可能还在后台占着 7000。两边 App 不要同时开，测哪个就把另一个划掉。
- 待朋友实测：装构建 51，设置 → 车机蓝牙自动唤醒 → 开 → 扫描，应能看到 ZEEHO-b73faa，点一下绑定；然后离车回来，看是不是自己连上。

### 构建 52：蓝牙唤醒时主动切回车机 Wi-Fi（2026-12-10 晚，用户纠正驱动；已推 2026-12-10，commit 7fd8cf8；CI 成功，运行 #52 run 48712885728；产物 CarWithin-AE5i-unsigned-r52-7fd8cf8，约 2.2 MB，SHA-256 b7c7f323c64d8b2c9990fafbfe7f60bf036ae7f731bb71fdf0738dfeec87b984，取自运行页 Artifact 表 Digest；精确字节数未再核实——artifacts API 当时被共享出口 IP 速率限制）

- 场景：朋友送外卖离车时手机连上店里 Wi-Fi（KFC/奶茶店），回来到车旁边，蓝牙连上了，但手机还挂在店里 Wi-Fi 上，iOS 不会主动从一个能上网的网络切到没网的车机 AP——构建 51 之前的唤醒就是干等自动加入 15 秒，等不到就发通知，等于没用。
- 改动（2 个文件，相对 fork/main 构建 51 后 +42/-7 行）：`App/ReceiverViewController.swift` 的 `handleBLEWake` 改成蓝牙一连上就主动切——已在车机 Wi-Fi 上直接启动；否则用扫码绑定时存好的密码调 `ZeehoWiFiJoiner.join`（和扫码入网同一条路，NEHotspotConfiguration 强制加入，带 15 秒验证），切过去就启动，失败再等 15 秒看 iOS 会不会自己切回来，最后才发通知；没存下密码时记日志提示重扫二维码。设置页“怎么用”和页脚文案同改（页脚旧话“唤醒时不存、不传 Wi-Fi 密码”已作废）。`App/AirPlayCredentials.swift`：Wi-Fi 密码的钥匙串访问级别从 WhenUnlocked 改成 AfterFirstUnlock——唤醒跑在后台、手机锁在口袋里，WhenUnlocked 的条目锁屏后读不到，正需要密码时反而拿不到；读密码时顺手把老条目惰性迁移到新级别。密码只存本机钥匙串、只用来入网，不上传。重装后需重扫二维码，密码才会重新保存（重装会清钥匙串）。
- 待朋友实测：装构建 52，扫码绑定车机 Wi-Fi 一次（存密码），再绑蓝牙、开唤醒开关；去店里连上店 Wi-Fi，回来到车旁不碰手机，看是不是自己切回车机 Wi-Fi 并投屏；导出日志确认有没有“[蓝牙唤醒] 正在切回车机 Wi-Fi…”和“已切回车机 Wi-Fi，启动投屏”。

### 构建 53：蓝牙唤醒切 Wi-Fi 防抖 + 记失败原因（2026-12-10 晚，日志 c5ed4be3 驱动，本地未推）

- 构建 52 实测（2026-12-10 21:20–22:43，日志 `CarWithin-diagnostics-c5ed4be3.txt`，3321 行）：21:26–21:41 约 15 分钟正常投屏（约 22 FPS，内存约 38 MB）；21:41:26 朋友离车出 Wi-Fi 范围，会话死掉进空闲监听。切 Wi-Fi 共 16 次：成功 6 次（21:26:38、21:36:16、21:38:08、22:40:04、22:40:16、22:42:42），失败 7 次，3 次没下文。失败分两种：(a) 21:32–21:34 BLE 抖动期四连败，全是同秒失败——apply() 当场被拒，原因没记下来（构建 52 把错误吞了）；(b) 21:52、21:58 两次是 15 秒验证超时——朋友只是在路过（BLE 21:52:45 连上、17 秒后又断开），BLE 比 Wi-Fi 传得远，蓝牙连上时 Wi-Fi 还够不着，这是预期行为，不是 bug；日志里“扫码入网验证失败…可能密码读错”那句别当真，密码没错（6 次成功就是证明），不用重扫。另有附带验证：省电看门狗 22:02:02 准时停接收（20 分钟没连车机 Wi-Fi）；22:23:39 iOS 在系统杀掉 App 后靠蓝牙事件冷启动（“系统恢复蓝牙状态（App 曾被系统结束）”）；QR 重绑存密码、绑 b73faa 都通。但 22:40 之后另有问题：会话能握手（22:41:55 起 7 次“媒体协商完成”）却一帧视频都没流过，9 秒左右就死——仪表 PXC 疑似卡死（老 wedge），要先给仪表断电重启，跟切 Wi-Fi 无关；构建 53 不修这个。跟进日志 `CarWithin-diagnostics-211877b9.txt`（22:44:23–22:44:53，仅 30 秒）把 wedge 钉死了：3 场会话、3 次握手和媒体协商全过、心跳正常（0x40 共 21 条），但一帧都没拉过（解码/首帧/FPS 全是 0），iOS 三次请求 7000 启动 CarPlay 都没等到“收到控制连接”，第 1 场 11 秒后仪表主动关了会话——手机这边全正常，是仪表 PXC 服务卡住了；重启 App 清不掉，必须给仪表断电重启。
- 改动（1 个文件，相对 fork/main 构建 52 后 +44/-12 行）：`App/ReceiverViewController.swift` 的 `handleBLEWake`：(1) 失败原因记进日志（把 join 的 Error 原样记下来，不再只记成功/失败）；(2) 防抖：已有切网任务在飞就等它出结果，不再新开；30 秒内刚失败过就跳过这次主动切；(3) 切网结果先记日志再查任务取消——新唤醒取消旧任务时不能把旧结果吞掉（c5ed4be3 里 3 次没下文就是这个原因）。行为不变：切过去就启动，失败进 15 秒等自动加入再发通知。
- 待朋友实测：先给仪表断电重启去卡死；装构建 53，正常送一单回来，看切 Wi-Fi 是不是一次就成；导出日志确认失败时有没有记下具体原因（如有抖动，看有没有“已有切 Wi-Fi 在进行”和“30 秒内刚切失败过”）。

### 待确认（需真机验证）

- SET 信号到底是 `0x72` 还是 `0x70`（或两者都有）。
- BACK 在设置页内的行为（本版绕过去了：用上×4 回导航再按 SET）。
