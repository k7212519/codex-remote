# Codex Remote

**0.1.0** · macOS 14+ · k7212519 · [MIT](LICENSE)

Codex Remote 包含 macOS 服务端、iOS 原生控制端和手机网页。用手机配对后，可以查看授权的 Codex 会话、跟进任务进度、发送消息和上传文件。实时操作取决于桌面应用的连接状态及系统权限。能读取历史记录不代表已经连接实时会话。

## iPhone 和 iPad

用 Xcode 打开 [iOS 工程](ios/Remote.xcodeproj)，选择 Remote 方案。支持 iOS / iPadOS 26 和 27。Mac 启用局域网后，在「远程连接」点「生成配对码」，用客户端扫码，核对证书指纹并输入与网页相同的八位码。原生控制端使用独立 HTTPS 网关。详见 [iOS 构建、联调与上架准备](ios/README.md)。

## 手机网页开始使用

打开与 Mac 芯片架构对应的 DMG，将 `Codex Remote.app` 拖入「应用程序」，拷贝完成后推出安装盘。

1. 在 Mac 上打开带有 Codex 的 ChatGPT 或 Codex 桌面应用，再打开 `Codex Remote.app`。
2. 点击菜单栏的连接图标，选择「打开主界面」，选择网卡和允许访问的聊天，在可信网络中启用局域网访问。
3. 手机扫描窗口中的二维码，输入 Mac 上的一次性八位配对码。默认网页使用 HTTP，聊天和授权信息会以明文传输。需要加密时请先配置网页 HTTPS。

手机选择与电脑相同的聊天。显示「桌面窗口同步 · 执行中」时，保持 Mac 唤醒并让聊天窗口显示最近一轮，手机即可跟随任务进度。此模式需要 macOS 辅助功能权限。可将该窗口最小化，手机显示「最小化同步 · 执行中」后会跟随已记录的进度。建议用「排队」通过协议提交下一条文字。详见[最小化后继续使用](docs/macOS电脑端使用指南.md#最小化后继续使用)。只有直接连到持有会话的运行时才显示「Codex 协议直连」。

拖动窗口顶部可移动窗口，拖动边缘或边角可调整大小。最小窗口为 690 × 490 点。关闭主窗口后，Dock 图标隐藏，菜单栏图标保留，服务继续运行。选择「打开主界面」可恢复窗口和 Dock 图标。要退出应用并关闭服务，请在菜单栏选择「退出 Codex Remote」。

点击 Mac 菜单栏的连接图标，可查看各账号的剩余额度并快速切换。管理账号和唤醒任务时，选择「打开主界面」，再点击侧栏的「账号与唤醒」。「已保存账号」自动收录本机默认的 ChatGPT 登录，可切换账号、查看剩余额度及重置倒计时。只返回周额度的账号仅显示周额度。登录凭据以未加密文件保存在本机用户的私有目录中，请勿分享。在「唤醒任务」中可多选账号立即唤醒或添加定时任务，无需启用局域网。每个任务可包含多个账号，同一账号也可加入多个任务，分别按每天、每周或固定间隔执行。唤醒默认关闭，执行时会向模型发送请求，可能消耗额度。切号成功后会自动重启正在运行的 Codex 桌面应用（包括集成 Codex 的 ChatGPT），请先保存工作。

详细设置见 [macOS 使用指南](docs/macOS电脑端使用指南.md)。开发和维护可参考 [架构、性能与文件清理](docs/架构与优化.md) 和 [账号与唤醒实现](docs/Codex账号与唤醒实现.md)。

## 同步与断线恢复

iOS 和网页控制端只在设备和版本匹配时合并更新。聊天没有变化时，新版网关仅返回简短确认。消息、审批、队列或可用操作变化时会更新对应内容。旧客户端仍能使用原有的增量接口。

断线后可以继续编辑草稿，也可以手动刷新连接。自动重连最长间隔为 30 秒。发送、审批、停止等操作若未收到回执，请在 Mac 上核对结果。重新获取授权列表时，两端会清理移出列表的聊天缓存和草稿。

## 从源码构建

准备 Rust 稳定版和 Xcode 命令行工具，在仓库根目录运行以下命令生成本机临时签名的应用。

```sh
cargo run --manifest-path mac/Cargo.toml --locked --bin package
```

构建命令打印应用和 DMG 的路径，ZIP 位于同一目录。默认使用临时签名，无需配置证书。如需指定已有的签名身份，设置 `CODEX_REMOTE_SIGN_IDENTITY`。本机签名不包含 Apple 公证。

- Rust 负责管理服务、网关和桌面协议，Swift/AppKit 提供原生界面和系统交互。桌面应用无需 Node.js 或 WebView。
- 手机网页在浏览器中运行。构建器根据 [浏览器资源清单](mac/browser-assets.json) 下载并校验静态依赖，首次构建需要网络连接。
- 需要独立的 Codex 插件时，运行 `cargo run --manifest-path mac/Cargo.toml --locked --bin package -- plugin`。使用菜单栏应用无需安装插件。

## 测试

```sh
cargo test --manifest-path mac/Cargo.toml --locked
CODEX_REMOTE_SIGN_IDENTITY=- sh scripts/verify-mac-native.sh
```

第二条命令会在隔离目录编译、测试设置窗口、打包和解压应用，挂载 DMG，检查图标、安装快捷方式、签名及运行依赖。已安装桌面应用时，可用 `cargo test --manifest-path mac/Cargo.toml --locked --lib desktop_read -- --ignored` 验证历史读取。用 `cargo test --manifest-path mac/Cargo.toml --locked --lib desktop_control -- --ignored` 在隔离环境验证桌面协议直连。该测试创建临时内存会话，无需向模型发送消息。

有 Node.js 22.7+ 时，可额外运行 `node --test scripts/test-web.mjs` 检查手机端的配对、权限和增量同步。

早期版本的验证记录见[直连与钥匙串验收](docs/直连与钥匙串验收.md)。

## 数据与更新

本地配置和配对信息位于 `~/Library/Application Support/CodexRemote/`。可用 `CODEX_REMOTE_DATA_DIR` 指定独立目录。本机管理接口使用动态回环端口，设置 `CODEX_REMOTE_MANAGER_PORT` 可指定固定端口。

默认不连接任何发布仓库。若已在 GitHub 发布版本，可在构建时将 `CODEX_REMOTE_RELEASE_REPO` 设为 `所有者/仓库名`，启用手机网页的版本检查。独立发布和回滚网页的方法见使用指南。

## 许可

本项目自有代码采用 [MIT 许可证](LICENSE)。第三方代码和资源保留各自的权利与许可条款。构建产物中的 `licenses` 目录包含依赖声明。
