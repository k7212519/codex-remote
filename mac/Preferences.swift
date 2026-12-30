import Foundation
import ServiceManagement

// These preferences belong to the local Mac UI, never to the remote gateway.
enum AppPreferences {
    static var defaults = UserDefaults.standard

    static var english: Bool {
        get { defaults.string(forKey: "interfaceLanguage") == "en" }
        set { defaults.set(newValue ? "en" : "zh-Hans", forKey: "interfaceLanguage") }
    }

    static var showAtLaunch: Bool {
        get { !defaults.bool(forKey: "startInMenuBar") }
        set { defaults.set(!newValue, forKey: "startInMenuBar") }
    }

    // Stable identifiers keep saved choices independent of sidebar order.
    static let pages = ["connection", "devices", "network", "password", "https", "accounts", "settings"]
    static let sidebarOrder = [0, 1, 5, 2, 3, 4, 6]
    static let settingsPage = 6
    static var startPage: Int {
        get { pages.firstIndex(of: defaults.string(forKey: "startPage") ?? "") ?? 0 }
        set {
            guard pages.indices.contains(newValue) else { return }
            defaults.set(pages[newValue], forKey: "startPage")
        }
    }
}

func tr(_ chinese: String, _ english: String) -> String {
    AppPreferences.english ? english : chinese
}

// Read the actual login item each time. macOS may require approval or the
// user may remove it independently in System Settings.
protocol LoginItem {
    var status: SMAppService.Status { get }
    func register() throws
    func unregister() throws
}
extension SMAppService: LoginItem {}

// Translate only known service messages, preserving account names, device names
// and any unrecognized diagnostic from the desktop runtime.
func serviceMessage(_ text: String) -> String {
    guard AppPreferences.english else { return text }
    return serviceEnglish[text] ?? text
}

private let serviceEnglish = [
    "等待直连会话确认恢复":"Waiting for the connected session to confirm recovery",
    "正在监测额度耗尽的任务":"Watching for quota failures",
    "等待额度恢复":"Waiting for quota to reset",
    "等待桌面释放会话或显示原对话":"Waiting for the desktop to release or show the chat",
    "已在后台发送 continue，请保持 Codex Remote 运行":"Sent continue in the background. Keep Codex Remote running.",
    "暂时无法恢复会话，将自动重试":"Cannot resume the chat yet. Will retry automatically.",
    "等待 Mac 空闲后检查原对话":"Waiting for your Mac to be idle before checking the chat",
    "会话状态已变化，等待重新检查":"Chat changed. Waiting to recheck.",
    "暂时无法核实额度，将自动重试":"Cannot verify quota. Will retry automatically.",
    "未确认发送结果，请在原对话核对":"Delivery unconfirmed. Check the original chat.",
    "账号已切换，请重新开启自动继续":"Account changed. Turn auto-continue off and on again.",
    "请为原对话设置唯一标题":"Give the original chat a unique title.",
    "请在系统设置中授权辅助功能":"Allow Accessibility access in System Settings.",
    "等待原对话空闲且无草稿":"Waiting for the chat to be idle with no draft",
    "等待原对话的消息队列清空":"Waiting for the message queue to clear",
    "已向原对话发送 continue":"Sent continue to the original chat",
    "无法检查任务，请核对登录和桌面连接":"Cannot check tasks. Verify your login and desktop connection.",
    "已从账号库和相关任务中移除账号，默认登录保持不变":"Account removed from storage and tasks. Default login unchanged.",
    "已保存默认登录":"Default login saved.",
    "已取消登录":"Sign-in canceled.",
    "已更新默认登录，请在桌面应用中核对账号":"Default login updated. Check the account in the desktop app.",
    "已经是当前账号，请刷新":"Already active. Refresh the account list.",
    "无法读写本地账号库，请检查文件和权限":"Cannot access saved accounts. Check file permissions.",
    "无法验证目标账号，请检查网络或重新登录":"Cannot verify account. Check your network or sign in again.",
    "未找到默认登录":"No default login found.",
    "正在唤醒，请稍后操作":"Wake in progress. Try again later.",
    "浏览器授权失败，请重试":"Browser authorization failed. Try again.",
    "登录地址不受支持":"Unsupported sign-in URL.",
    "登录完成但未找到文件凭据":"Signed in, but no credential file was found.",
    "登录未启动":"Sign-in did not start.",
    "登录超时，请重试":"Sign-in timed out. Try again.",
    "登录身份已变化，请重新登录":"Identity changed. Sign in again.",
    "请先完成或取消登录":"Finish or cancel sign-in first.",
    "请选择账号，不能重复选择":"Select one or more distinct accounts.",
    "请重新登录该账号":"Sign in again.",
    "账号不存在，请刷新":"Account not found. Refresh the list.",
    "账号已保存，默认登录保持不变":"Account saved. Default login unchanged.",
    "缺少本地登录，请重新添加该账号":"Login missing. Add the account again.",
    "每次最多查询 6 个账号":"Check up to six accounts at once.",
    "额度所属账号不匹配":"Quota belongs to another account.",
    "额度查询超时":"Quota request timed out.",
    "仅支持文件保存的 ChatGPT 登录，未覆盖原凭据":"Only file-based ChatGPT logins are supported. Credentials unchanged.",
    "登录信息不完整，请重新登录":"Incomplete login. Sign in again.",
    "登录已变化，请刷新后再切换":"Login changed. Refresh before switching.",
    "登录已失效，请重新登录":"Login expired. Sign in again.",
    "账号与指定的工作区不匹配":"Account does not match this workspace.",
    "账号发生变化，请重新登录":"Account changed. Sign in again.",
    "上次执行中断，结果未知":"Interrupted. Result unknown.",
    "任务不存在，请刷新":"Task not found. Refresh the list.",
    "任务名请使用 60 个字符以内的单行文字":"Use a single line of up to 60 characters.",
    "唤醒失败，请检查登录、额度和网络":"Wake failed. Check login, quota and network.",
    "唤醒成功":"Wake succeeded",
    "唤醒计划无效":"Invalid wake schedule.",
    "唤醒超时，结果未知":"Wake timed out. Result unknown.",
    "已删除唤醒任务":"Wake task deleted.",
    "已恢复唤醒任务":"Wake task resumed.",
    "已暂停唤醒任务":"Wake task paused.",
    "已更新唤醒任务":"Wake task updated.",
    "已添加唤醒任务":"Wake task added.",
    "无法启动桌面 Codex":"Could not start desktop Codex.",
    "该任务正在执行，请完成后再修改":"Wait for this task to finish before editing.",
    "请等待当前操作完成":"Wait for the current operation to finish.",
    "请设置有效时间或 1–168 小时间隔":"Enter a valid time or an interval of 1–168 hours.",
    "仅支持局域网":"Only local networks are supported.",
    "指定的桌面 Codex 程序不可用":"Selected Codex executable unavailable.",
    "未找到 ChatGPT 或 Codex 桌面应用内的 codex 程序":"Could not find Codex in the ChatGPT or Codex app.",
    "请检查授权聊天 ID":"Check allowed chat IDs.",
    "请设置两个不同的端口，范围 1024–65535":"Choose two different ports between 1024 and 65535.",
    "请选择当前局域网的 Wi-Fi 或以太网网卡":"Choose an active Wi-Fi or Ethernet interface.",
    "配置保存失败":"Could not save settings.",
    "配置无效":"Invalid configuration.",
    "配置格式无效":"Invalid configuration format.",
    "配置读取失败":"Could not load settings.",
    "启动失败，请检查网络和配置":"Could not start. Check network and settings.",
    "密码设置已保存，服务未启动，请检查网卡和端口":"Password saved. Check the interface and ports to start the service.",
    "服务尚未运行":"Service is not running.",
    "请先启用服务":"Start the service first.",
    "请先应用已保存配置":"Apply saved settings first.",
    "请手动打开系统设置":"Open System Settings manually.",
    "请输入 HTTP 或 HTTPS 公网地址，不含路径或账号":"Use a public HTTP or HTTPS URL without a path or account.",
    "密码至少 12 个字符且不超过 512 字节":"Use at least 12 characters and no more than 512 bytes.",
    "保存密码设置失败":"Could not save the password.",
    "请填写本机 PEM 文件的绝对路径（每个文件不超过 1 MiB）":"Enter absolute paths to local PEM files of up to 1 MiB each.",
    "无法读取证书或私钥文件":"Could not read the certificate or private key.",
    "请提供 PEM 证书链，站点证书放在第一项":"Provide a PEM chain with the site certificate first.",
    "请提供未加密的 PEM 私钥":"Provide an unencrypted PEM private key.",
    "证书和私钥不匹配":"Certificate and key do not match.",
    "证书已过期或尚未生效":"Certificate expired or not yet valid.",
    "请输入域名，不含协议、路径或端口":"Enter a domain without a protocol, path or port.",
    "证书不包含填写的域名":"Certificate does not cover this domain.",
    "证书无效":"Invalid certificate.",
    "保存网页协议失败":"Could not save web settings.",
    "无法监听，请检查端口和网卡":"Cannot listen. Check the port and network interface.",
    "网卡地址无效":"Invalid interface address.",
    "设备不存在":"Device not found.",
    "设备授权保存失败":"Could not save device permissions."
]
