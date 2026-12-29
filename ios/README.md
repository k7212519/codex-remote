# Codex Remote for iOS

原生 SwiftUI 控制端，部署目标为 iOS / iPadOS 26.0，使用 Xcode 27.3 构建。无需 npm、WebView、第三方 Swift 包或公网中转。Mac 继续负责 Codex 桌面集成、访问控制和文件校验。

## 运行

1. 打开 [Remote.xcodeproj](Remote.xcodeproj)，选择 Remote 方案和 iPhone 或 iPad 模拟器。按 ⌘R 启动。在首页点「体验演示工作区」可使用本机示例。示例会模拟操作回执，不会连接电脑或调用模型。
2. 真机需要配置开发团队和可用的 Bundle ID。打开 Mac 的 Codex Remote，启用局域网访问。在「远程连接」中点「生成配对码」。
3. 在同一可信网络中扫描 Mac 上的二维码，也可以从照片导入或粘贴 Mac 上复制的配对链接。核对地址和证书指纹，输入 Mac 上的八位码，选择记住设备或临时配对。网页与 iOS 共用同一个二维码和八位码。八位码只能使用一次，重新生成会使旧码失效。服务开启访问密码时还要输入密码。
4. 点按聊天尝试同时切换 Mac，长按可只在手机上查看。点击右上角菜单可以查看连接状态、在聊天内查找、查看用量或切换电脑。若要在手机执行操作，请核对标题和实际显示的连接模式。

连接中断时可以继续编辑草稿，点输入框上方的「立即连接」可跳过等待。前台会按 1、2、4、8、16、30 秒的间隔重试，之后每 30 秒尝试一次。网络恢复时会提前重试。重新连接不会自动重发消息、审批或中断任务。聊天状态页显示上次成功同步的时间。

## 功能与边界

| 入口 | iOS 实现 |
| --- | --- |
| 电脑 | 系统相机扫描、照片识别、手动粘贴、地址切换、钥匙串、多台电脑、密码解锁、锁定、撤销授权 |
| 聊天 | 分组、置顶分组、项目与聊天搜索、沿用目录新建聊天、每个聊天独立草稿、可选离线缓存 |
| 任务 | 版本增量、流式文本、桌面窗口和最小化状态、工作过程、失败原因、代码复制、队列、追问和审批 |
| 输入 | 发送、跟进、插话、排队、停止、斜杠命令、电脑技能、模型和思考强度、外接键盘 ⌘Return |
| 附件 | 文件与照片选择、粘贴与拖放、引用项目文件、缩略图、系统 Quick Look、文本预览和分享。上传每条最多 8 个文件，每个 32 MiB。HEIC 等格式转换为 JPEG |
| 语音 | 麦克风录制或导入音频，最长 60 秒。优先使用系统离线模型。也可选择 Apple 识别、Mac 离线中文或经 Mac 调用 Codex 在线语音。远程转写需要逐次同意，结果仅进入草稿 |
| 偏好 | 系统、浅色、深色、按城市日出日落切换，消息字号、通知、用量、版本和系统 App Store 更新入口 |

Mac 仅向已授权的设备提供已授权的聊天。操作以当前网关返回的能力为准。协议直连、Mac 执行、桌面窗口和历史读取独立判断。历史可读不代表实时可控。当前 Mac 网关只在部分模式开放操作，部分审批必须回到 Mac 处理。客户端不会绕过限制。文件预览格式取决于系统与已安装应用，不能预览时可分享原件。iOS 应用更新由 App Store 管理，不下载和替换网页脚本。

挂起应用时停止轮询，恢复时重新校验授权并获取完整状态。通知仅覆盖连接期间观察到的当前聊天变化。没有部署推送服务器，挂起、被终止或网络断开时无法保证提醒。退出工作区或终止应用会丢失草稿。若选择临时配对，正常退出时尝试撤销，异常退出或断网后可以在 Mac 的配对设备列表中撤销。

## 验证

在仓库根目录运行。脚本使用临时 CODEX_HOME 和回环 HTTPS 网关，以模拟桌面协议响应执行一次测试命令，不操作真实聊天。验证包含错误证书拒绝、配对、密码、目录、状态、增量、上传和清理、提交、锁定、撤销、语音格式转换及 UI 测试。独立运行 Xcode 测试时，未启动临时网关的联调用例自动跳过。

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
scripts/verify-ios.sh 'platform=iOS Simulator,name=iPhone 17,OS=27.3'
scripts/verify-ios.sh 'platform=iOS Simulator,name=iPhone 17,OS=26.5'
xcodebuild -project ios/Remote.xcodeproj -scheme Remote -configuration Release \
  -destination 'generic/platform=iOS' -derivedDataPath .local/ios-dd CODE_SIGNING_ALLOWED=NO build
```

桌面协议的独立验收使用仓库根目录说明中的 desktop_read 和 desktop_control 测试。iOS 联调不等同于真实 iPhone 与桌面运行中的会话验收。生产环境需使用真机检查摄像头、麦克风、离线资源、局域网授权、网络切换、历史缓存、窗口最小化、上传下载和撤销后访问限制。

## 发布到 App Store 前

- 在本目录创建已忽略的 `Signing.local.xcconfig`。设置 `DEVELOPMENT_TEAM`、`PRODUCT_BUNDLE_IDENTIFIER`、`REMOTE_PRIVACY_URL`。在 xcconfig 中可写成 `https:/$()/域名/路径` 保留双斜线。确认应用内隐私页显示可打开的正式政策链接。仓库未配置开发者身份、正式网址或分发证书。
- 确认有权使用应用名称、图标与第三方服务。按实际上线的服务、数据留存和法律主体完善隐私政策及支持页面。在 App Store Connect 填写联系信息、支持和隐私政策 URL、年龄分级、加密出口合规与隐私问卷。对照实际数据流核查 [Apple 隐私申报说明](https://developer.apple.com/app-store/app-privacy-details/) 和 [隐私清单](Remote/PrivacyInfo.xcprivacy)，尤其是 Mac 配置的模型服务与可选语音处理。当前清单按开发者未设数据收集后端、无跟踪配置。
- 准备审核人员可访问的隔离 Mac、可重置的测试授权和完整步骤。可从演示工作区试用本地交互，演示无法替代真实的跨设备操作。不要把私人配对码或真实聊天交给审核人员。依照 [App Review Guidelines](https://developer.apple.com/app-store/review/guidelines/) 核对 2.1、4.2、5.1、5.2 等条款，需要演示替代方案时先与审核团队确认。
- 在 Xcode 选择真机目标，执行 Product → Archive，检查隐私报告并 Validate App。用 TestFlight 做签名真机验收，然后上传各尺寸实际截图和审核备注。未签名 Release 构建不能直接安装到真机或提交商店。

## 代码结构

`Gateway` 按电脑隔离 URLSession 和证书信任，管理解锁凭据。配对与 API 请求不会跟随重定向。`Protocol` 定义消息、增量合并与权限。`Workspace` 管理连接生命周期和聊天选择，`Actions` 负责有副作用的操作。每次命令分配独立幂等键，未收到回执时请先核对 Mac，应用不会自行重发。`Storage` 仅缓存聊天目录和历史，不缓存活动权限。访问密码开启时停用离线缓存。配对、时间线、输入、命令面板、语音和设置分别实现。

新版网关收到 `idle=1` 后，对内容和权限均未改变的会话返回 `sync=idle` 与已确认的版本号。只有设备和基准版本匹配时客户端才会复用内存中的状态。版本缺失、消息顺序不完整或重复时会重新获取完整快照。离线缓存始终不参与增量合并。

发布前可参考[隐私政策草案](PrivacyPolicy.md)，根据实际运营主体、支持渠道和数据处理情况定稿。
