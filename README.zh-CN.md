# IceMagicPanel

[English](README.md)

IceMagicPanel 是一款 macOS 悬浮面板，可以随时查看 IceMagic 余额、用量和输出速度，也能按任务、项目及模型估算本机 Codex 会话费用。

当前版本 **1.0.32** · macOS 13 或更新版本 · Apple 芯片

## 界面预览

使用程序界面与演示数据渲染，展示主面板和近 7 日趋势。

<img src="docs/images/panel.png" alt="主面板显示余额、输出速度、今日消费和 Token 用量" width="300"> <img src="docs/images/trends.png" alt="近 7 日消费和 Token 用量曲线" width="300">

## 主要功能

- 悬浮面板显示余额、今日消费和 Token 用量，支持拖动、锁定和置顶。
- 使用趋势展示近 7 天消费和 Token 曲线，支持按时间范围浏览消费明细与模型费用。
- 从菜单栏按名称选择测速 Key，可查看最近一笔有效请求的每秒输出 Token 数。记录覆盖完整时，悬停可查看上次刷新前 5 分钟的加权平均。
- 支持 1、5、15、30、60 分钟自动刷新和「立即刷新」。测速随面板更新，每次最多读取两页，每页请求 10 条。
- Codex 任务费用支持预设周期及自定义日期，按任务、项目和模型查看本机估算。服务器对账使用指定 Key，差额单列为待归属。

## 构建与使用

在 Apple 芯片 Mac 上安装 Xcode 或 Xcode Command Line Tools，然后在仓库根目录运行以下命令。

```sh
./scripts/build-app.sh
open .build/IceMagicBuild.noindex/IceMagicPanel.app
```

打开后在面板内登录 IceMagic，再从菜单栏选择测速 Key。构建脚本优先使用本机 IceMagicPanel 签名身份，否则采用临时签名。

[发布页](https://github.com/asd1577644848-max/IceMagicPanel/releases/tag/v1.0.32)提供可在 Mac 上构建的源码归档。

## 数据与隐私

程序使用当前登录会话查询 IceMagic，登录令牌保存在 macOS 钥匙串。Codex 会话文件在 Mac 上读取，任务标题、项目路径和提示词留在本机。用量账本和诊断日志存放在 `~/Library/Application Support/cn.icemagic.panel/`。

估算使用已记录的模型价格和确认倍率，历史账目保留原有定价依据。历史价格或倍率证据不足时显示待确认，服务器与本机估算的差额单独列出。

## 维护说明

- `IceMagicPanelApp.swift` 和 `PanelState.swift` 管理菜单栏、窗口和刷新。窗口置顶只控制普通窗口层级，窗口策略独立于数据刷新。
- `Networking/`、`Security/` 和 `SessionRefreshCoordinator.swift` 负责 API、钥匙串和会话续期。同一会话的续期请求会合并，切换账号时取消旧续期。
- `OutputSpeed/` 按服务端 Key ID 识别已绑定的 Key。改名可跟随原 ID，重建后需重新选择。输出速度按输出 Token 数除以总耗时计算，包含首字等待。
- `CodexBilling/` 增量读取和去重本机会话数据，按输入、缓存读取、缓存写入和输出价格计算估算。推理输出包含在输出 Token 内。服务器校准使用源码中的指定 Key 名称，与测速选择独立。
- `Tests/` 维护解析、账本、会话、窗口和测速回归测试。真实会话与参考账本的检查需显式启用。

```sh
swift test
swift test -c release
```
