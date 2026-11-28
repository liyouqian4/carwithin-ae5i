# CarWithin AE5i 专用版（fork 说明）

基于上游 CarWithin 1.0.6（build 18），为 2026 款极核 AE5i（TDQ0211Z）单独做的分支。
许可证 AGPL-3.0：公开发布必须继续开源，保留原作者 xmz28 的署名和许可。

## 朋友的仪表到底是什么

- 车：2026 款 ZEEHO / 极核 AE5i 电动自行车，型号 TDQ0211Z，48V 400W，最高设计车速 25 km/h。
- 仪表：HUID `F042AT870500829`，HUName `ZEEHO-b73faa`，仪表软件 V1.01.11，
  硬件 HW.1.02.00，MCU `CF_AE5iMA12266`，中控 V1.10.02。
- 日志文件：`CarWithin-diagnostics.txt`（朋友 2026-11-28 20:05–21:01 的实测，1.0.6 原版）。

## 日志定下来的三个事实

1. **AE5i 每次都上报 1024×488，帧率参考 30**，走 PXC 端口 10922/10711/10710，
   和 AE2 / AE4i 同一路。不是 2048×968，也不是 1024×480。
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
