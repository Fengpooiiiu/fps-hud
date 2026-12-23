# FishHUD 2.6.3

一页启动器：在 iPad 上给《和平精英》带起苹果官方的 Metal 帧率面板（`MTL_HUD_ENABLED`），不接电脑、不越狱。

> **免费 Apple ID 签的包（没有 Network Extension / VPN 权限）也能用**：隧道方式选「自动」时，检测到没有 VPN 权限会自动改走 WireGuard（装个 WireGuard App，用 App 里「导出配置」把 `FishHUD.conf` 导进去再连接），详见下方「签名要求」。

> 2.0.0 起，之前那套（ReplayKit 播送扩展、ScreenCaptureKit 抓屏验证、PiP 小窗）全部废掉，只留这条路。
> 原理来自 [iOS-MetalHUD-Injector](https://github.com/wurezhwe/iOS-MetalHUD-Injector)（MIT）：配对 → 回环 VPN 连到设备自己的 RSD → 用 `launchapplication` 把 `MTL_HUD_*` 环境变量塞给目标进程。

## 一屏只有四件事

1. VPN / 配对两个状态灯，点一下就去做对应的事
2. 「启动 和平精英」一个大按钮（认包名或名字，认不出可手动换并记住）
3. 三档预设：右上·小 / 右上·中 / 左上·小
4. 「细调」折叠：大小滑杆、九宫格位置、显示内容（Lite / FPS / Default / Rich / Full）

## 用法

1. 开开发者模式（设置 → 隐私与安全性 → 开发者模式），重启
2. 打开 App，隧道会自己连上（第一次会弹一次「添加 VPN 配置」，点允许）
3. 点「未配对」→ 去 设置 → 隐私与安全性 → 开发者模式 → 与 MetalHUD 配对，把 6 位 PIN 填回 App
4. 点启动，游戏带着帧率面板起来

## 隧道

内嵌的 Packet Tunnel 不实现 TCP，只做地址镜像：隧道里只放 `10.7.0.1/32`，设备地址 `10.7.1.1`，收到的包把源/目的 IP 对调后写回去，交给系统自己的 TCP 栈去连本机的 49152 端口。

这套做法来自 [LocalDevVPN](https://github.com/jkcoxson/LocalDevVPN)（SideStore Team / jkcoxson），按其 StosVPN License 使用并注明出处；本项目据此实现，未重发原项目。

## 签名要求

自己签名时，描述文件必须带 **Network Extension**（`packet-tunnel-provider`）权限，主 App 和 FishHUDTunnel 扩展都要有。免费 Apple ID、普通发布证书签不出这个权限。

没有这个权限的包，可以走 **WireGuard** 这条路：点隧道状态灯把方式选成「自动」（或「WireGuard」），App 会生成本地回环配置 `FishHUD.conf`，用「导出配置」交给 WireGuard App 导入并连接。WireGuard 那条隧道的对端是 App 自己在 `127.0.0.1:51821` 实现的（Rust 的 `wg_loopback`），同样只做地址镜像，功能跟内置隧道一样。iOS 的 App Store 在国区没有 WireGuard，可以换美区账号下载，或试 AmneziaWG。隧道连不上时 App 里会显示具体原因，点「复制诊断」可以把信息发回来。

## 构建

GitHub Actions 出未签名 IPA（`FishHUD-ipa` artifact），自己签名后装。Rust 部分由 CI 编译。

MIT。
