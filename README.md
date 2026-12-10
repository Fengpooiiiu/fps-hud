# FishHUD 2.0.0

一页启动器：在 iPad 上给《和平精英》带起苹果官方的 Metal 帧率面板（`MTL_HUD_ENABLED`），不接电脑、不越狱。

> 2.0.0 起，之前那套（ReplayKit 播送扩展、ScreenCaptureKit 抓屏验证、PiP 小窗）全部废掉，只留这条路。
> 原理来自 [iOS-MetalHUD-Injector](https://github.com/wurezhwe/iOS-MetalHUD-Injector)（MIT）：配对 → 回环 VPN 连到设备自己的 RSD → 用 `launchapplication` 把 `MTL_HUD_*` 环境变量塞给目标进程。

## 一屏只有四件事

1. VPN / 配对两个状态灯，点一下就去做对应的事
2. 「启动 和平精英」一个大按钮（认包名或名字，认不出可手动换并记住）
3. 三档预设：右上·小 / 右上·中 / 左上·小
4. 「细调」折叠：大小滑杆、九宫格位置、显示内容（Lite / FPS / Default / Rich / Full）

## 用法

1. 开开发者模式（设置 → 隐私与安全性 → 开发者模式），重启
2. 装 LocalDevVPN，点连接（回环，不出设备）
3. 打开 App，点「未配对」→ 去 设置 → 隐私与安全性 → 开发者模式 → 与 MetalHUD 配对，把 6 位 PIN 填回 App
4. 点启动，游戏带着帧率面板起来

## 构建

GitHub Actions 出未签名 IPA（`FishHUD-ipa` artifact），自己签名后装。Rust 部分由 CI 编译。

MIT。
