# IceMagic Panel

macOS icemagic 悬浮面板，使用 icemagic 官方后台接口读取本人账户数据。

当前维护版本：`1.0.4`。

## 当前功能

- 浅色半透明悬浮面板
- 登录后读取余额、今日消费、今日 Token、今日请求
- 绿色余额进度条
- 默认每 5 分钟自动刷新，可选 1、5、15、30、60 分钟
- 手动刷新按钮
- 始终置顶开关
- 拖动面板位置
- 保留近 7 日消费和 Token 平滑曲线详情
- 详情页消费明细：近 24 小时、昨日、近 7 日、近 30 日、近 1 年；默认展示周期累计，悬停柱图查看单个时段金额
- 详情页模型消费：按真实人民币消费排序，显示请求数、Token、占比并支持展开全部模型
- 接口兼容检查：正常刷新时验证端点状态和关键字段，平台接口变更时显示“需更新”提示
- macOS 27 拖动兼容：面板最顶部的细横条为固定拖动区，顶栏空白区域也可拖动；位置锁定时不响应拖动
- 会话与诊断加固：钥匙串清理/保存串行化，旧会话响应不会回写新会话；请求 20 秒超时，诊断日志仅写入私有 Application Support 目录并滚动保留

## 本机签名

本机可选使用 `IceMagicPanel Local Signing Identity` 保持更新后的钥匙串身份连续；它仅适用于当前 Mac，不是 Apple Developer ID 签名，也不提供公证或跨设备分发能力。删除该身份会导致后续更新需要重新登录。

## 运行

```bash
swift run
```

构建独立 App：

```bash
./scripts/build-app.sh
open IceMagicPanel.app
```

## 登录与数据

- 登录接口：`https://api.icemagic.cn/api/v1/auth/login`
- 统计接口：`/usage/dashboard/stats`、`/usage/dashboard/trend`、`/usage/dashboard/models`
- 使用邮箱和密码登录，访问令牌和刷新令牌保存到 macOS Keychain
- 不读取 Chrome Cookie、本地存储或浏览器数据库
- 余额和消费按人民币显示，不做汇率换算
- 无法联网或接口返回错误时显示错误状态，不用模拟数据冒充真实结果

首次打开 App 后，在面板输入 icemagic 邮箱和密码登录。登录成功后会自动加载数据，默认每 5 分钟刷新，也可以在刷新菜单中改为 1、15、30 或 60 分钟。
