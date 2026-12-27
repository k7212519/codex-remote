# Codex 账号与唤醒实现

参考版本为 [Cockpit Tools c3f2a914f](https://github.com/jlcodes99/cockpit-tools/tree/c3f2a914fabe468b95eba647b4ea113cc76ab356)。它把账号管理、配额监控、多实例、会话续跑和 API 网关拆成不同模块。预登录、手动切换和定时唤醒可以单独实现，无需运行 Cockpit 或引入其代理服务。

## 从登录到切换

Cockpit 的 [OAuth 模块](https://github.com/jlcodes99/cockpit-tools/blob/c3f2a914fabe468b95eba647b4ea113cc76ab356/src-tauri/src/modules/codex_oauth.rs) 处理授权链接、回调和令牌续期。[切换模块](https://github.com/jlcodes99/cockpit-tools/blob/c3f2a914fabe468b95eba647b4ea113cc76ab356/src-tauri/src/modules/codex_account_runtime_switch.rs#L746) 在写入默认目录前准备目标账号，写入成功后更新当前账号索引。后台刷新与切换需要协调，否则旧的刷新令牌可能覆盖新登录。

Codex Remote 的 [本机管理模块](../mac/src/accounts.rs) 在独立目录启动桌面内置的 app-server，调用 `account/login/start`，等待同一登录 ID 的 `account/login/completed`。授权页由浏览器打开。取消操作仅结束本次创建的子进程。登录完成后，[账号库](../mac/src/accounts/store.rs) 按用户和工作区区分账号，保留原有唤醒计划。新增登录不会直接写入默认目录。

切换时先在临时目录用 `account/read` 检查目标账号，令牌临近到期时请求客户端刷新。再保存旧账号、复核原文件、原子替换默认登录并释放网关缓存的只读连接。这个检查不能证明服务端仍接受所有后续请求。桌面进程可能继续使用内存中的身份。请在桌面端确认账号，详见[使用指南](macOS电脑端使用指南.md)。

## 钥匙串和本地索引

[钥匙串适配器](../mac/src/accounts/keychain.rs) 通过 Apple Security 框架的 SecItem 接口管理通用密码，服务名按数据目录隔离，账号键由用户和工作区标识生成。每个条目存一份完整登录数据。账号列表与计划扫描只读取索引，不需要逐个解锁令牌。执行切换或唤醒时按需读取目标条目，核对身份后使用。索引保留账号标签和唤醒计划，仍需保护隐私。

旧版索引先全量校验，再逐条写入钥匙串并读回。全部成功后原子更新索引，失败时保留原文件供重试，不将新令牌降级写入索引。移除账号先记录删除意图，删除钥匙串条目后再移除索引，意外中断可在下次加载时完成。默认桌面登录文件与已保存账号库独立。

## 定时唤醒如何运行

Cockpit 的[调度器](https://github.com/jlcodes99/cockpit-tools/blob/c3f2a914fabe468b95eba647b4ea113cc76ab356/src-tauri/src/modules/codex_wakeup_scheduler.rs#L181) 支持每天、每周、间隔、启动和配额重置等触发方式。[执行模块](https://github.com/jlcodes99/cockpit-tools/blob/c3f2a914fabe468b95eba647b4ea113cc76ab356/src-tauri/src/modules/codex_wakeup.rs#L2606) 可在指定账号目录中运行 Codex，提交简短提示并记录结果。这是一笔真实的模型请求，实际额度和重置规则由服务端决定。

Codex Remote 的[调度器](../mac/src/accounts/wake.rs) 按到期时间串行执行。没有计划时等待变更通知，有计划时只保留下次到期时间，每隔最多 15 秒核对系统时间，以便 Mac 从睡眠恢复后及时补跑。计划变更、登录结束或唤醒任务完成会通知调度器重新计算。每个账号可选每天、每周或间隔中的一种，手动唤醒不改变计划。执行前持久化下次时间，避免崩溃重启后重复提交。错过多次只补跑一次。临时执行使用只读沙箱，关闭网页搜索、插件、Shell 和子代理。账号库记录最近执行时间与结果，不保留模型输出。执行中若 Codex 更新令牌，应用会保存刷新后的账号副本，只有默认登录仍与执行前一致时才同步其刷新结果。

## 验证范围

- [单元测试](../mac/src/accounts/tests.rs) 覆盖工作区区分、文件权限、输出脱敏、切换前凭据变更、异常登录和时间计算。
- [管理端集成测试](../mac/tests/accounts.rs) 使用两个模拟账号和独立进程，验证普通设置令牌无权管理账号、预登录不切号、切换与切回、指定账号唤醒以及重启去重。
- [原生界面测试](../mac/tests/SettingsSmoke.swift) 检查两个窗口尺寸及计划编辑器。运行 `CODEX_REMOTE_SIGN_IDENTITY=- sh scripts/verify-mac-native.sh` 可同时验证安装包。
- 可在没有其他授权流程占用回调端口时运行 `cargo test --manifest-path mac/Cargo.toml --locked --lib desktop_login -- --ignored`。它只启动并取消隔离的登录请求，不使用真实账号完成授权。
