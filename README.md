# 帧率 HUD（FPSHUD）

把开源的 [iOS-MetalHUD-Injector](https://github.com/wurezhwe/iOS-MetalHUD-Injector)（MIT）砍成一个只会干一件事的小工具：
在 iPad 上给《和平精英》带起苹果官方的 Metal 帧率面板（`MTL_HUD_ENABLED`），不接电脑、不越狱。

## 一屏只留四件事

1. VPN / 配对两个状态灯
2. 「启动 和平精英」一个大按钮（记住上次选的应用，认不出时手动挑）
3. 面板位置三档预设：右上·小 / 右上·中 / 左上·小
4. 细调（大小、九宫格位置、显示内容）

原来的 Probe、截图、日志面板、多语言、拼音搜索全删了。

## 用法

1. 开开发者模式（设置 → 隐私与安全性 → 开发者模式），重启
2. 装 LocalDevVPN，点连接（回环，不出设备）
3. 打开本 App，点「未配对」→ Start pairing host，然后去 设置 → 隐私与安全性 → 开发者模式 → 与 MetalHUD 配对，把 PIN 填回去
4. 点启动按钮，游戏带着帧率面板起来

## 构建

GitHub Actions 自动出未签名 IPA（`FPSHUD-ipa` artifact）；自己签名后装。

MIT，源码来自原项目。
