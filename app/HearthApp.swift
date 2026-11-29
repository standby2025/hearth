// Hearth：家里设备的菜单栏控制中心。
// - 配置：~/Library/Application Support/Hearth/config.json（设置窗口维护，后台桥启动时读取）
// - 守护同目录的 hearth_bridge.py（巴法云 MQTT 语音通道 + 设备控制）
// - 菜单栏图标点开是仪表盘：语音通道状态、设备卡片、最近记录
// - 每次触发（语音或手动）的结果都弹系统通知
import ServiceManagement
import SwiftUI
import UserNotifications

let runtimeDir = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/Hearth")
let configURL = runtimeDir.appendingPathComponent("config.json")
let bridgeConfigErrorExit: Int32 = 3

/// 编译时由 build.sh 写进 Info.plist 的版本信息（见 app/stamp-version.sh）
struct AppVersion {
    let version: String  // VERSION 文件，如 0.1.0
    let build: String    // git rev-list --count HEAD
    let commit: String   // 短 hash，可能带 -dirty

    static let current: AppVersion = {
        let info = Bundle.main.infoDictionary ?? [:]
        func value(_ key: String) -> String {
            let s = (info[key] as? String ?? "").trimmingCharacters(in: .whitespaces)
            return s.isEmpty ? "unknown" : s
        }
        return AppVersion(version: value("CFBundleShortVersionString"), build: value("CFBundleVersion"),
                          commit: value("HearthGitCommit"))
    }()

    /// 版本 0.1.0 (42 · abc1234)
    var full: String { "版本 \(version) (\(build) · \(commit))" }
    /// Hearth 0.1.0 · abc1234
    var short: String { "Hearth \(version) · \(commit)" }
}

// MARK: - Config

struct HearthConfig: Codable, Equatable {
    var bemfa: Bemfa
    var devices: [Device]

    struct Bemfa: Codable, Equatable {
        var uid: String
        var host: String = "bemfa.com"
        var port: Int = 9501
    }

    struct Device: Codable, Equatable {
        var key = UUID()  // 仅用于界面列表，不写入文件
        var type: String
        var name: String
        var ip: String
        var mac: String
        var wakeTimeout: Int
        var lgtvPath: String
        var inputs: [Input]

        enum CodingKeys: String, CodingKey {
            case type, name, ip, mac, inputs
            case wakeTimeout = "wake_timeout"
            case lgtvPath = "lgtv_path"
        }
    }

    struct Input: Codable, Equatable {
        var key = UUID()  // 仅用于界面列表，不写入文件
        var id: String     // 电视输入口编号
        var name: String
        var symbol: String
        var topics: [String]  // 巴法云主题，米家/小爱里的设备名在巴法云控制台设置

        enum CodingKeys: String, CodingKey { case id, name, symbol, topics }
    }

    static let empty = HearthConfig(
        bemfa: Bemfa(uid: ""),
        devices: [Device(type: "lgtv", name: "LG 电视", ip: "", mac: "", wakeTimeout: 30,
                         lgtvPath: "", inputs: [])])

    static func load() -> HearthConfig? {
        guard let data = try? Data(contentsOf: configURL) else { return nil }
        return try? JSONDecoder().decode(HearthConfig.self, from: data)
    }

    func save() throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try enc.encode(self)
        try FileManager.default.createDirectory(at: runtimeDir, withIntermediateDirectories: true)
        let tmp = runtimeDir.appendingPathComponent("config.json.tmp")
        FileManager.default.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600])
        _ = try FileManager.default.replaceItemAt(configURL, withItemAt: tmp)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)
    }

    var tv: Device? { devices.first { $0.type == "lgtv" } }
}

// MARK: - Hub

struct LogEntry: Identifiable {
    let id = UUID()
    let date: Date
    let source: String  // voice / manual / system
    let text: String
    let ok: Bool?
}

@MainActor
final class Hub: ObservableObject {
    static let shared = Hub()

    @Published private(set) var config: HearthConfig
    @Published var configError: String?
    @Published var voiceConnected = false
    @Published var tvPower = "unknown"
    @Published var tvInput: String?
    @Published var busyInput: String?
    @Published var pairing: String?  // nil=空闲；"waiting"=等电视上确认；其它=上次结果
    @Published var log: [LogEntry] = []
    @Published var launchAtLogin = SMAppService.mainApp.status == .enabled

    private var process: Process?
    private var stdinHandle: FileHandle?
    private var buffer = Data()
    private var quitting = false
    private var restartPending = false

    init() {
        config = HearthConfig.load() ?? .empty
    }

    func inputName(_ id: String?) -> String {
        guard let id else { return "未知输入" }
        if let i = config.tv?.inputs.first(where: { $0.id == id }) { return "\(i.name) · HDMI \(id)" }
        return "HDMI \(id)"
    }

    // MARK: bridge lifecycle

    func start() {
        guard process == nil, !quitting else { return }
        let p = Process()
        p.executableURL = runtimeDir.appendingPathComponent(".venv/bin/python")
        p.arguments = [runtimeDir.appendingPathComponent("hearth_bridge.py").path]
        p.currentDirectoryURL = runtimeDir
        let input = Pipe(), output = Pipe()
        p.standardInput = input
        p.standardOutput = output
        p.standardError = FileHandle.nullDevice  // 详细日志在 hearth_bridge.log
        output.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            Task { @MainActor in self?.ingest(data) }
        }
        p.terminationHandler = { [weak self] proc in
            Task { @MainActor in self?.bridgeEnded(status: proc.terminationStatus) }
        }
        do {
            try p.run()
            process = p
            stdinHandle = input.fileHandleForWriting
        } catch {
            append(source: "system", text: "后台桥启动失败：\(error.localizedDescription)", ok: false)
            scheduleRestart()
        }
    }

    private func bridgeEnded(status: Int32) {
        process = nil
        stdinHandle = nil
        buffer.removeAll()
        voiceConnected = false
        if quitting { return }
        if restartPending {  // 重载配置：旧进程已退出，马上起新的（不能重叠，否则同一个巴法云身份会互踢）
            restartPending = false
            start()
            return
        }
        if status == bridgeConfigErrorExit { return }  // 配置有误，等用户在设置里改好再启动
        append(source: "system", text: "后台桥退出（\(status)），5 秒后重启", ok: false)
        scheduleRestart()
    }

    private func scheduleRestart() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.start() }
    }

    private func restartBridge() {
        if process == nil { start(); return }
        restartPending = true
        try? stdinHandle?.close()  // Python 端读到 EOF 会断开 MQTT 并退出，terminationHandler 里再启动
    }

    func stop() {
        quitting = true
        try? stdinHandle?.close()
        let p = process
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { if p?.isRunning == true { p?.terminate() } }
    }

    func apply(_ newConfig: HearthConfig) throws {
        try newConfig.save()
        config = newConfig
        configError = nil
        busyInput = nil
        append(source: "system", text: "配置已保存，正在重新连接", ok: true)
        restartBridge()
    }

    private func send(_ command: String) {
        guard let h = stdinHandle, let data = (command + "\n").data(using: .utf8) else { return }
        try? h.write(contentsOf: data)
    }

    func switchTV(to input: String) {
        guard busyInput == nil, process != nil else { return }
        busyInput = input
        send("switch \(input)")
    }

    func refresh() { send("state") }

    func pairTV() {
        guard process != nil else { return }
        pairing = "waiting"
        send("pair")
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            append(source: "system", text: "开机启动设置失败：\(error.localizedDescription)", ok: false)
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    // MARK: events from the bridge (one JSON object per line)

    private func ingest(_ data: Data) {
        buffer.append(data)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = buffer.subdata(in: buffer.startIndex..<nl)
            buffer.removeSubrange(buffer.startIndex...nl)
            if let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] { handle(obj) }
        }
    }

    private func handle(_ e: [String: Any]) {
        switch e["type"] as? String {
        case "config_error":
            configError = e["msg"] as? String ?? "配置有误"
            append(source: "system", text: "配置有误：\(configError!)", ok: false)
        case "mqtt":
            let connected = e["connected"] as? Bool ?? false
            if connected != voiceConnected {
                append(source: "system", text: connected ? "语音通道已连接" : "语音通道断开", ok: connected)
            }
            voiceConnected = connected
        case "pair":
            if e["status"] as? String == "waiting" {
                pairing = "waiting"
            } else {
                let ok = e["ok"] as? Bool ?? false
                let msg = e["msg"] as? String ?? ""
                pairing = ok ? "配对成功" : "配对失败：\(msg)"
                append(source: "system", text: ok ? "电视配对成功" : "电视配对失败：\(msg)", ok: ok)
                notify(title: ok ? "电视配对成功" : "电视配对失败", body: ok ? "现在可以控制电视了" : msg)
            }
        case "tv":
            tvPower = e["power"] as? String ?? "unknown"
            tvInput = e["input"] as? String
        case "trigger":
            busyInput = e["input"] as? String
        case "result":
            let input = e["input"] as? String
            let ok = e["ok"] as? Bool ?? false
            let source = e["source"] as? String ?? "manual"
            let secs = e["secs"] as? Double ?? 0
            let woke = e["woke"] as? Bool ?? false
            let noSignal = e["no_signal"] as? Bool ?? false
            let msg = e["msg"] as? String ?? ""
            let device = config.tv?.name ?? "电视"
            busyInput = nil
            if ok { tvInput = input; tvPower = "Active" }
            var detail = String(format: "%.1f 秒", secs)
            if woke { detail += "，已唤醒\(device)" }
            if noSignal { detail += "，该口暂无信号" }
            append(source: source, text: ok ? "\(device) → \(inputName(input))（\(detail)）" : "\(device)切到 \(inputName(input)) 失败：\(msg)", ok: ok)
            notify(title: ok ? "\(device)已切到 \(inputName(input))" : "\(device)切换失败",
                   body: "\(source == "voice" ? "语音触发" : "手动触发") · \(ok ? detail : msg)")
        default:
            break
        }
    }

    func append(source: String, text: String, ok: Bool?) {
        log.insert(LogEntry(date: Date(), source: source, text: text, ok: ok), at: 0)
        if log.count > 30 { log.removeLast(log.count - 30) }
    }

    func notify(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        Task { @MainActor in
            Hub.shared.start()
            Updater.shared.start()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { Hub.shared.stop() }
    }

    // 菜单栏 App 一直算"前台"，要显式允许横幅
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound, .list])
    }
}

let menuBarGlyph = HearthGlyph.templateImage(size: 18)

@main
struct HearthApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @ObservedObject private var hub = Hub.shared

    var body: some Scene {
        MenuBarExtra {
            DashboardView().environmentObject(hub).environmentObject(Updater.shared)
        } label: {
            Image(nsImage: menuBarGlyph).opacity(hub.voiceConnected ? 1 : 0.45)
        }
        .menuBarExtraStyle(.window)

        Window("Hearth 设置", id: "settings") {
            SettingsView().environmentObject(hub).environmentObject(Updater.shared)
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.suppressed)  // 开机/登录启动时不要自己弹出来
    }
}

/// 打开设置窗口，并收起菜单栏的仪表盘（不然它会盖在设置窗口上面）
func openSettingsWindow(_ openWindow: OpenWindowAction, dismiss: DismissAction) {
    dismiss()
    openWindow(id: "settings")
    NSApplication.shared.activate()
    DispatchQueue.main.async {
        NSApplication.shared.windows.first { $0.identifier?.rawValue == "settings" || $0.title == "Hearth 设置" }?
            .makeKeyAndOrderFront(nil)
    }
}

// MARK: - Dashboard

struct DashboardView: View {
    @EnvironmentObject var hub: Hub
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            if let err = hub.configError {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(err).font(.caption)
                        Button("打开设置") { openSettingsWindow(openWindow, dismiss: dismiss) }.controlSize(.small)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.orange.opacity(0.12)))
            }
            UpdateBanner()
            if let tv = hub.config.tv { TVCard(device: tv) }
            recent
            Divider()
            HStack {
                Toggle("开机自动启动", isOn: Binding(get: { hub.launchAtLogin }, set: { hub.setLaunchAtLogin($0) }))
                    .toggleStyle(.switch).controlSize(.small)
                Spacer()
                Button("退出 Hearth") { NSApplication.shared.terminate(nil) }
                    .buttonStyle(.borderless)
            }
            .font(.callout)
            Text(AppVersion.current.short)
                .font(.caption2.monospacedDigit()).foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.top, -8)
                .help(AppVersion.current.full)
                .textSelection(.enabled)
        }
        .padding(16)
        .frame(width: 344)
        .onAppear { hub.refresh() }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable().frame(width: 30, height: 30)
            VStack(alignment: .leading, spacing: 1) {
                Text("Hearth").font(.headline)
                StatusDot(on: hub.voiceConnected, text: hub.voiceConnected ? "语音通道在线" : "语音通道离线")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button { hub.refresh() } label: { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.borderless).help("刷新设备状态")
            Button { openSettingsWindow(openWindow, dismiss: dismiss) } label: { Image(systemName: "gearshape") }
                .buttonStyle(.borderless).help("设置")
        }
    }

    private var recent: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("最近").font(.caption).foregroundStyle(.secondary)
            if hub.log.isEmpty {
                Text("还没有记录。对小爱说「打开苹果电脑」试试。")
                    .font(.caption).foregroundStyle(.tertiary)
            } else {
                ForEach(hub.log.prefix(6)) { e in LogRow(entry: e) }
            }
        }
    }
}

/// 面板里的更新提示：有新版本 / 正在更新 / 拒绝或失败的原因。不会自动安装
struct UpdateBanner: View {
    @EnvironmentObject var updater: Updater

    var body: some View {
        if let r = updater.updating {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: 2) {
                    Text("正在更新到 \(r.version)…").font(.caption.weight(.semibold))
                    Text("要重新编译，大约一两分钟；完成后 Hearth 会自动重启").font(.caption2).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .bannerStyle(Color.accentColor)
        } else if let p = updater.problem {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(p).font(.caption).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button("知道了") { updater.dismissProblem() }.controlSize(.small)
            }
            .bannerStyle(.orange)
        } else if let r = updater.available {
            HStack(spacing: 8) {
                Image(systemName: "arrow.down.circle.fill").foregroundStyle(Color.accentColor)
                Text("有新版本 \(r.version)").font(.callout.weight(.semibold))
                Spacer(minLength: 0)
                Button("更新") { Task { await updater.update() } }
                    .controlSize(.small)
                    .help("在源码目录里快进到 \(r.tag)，再运行 app/build.sh 重新编译、安装并重启 Hearth")
            }
            .bannerStyle(Color.accentColor)
        }
    }
}

extension View {
    func bannerStyle(_ color: Color) -> some View {
        padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10).fill(color.opacity(0.12)))
    }
}

/// 一个设备一张卡片；以后接入更多设备时照这个样子加
struct DeviceCard<Content: View>: View {
    let title: String
    let symbol: String
    let status: String
    let online: Bool
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: symbol).foregroundStyle(.secondary)
                Text(title).font(.subheadline.weight(.semibold))
                Spacer()
                StatusDot(on: online, text: status).font(.caption).foregroundStyle(.secondary)
            }
            content
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.045)))
    }
}

struct TVCard: View {
    @EnvironmentObject var hub: Hub
    let device: HearthConfig.Device

    var body: some View {
        DeviceCard(title: device.name, symbol: "tv", status: status, online: hub.tvPower == "Active") {
            if device.inputs.isEmpty {
                Text("还没有配置输入口").font(.caption).foregroundStyle(.secondary)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), spacing: 10)], spacing: 10) {
                    ForEach(device.inputs, id: \.key) { i in InputTile(input: i) }
                }
            }
        }
    }

    private var status: String {
        switch hub.tvPower {
        case "Active": return hub.inputName(hub.tvInput)
        case "standby": return "待机"
        case "unreachable": return "连不上"
        default: return "未知"
        }
    }
}

struct InputTile: View {
    @EnvironmentObject var hub: Hub
    let input: HearthConfig.Input

    var body: some View {
        let active = hub.tvPower == "Active" && hub.tvInput == input.id
        let busy = hub.busyInput == input.id
        Button { hub.switchTV(to: input.id) } label: {
            VStack(spacing: 5) {
                ZStack {
                    Image(systemName: input.symbol).font(.system(size: 24)).opacity(busy ? 0.25 : 1)
                    if busy { ProgressView().controlSize(.small) }
                }
                .frame(height: 28)
                Text(input.name).font(.callout.weight(.semibold)).lineLimit(1)
                Text("HDMI \(input.id)").font(.caption2).opacity(0.75)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: 10).fill(active ? Color.accentColor : Color.primary.opacity(0.06)))
            .foregroundStyle(active ? Color.white : Color.primary)
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .disabled(hub.busyInput != nil || hub.configError != nil)
        .help(busy ? "切换中…" : "切到 \(hub.inputName(input.id))")
    }
}

struct StatusDot: View {
    let on: Bool
    let text: String
    var body: some View {
        HStack(spacing: 4) {
            Circle().fill(on ? Color.green : Color.gray).frame(width: 7, height: 7)
            Text(text)
        }
    }
}

struct LogRow: View {
    let entry: LogEntry
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(entry.date, format: .dateTime.hour().minute().second())
                .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            Text(badge).font(.caption2).padding(.horizontal, 4).padding(.vertical, 1)
                .background(Capsule().fill(Color.primary.opacity(0.08)))
            Text(entry.text).font(.caption).lineLimit(2)
            Spacer(minLength: 0)
            if let ok = entry.ok {
                Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(ok ? Color.green : Color.orange)
            }
        }
    }

    private var badge: String {
        switch entry.source {
        case "voice": return "语音"
        case "manual": return "手动"
        default: return "系统"
        }
    }
}

// MARK: - Settings

let symbolChoices = ["desktopcomputer", "laptopcomputer", "macmini", "display", "tv", "appletv",
                     "gamecontroller", "play.rectangle", "server.rack", "hifispeaker"]

/// 设置窗口的编辑状态（用 ObservableObject 而不是 @State：命令行工具链没有 SwiftUI 的宏插件）
@MainActor
final class SettingsModel: ObservableObject {
    @Published var draft = HearthConfig.empty
    @Published var formID = UUID()
    @Published var showKey = false
    @Published var nicknames: [String: String] = [:]
    @Published var saveError: String?
}

struct SettingsView: View {
    @EnvironmentObject var hub: Hub
    @EnvironmentObject var updater: Updater
    @StateObject private var m = SettingsModel()

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    HStack {
                        Group {
                            if m.showKey { TextField("巴法云私钥", text: $m.draft.bemfa.uid) }
                            else { SecureField("巴法云私钥", text: $m.draft.bemfa.uid) }
                        }
                        .font(.body.monospaced())
                        Button { m.showKey.toggle() } label: { Image(systemName: m.showKey ? "eye.slash" : "eye") }
                            .buttonStyle(.borderless)
                    }
                    LabeledContent("状态") {
                        StatusDot(on: hub.voiceConnected, text: hub.voiceConnected ? "在线" : "离线")
                    }
                } header: {
                    Text("语音通道 · 巴法云")
                } footer: {
                    Text("私钥在巴法云控制台首页。小爱/米家里的设备名（昵称）也在巴法云控制台里改。")
                        .font(.caption).foregroundStyle(.secondary)
                }

                if let i = m.draft.devices.firstIndex(where: { $0.type == "lgtv" }) {
                    Section("设备 · LG 电视") {
                        TextField("名称", text: $m.draft.devices[i].name)
                        TextField("IP 地址", text: $m.draft.devices[i].ip)
                        TextField("MAC 地址（网络唤醒用）", text: $m.draft.devices[i].mac)
                        Stepper("待机唤醒最多等 \(m.draft.devices[i].wakeTimeout) 秒",
                                value: $m.draft.devices[i].wakeTimeout, in: 10...90, step: 5)
                        TextField("lgtv 脚本目录（留空使用内置）", text: $m.draft.devices[i].lgtvPath)
                        LabeledContent("配对") {
                            HStack(spacing: 8) {
                                if hub.pairing == "waiting" {
                                    ProgressView().controlSize(.small)
                                    Text("请在电视上按「允许」…").font(.caption).foregroundStyle(.secondary)
                                } else if let r = hub.pairing {
                                    Text(r).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Button("与电视配对") { hub.pairTV() }
                                    .disabled(hub.pairing == "waiting" || hub.configError != nil)
                                    .help("首次使用或更换电视时需要配对：电视上会弹出授权提示")
                            }
                        }
                    }
                    Section {
                        ForEach($m.draft.devices[i].inputs, id: \.key) { $input in
                            InputEditor(input: $input, nicknames: m.nicknames) {
                                m.draft.devices[i].inputs.removeAll { $0.key == input.key }
                            }
                        }
                        Button {
                            let next = (m.draft.devices[i].inputs.compactMap { Int($0.id) }.max() ?? 0) + 1
                            m.draft.devices[i].inputs.append(.init(id: String(next), name: "HDMI \(next)",
                                                                 symbol: "display", topics: []))
                        } label: { Label("添加输入口", systemImage: "plus") }
                    } header: {
                        Text("输入口与语音口令")
                    } footer: {
                        Text("每个输入口可以绑定多个巴法云主题（逗号分隔），对小爱说「打开 + 主题昵称」就会切过去。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }

                Section {
                    LabeledContent("Hearth") {
                        Text(AppVersion.current.full).monospacedDigit().textSelection(.enabled)
                    }
                    Toggle("自动检查更新（启动时和每 24 小时）", isOn: $updater.autoCheck)
                    LabeledContent("更新") {
                        HStack(spacing: 8) {
                            if updater.checking || updater.updating != nil { ProgressView().controlSize(.small) }
                            Text(updateStatusText).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            Button("检查更新") { Task { await updater.check(manual: true) } }
                                .disabled(updater.checking || updater.updating != nil)
                            if let r = updater.available, updater.updating == nil {
                                Button("更新到 \(r.version)") { Task { await updater.update() } }
                            }
                        }
                    }
                    if let p = updater.problem {
                        Label(p, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption).foregroundStyle(.orange)
                    }
                } header: {
                    Text("关于")
                } footer: {
                    Text("更新会在源码目录（\(updater.sourcePath ?? "未知")）里快进到新的版本 tag，再运行 app/build.sh 重新编译、安装并重启 Hearth；不会自动安装。源码目录有未提交的改动、不在 main 分支或不能快进时会拒绝。日志在运行目录的 update.log。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .id(m.formID)

            Divider()
            HStack(spacing: 10) {
                if let msg = m.saveError ?? hub.configError {
                    Label(msg, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.orange).lineLimit(2)
                }
                Spacer()
                Button("还原") { reset() }.disabled(m.draft == hub.config)
                Button("保存并应用") {
                    do { try hub.apply(m.draft); m.saveError = nil } catch { m.saveError = "保存失败：\(error.localizedDescription)" }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(m.draft == hub.config && hub.configError == nil)
            }
            .padding(12)
        }
        .frame(width: 520, height: 620)
        .onAppear { reset() }
        .task(id: m.draft.bemfa.uid) { await loadNicknames() }
    }

    private var updateStatusText: String {
        if let r = updater.updating { return "正在更新到 \(r.version)…" }
        if updater.checking { return "正在检查…" }
        var text = updater.checkResult ?? "还没有检查过"
        if let d = updater.lastChecked {
            text += " · " + d.formatted(.dateTime.month().day().hour().minute())
        }
        return text
    }

    private func reset() {
        m.draft = hub.config
        m.formID = UUID()
        m.saveError = nil
    }

    /// 读巴法云上各主题的昵称（也就是米家/小爱里的设备名），只读展示
    private func loadNicknames() async {
        let uid = m.draft.bemfa.uid.trimmingCharacters(in: .whitespaces)
        guard uid.count == 32, let url = URL(string: "https://apis.bemfa.com/va/alltopic?uid=\(uid)&type=1") else { return }
        guard let (data, _) = try? await URLSession.shared.data(from: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = obj["data"] as? [[String: Any]] else { return }
        var map: [String: String] = [:]
        for it in items { if let t = it["topic"] as? String { map[t] = it["name"] as? String ?? "" } }
        m.nicknames = map
    }
}

final class TextBox: ObservableObject { @Published var text = "" }

struct InputEditor: View {
    @Binding var input: HearthConfig.Input
    let nicknames: [String: String]
    let onDelete: () -> Void
    @StateObject private var box = TextBox()

    var body: some View {
        // 表单默认会把占位文字当左侧标签、内容靠右；这里全部隐藏标签，自己排版
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Menu {
                    ForEach(symbolChoices, id: \.self) { sym in
                        Button { input.symbol = sym } label: { Label(sym, systemImage: sym) }
                    }
                } label: {
                    Image(systemName: input.symbol).font(.system(size: 15)).frame(width: 22)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.visible)
                .fixedSize()
                .help("选择图标")

                Text("HDMI").font(.callout).foregroundStyle(.secondary)
                TextField("", text: $input.id, prompt: Text("1"))
                    .labelsHidden().textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.center).frame(width: 36)

                TextField("", text: $input.name, prompt: Text("名称，例如 PC"))
                    .labelsHidden().textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity)

                Button(role: .destructive, action: onDelete) { Image(systemName: "minus.circle.fill") }
                    .buttonStyle(.borderless).foregroundStyle(.red).help("删除这个输入口")
            }

            HStack(spacing: 8) {
                Text("语音主题").font(.callout).foregroundStyle(.secondary)
                TextField("", text: $box.text, prompt: Text("pc1006, pc2006"))
                    .labelsHidden().textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.leading)
                    .font(.callout.monospaced())
                    .frame(maxWidth: .infinity)
                    .onChange(of: box.text) { _, text in
                        input.topics = text.split(whereSeparator: { ", ，".contains($0) }).map(String.init)
                    }
            }

            if !input.topics.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(input.topics, id: \.self) { t in
                        if let n = nicknames[t], !n.isEmpty {
                            Label("「打开\(n)」", systemImage: "waveform").foregroundStyle(.secondary)
                        } else if !nicknames.isEmpty {
                            Label("\(t)：巴法云上没有这个主题", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        } else {
                            Label(t, systemImage: "waveform").foregroundStyle(.secondary)
                        }
                    }
                }
                .font(.caption)
                .labelStyle(CompactLabelStyle())
            }
        }
        .padding(.vertical, 4)
        .onAppear { box.text = input.topics.joined(separator: ", ") }
    }
}

struct CompactLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) { configuration.icon.font(.caption2); configuration.title }
    }
}
