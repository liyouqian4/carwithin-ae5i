# 极核 CarPlay（AE5i 专用版）

[![Platform: iOS 16.0+](https://img.shields.io/badge/iOS-16.0%2B-blue)](#下载与安装) [![Release](https://img.shields.io/github/v/release/liyouqian4/carwithin-ae5i?label=release)](https://github.com/liyouqian4/carwithin-ae5i/releases/latest)

基于 [CarWithin 1.0.6](https://github.com/xmz28/CarWithin)（作者 xmz28，AGPL-3.0），只为 **2026 款极核 AE5i（TDQ0211Z）** 做的专用版：在同一台 iPhone 上启动本机 CarPlay，投到 AE5i 的 6.2 寸仪表上。

## 和原版的区别

- 只留 AE5i 一个入口：仪表上报 **1024×488**，一比一输出，默认 25 FPS、自动码率约 2.5 Mbit/s；其他车型（九号 / 台铃 / 春风 / AE4i 等）和浏览器、CarLife、AirPlay 输出都已删掉。
- 修了原版约 3 分钟闪退的问题：AE4i 的 2048×968 高码率会让内存冲到 6.6 GB 被系统杀掉；AE5i 一比一输出实测内存一直在 50–70 MB。
- 锁屏长测通过：锁屏 17 分钟、画中画关闭，只靠静音保活，投屏一次没断。
- 连上车机 Wi-Fi 就能自动发现仪表开始投屏，不用再打开极核 App（仪表没出画时才是备用办法）。
- 首页卡片收紧，本机预览一屏能看全。
- MFi 身份已打包进安装包，装上直接能连，不用再导身份文件。

## 下载与安装

- [从 GitHub Releases 下载](https://github.com/liyouqian4/carwithin-ae5i/releases/latest)。当前版本为 **1.0.6-ae5i（构建 19）**。
- 下载 `CarWithin-AE5i-unsigned.ipa`，用 Sideloadly / AltStore 等侧载工具以自己的 Apple ID 签名安装（免费账号 7 天有效，计入 3 个自签 App 上限）。按设备提示完成开发者信任或开启开发者模式。
- 最低 iOS 16.0，arm64。

##第一次使用
1.在 iPhone 上用 CarPlay。 打开  极核CarPlay，按提示在「Wi-Fi 与网络」保存机车 Wi-Fi 信息，然后点「启动 CarPlay」。

## 使用方法
1.启动车机
2. iPhone 连上车机 Wi-Fi（仪表热点，如 `ZEEHO-b73faa`）。
3. 打开极核 CarPlay，点「启动 CarPlay」，仪表上出现 CarPlay 画面。
4. 在手机上操作 CarPlay；锁屏后投屏继续。
5. 停止时在 App 里点「停止 CarPlay」，不要直接划掉 App。

## 反馈

意见反馈：发邮件到 liyouqian4@gmail.com（主题“极核 CarPlay 意见反馈”），附上「设置 → 诊断与实验 → 日志」。

详细测试记录见 [AE5I.md](AE5I.md)。

## 许可

基于 CarWithin，按 AGPL-3.0 分发，保留原作者 xmz28 的署名。Copyright © 2026 xmz28
