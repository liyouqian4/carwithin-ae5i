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
  `*` 短按无动作（安卓的应用内市场在 iOS 无对应项）、双击播放/暂停、长按 Siri。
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
- 自动连 Wi-Fi：`NEHotspotConfigurationManager` 入网，
  `joinOnce = false`（持久加入，iOS 把 ZEEHO 网络记进系统已知网络，
  以后靠近车机自动连）。权限 `com.apple.developer.networking.HotspotConfiguration`
  已加进 `App/TDSCarKit.entitlements`（原有 wifi-info 保留）。
  注意接线：`generate_project.py` 里 `CODE_SIGN_ENTITLEMENTS` 指向
  `$(TDS_WIFI_ENTITLEMENTS)`，之前这个变量在仓库里从未定义过，
  本次在 `generate_project.py` 里把它定为 `App/TDSCarKit.entitlements`，
  `TDSCarKit.xcodeproj/project.pbxproj` 也同步改了（CI 每次都会重新生成工程）。
  CI 是 unsigned 构建，加 entitlement 不影响编译；权限真正生效靠
  轻松签重签时用的配置文件——卖家称已在签名用的 App ID 上打开
  Hotspot Configuration，但是否已重新生成配置文件并重签尚未确认，
  必须装重签后的新包才能验证。
- 一次绑定：扫码+入网成功后，只把 SSID（以及 MAC / 机型，仅用于显示）
  存进 UserDefaults，密码绝不存。首页扫码入口在已绑定时显示
  “已绑定：ZEEHO-b73faa”，不再提示扫码；只有未绑定、或点“重新绑定”
  时才扫。之后每次骑行：iOS 自动连 Wi-Fi → App 自动发现 PXC →
  待命模式等按 SET，不需要再扫码。
- 待命模式（默认关）：设置 → 输出设置 → “待命模式：按 SET 再投屏”
  （UserDefaults 键 `zeehoStandbyMode`）。开启时，PXC 握手和媒体协商
  成功后先不发视频，保持 PXC 连接，界面显示“已连接，等待按 SET 进入投屏”，
  并出现“直接开始投屏 / 取消待命”两个按钮。收到 SET 键帧
  （0x10350，code 4208）时开始投屏，这次 SET 被待命消费掉，
  不再转发成 CarPlay 的 SELECT；投屏开始后，后续 SET 恢复原有行为。
  会话中途断开（TCP 54 等）时回到空闲状态并提示原因；点“取消待命”
  或主界面的“停止 CarPlay”也能退出待命。关闭待命时，连上就直接投屏，
  与原来行为一致。
- 实现位置：`App/ZeehoOutput.swift`（`Session.start` 里握手成功后、
  发视频前加待命等待循环，0.1 秒轮询开始/取消/断开）；
  `App/NativeReceiver.swift`（`handleKeyEvent` 拦截待命中的 SET，
  `beginCasting()` 供“直接开始投屏”调用）；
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
   点“启动本机 CarPlay”，确认连上后显示“已连接，等待按 SET 进入投屏”
   且没有画面；按仪表 SET，确认开始投屏；再按 SET，确认恢复成 CarPlay 的选择；
   点“直接开始投屏”确认不用按 SET 也能进；待命时点“取消待命”确认回到空闲。
5. 入网失败时：App 会显示系统返回的错误；如果手机已经连上车机 Wi-Fi，
   直接点启动即可（不用重复扫码）。

### 待确认（需真机验证）

- 不发视频帧时，仪表是否一直保持已连接状态并显示 SET 入口——这是待命模式的
  核心假设；如果仪表在无视频帧时很快断开或回二维码界面，待命模式需要改成
  推迟发“开始投屏通知”（0x20590）而不是只停视频发送。
- 轻松签重签是否真的把 Hotspot Configuration 权限带进包里（卖家只说
  “打开的”，是否重新生成配置文件并重签尚未确认）。
- SET 键帧在待命态是否一定到达（之前只在投屏中收到过 0x10350 帧）。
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
