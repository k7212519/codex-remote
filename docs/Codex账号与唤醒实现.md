# Codex 账号与唤醒实现

参考版本为 [Cockpit Tools c3f2a914f](https://github.com/jlcodes99/cockpit-tools/tree/c3f2a914fabe468b95eba647b4ea113cc76ab356)。它把账号管理、配额监控、多实例、会话续跑和 API 网关拆成不同模块。预登录、手动切换和定时唤醒可以单独实现，无需运行 Cockpit 或引入其代理服务。

## 从登录到切换

Cockpit 的 [OAuth 模块](https://github.com/jlcodes99/cockpit-tools/blob/c3f2a914fabe468b95eba647b4ea113cc76ab356/src-tauri/src/modules/codex_oauth.rs) 处理授权链接、回调和令牌续期。[切换模块](https://github.com/jlcodes99/cockpit-tools/blob/c3f2a914fabe468b95eba647b4ea113cc76ab356/src-tauri/src/modules/codex_account_runtime_switch.rs#L746) 在写入默认目录前准备目标账号，写入成功后更新当前账号索引。后台刷新与切换需要协调，否则旧的刷新令牌可能覆盖新登录。

Codex Remote 的 [本机管理模块](../mac/src/accounts.rs) 在独立目录启动桌面内置的 app-server，调用 `account/login/start`，等待同一登录 ID 的 `account/login/completed`。授权页由浏览器打开。取消操作仅结束本次创建的子进程。登录完成后，[账号库](../mac/src/accounts/store.rs) 按用户和工作区区分账号，保留原有唤醒计划。新增登录不会直接写入默认目录。

切换时先在临时目录用 `account/read` 检查目标账号，令牌临近到期时请求客户端刷新。再保存旧账号、复核原文件、原子替换默认登录并释放网关缓存的只读连接。这个检查不能证明服务端仍接受所有后续请求。原生界面核对切换结果后会正常退出并重新打开运行中的桌面应用，不强制退出，也不重启独立的共享服务。请在桌面端确认账号，详见[使用指南](macOS电脑端使用指南.md)。

## 本地登录文件和索引

[凭据存储](../mac/src/accounts/credentials.rs) 在数据目录的 `secrets/accounts/` 下按用户和工作区标识的摘要保存登录文件。目录权限为 `0700`，文件权限为 `0600`，内容未加密。写入采用临时文件原子替换并读回核对。读取拒绝符号链接、权限过宽的文件和身份不符的凭据。账号索引单独记录标签、计划和结果，调度器扫描计划时无需加载所有令牌。切号、额度查询与唤醒按需读取目标账号。

旧版内嵌登录数据在索引全量校验后拆分保存。旧钥匙串索引保留账号和计划，程序不读取或删除旧钥匙串。缺失凭据的默认账号可从桌面文件补齐，有待应用的新登录时保留待应用状态。其他缺失凭据的账号可重新授权。删除先写入删除意图，再删除登录文件和索引记录，意外中断后可继续。

## 剩余额度

[额度查询](../mac/src/accounts/quota.rs) 与唤醒共用隔离登录副本和令牌更新检查。打开菜单栏的连接菜单或查看「已保存账号」时，应用共用内存缓存，每批最多 6 个账号并行调用桌面内置 app-server 的 `account/rateLimits/read`，优先使用 `rateLimitsByLimitId.codex`，兼容 `rateLimits`。按 300 和 10080 分钟识别两个窗口，核对响应中提供的工作区 ID，仅返回剩余百分比和重置时间戳。原生界面只在内存中缓存结果，按本机时钟更新倒计时。到达重置时间后重新查询，不推测额度已恢复。

## 定时唤醒如何运行

本地索引分别保存账号和任务。创建任务先校验全部成员和时间，再生成独立 ID。每个任务保存名称、成员 ID、计划、下次时间和最近一轮各成员的结果。暂停会清空下次时间，保留计划。编辑、暂停、恢复、删除均按任务 ID 操作。移除账号会清理其任务成员关系和对应结果，删除空任务。

旧索引中没有任务 ID，迁移时每个有计划的账号各生成一个独立任务，保留下次时间和原有结果。迁移后账号和任务一起原子保存。即使两个账号的下次时间相同，也不会推断它们属于同一任务。

Cockpit 的[调度器](https://github.com/jlcodes99/cockpit-tools/blob/c3f2a914fabe468b95eba647b4ea113cc76ab356/src-tauri/src/modules/codex_wakeup_scheduler.rs#L181) 支持每天、每周、间隔、启动和配额重置等触发方式。[执行模块](https://github.com/jlcodes99/cockpit-tools/blob/c3f2a914fabe468b95eba647b4ea113cc76ab356/src-tauri/src/modules/codex_wakeup.rs#L2606) 可在指定账号目录中运行 Codex，提交简短提示并记录结果。这是一笔真实的模型请求，实际额度和重置规则由服务端决定。

Codex Remote 的[调度器](../mac/src/accounts/wake.rs) 按到期时间串行执行。没有计划时等待变更通知，有计划时只保留下次到期时间，每隔最多 15 秒核对系统时间，以便 Mac 从睡眠恢复后及时补跑。计划变更、登录结束或唤醒任务完成会通知调度器重新计算。每个任务可选每天、每周或间隔中的一种。到期时推进任务的下次时间，每次调用模型前从待执行队列中移除对应成员，并将进度和中断标记一起落盘。重启后继续处理尚未执行的成员。手动唤醒的队列仅保存在内存中，不改变定时任务和结果。错过多次只补跑一次。临时执行使用只读沙箱，关闭网页搜索、插件、Shell 和子代理。账号库记录最近执行时间与结果，不保留模型输出。执行中若 Codex 更新令牌，应用会保存刷新后的账号副本，只有默认登录仍与执行前一致时才同步其刷新结果。

## 验证范围

- [单元测试](../mac/src/accounts/tests.rs) 覆盖工作区区分、文件权限、输出脱敏、切换前凭据变更、异常登录和时间计算。
- [管理端集成测试](../mac/tests/accounts.rs) 使用两个模拟账号和独立进程，验证普通设置令牌无权管理账号、预登录不切号、切换与切回、重叠任务独立编辑和执行、成员移除、重启去重和中断恢复。
- [原生界面测试](../mac/tests/SettingsSmoke.swift) 检查两个窗口尺寸及计划编辑器。运行 `CODEX_REMOTE_SIGN_IDENTITY=- sh scripts/verify-mac-native.sh` 可同时验证安装包。
- 可在没有其他授权流程占用回调端口时运行 `cargo test --manifest-path mac/Cargo.toml --locked --lib desktop_login -- --ignored`。它只启动并取消隔离的登录请求，不使用真实账号完成授权。
