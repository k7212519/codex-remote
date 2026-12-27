# Codex Remote

**0.1.0** · macOS 14+ · k7212519 · [MIT](LICENSE)

Codex Remote 是一个 macOS 菜单栏应用。用手机浏览器配对后，可以查看授权的 Codex 会话、跟进任务进度、发送消息和上传文件。实时操作取决于桌面应用的连接状态及系统权限。能读取历史记录不代表已经连接实时会话。

## 开始使用

1. 在 Mac 上打开带有 Codex 的 ChatGPT 或 Codex 桌面应用，再打开 `Codex Remote.app`。
2. 从菜单栏进入「远程连接设置」，选择网卡和允许访问的聊天，在可信网络中启用局域网访问。
3. 手机扫描窗口中的网页二维码，输入 Mac 上的一次性八位配对码。默认网页使用 HTTP，聊天和授权信息会以明文传输。需要加密时请先配置网页 HTTPS。

拖动窗口顶部可移动窗口，拖动边缘或边角可调整大小。最小窗口为 690 × 490 点。关闭设置窗口后服务继续运行，从菜单栏退出应用可关闭服务。

详细设置见 [macOS 使用指南](docs/macOS电脑端使用指南.md)。

## 从源码构建

准备 Rust 稳定版和 Xcode 命令行工具，在仓库根目录运行以下命令生成本机临时签名的应用。

```sh
CODEX_REMOTE_SIGN_IDENTITY=- cargo run --manifest-path mac/Cargo.toml --locked --bin package
```

构建命令打印应用路径，ZIP 位于同一目录。长期使用时可以先运行 `bash scripts/setup-mac-signing.sh` 创建固定的本机签名身份，之后省略 `CODEX_REMOTE_SIGN_IDENTITY=-`。本机签名不包含 Apple 公证。

- Rust 负责管理服务、网关和桌面协议，Swift/AppKit 提供原生界面和系统交互。桌面应用无需 Node.js 或 WebView。
- 手机网页在浏览器中运行。构建器根据 [浏览器资源清单](mac/browser-assets.json) 下载并校验静态依赖，首次构建需要网络连接。
- 需要独立的 Codex 插件时，运行 `cargo run --manifest-path mac/Cargo.toml --locked --bin package -- plugin`。使用菜单栏应用无需安装插件。

## 测试

```sh
cargo test --manifest-path mac/Cargo.toml --locked
CODEX_REMOTE_SIGN_IDENTITY=- sh scripts/verify-mac-native.sh
```

第二条命令会在隔离目录编译、测试设置窗口、打包和解压应用，检查签名及运行依赖。已安装桌面应用时，可用 `cargo test --manifest-path mac/Cargo.toml --locked --lib desktop_read -- --ignored` 验证历史读取。

## 数据与更新

本地配置和配对信息位于 `~/Library/Application Support/CodexRemote/`。可用 `CODEX_REMOTE_DATA_DIR` 指定独立目录。本机管理接口使用动态回环端口，设置 `CODEX_REMOTE_MANAGER_PORT` 可指定固定端口。

默认不连接任何发布仓库。若已在 GitHub 发布版本，可在构建时将 `CODEX_REMOTE_RELEASE_REPO` 设为 `所有者/仓库名`，启用手机网页的版本检查。独立发布和回滚网页的方法见使用指南。

## 许可

本项目自有代码采用 [MIT 许可证](LICENSE)。第三方代码和资源保留各自的权利与许可条款。构建产物中的 `licenses` 目录包含依赖声明。
