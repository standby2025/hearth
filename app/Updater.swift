// 检查更新 / 一键从源码更新。
// 不下载预编译的 App：macOS 按签名记住「本地网络」授权，换签名的二进制会让权限悄悄失效。
// 所以「更新」= 在本机源码目录里快进到新的版本 tag，再用固定证书跑 build.sh。
// 具体的 git 操作都在 scripts/update.sh 里（build.sh 把它装到运行目录，也可以单独跑来测试）：
//   check     拉取 v* tag，比当前版本新才算有更新
//   preflight 工作区干净、在 main、能快进，任何一项不满足就拒绝（只读）
//   run       git merge --ff-only <tag> + ./app/build.sh，由 App 用脱离自己的方式启动
// 设置（自动检查开关、上次检查时间、已通知过的版本）放在 UserDefaults，不进 config.json（那是后台桥的配置）。
import Darwin
import Foundation

let updateScriptURL = runtimeDir.appendingPathComponent("update.sh")
let updateStatusURL = runtimeDir.appendingPathComponent("update-status")
let updateLogURL = runtimeDir.appendingPathComponent("update.log")
let sourcePathURL = runtimeDir.appendingPathComponent("source-path")

@MainActor
final class Updater: ObservableObject {
    static let shared = Updater()

    struct Release: Equatable {
        let tag: String      // v0.2.0
        let version: String  // 0.2.0
    }

    private enum Keys {
        static let autoCheck = "autoCheckUpdates"
        static let lastChecked = "lastUpdateCheck"
        static let notified = "notifiedUpdateVersion"
    }
    private static let checkInterval: TimeInterval = 24 * 3600

    @Published private(set) var available: Release?
    @Published private(set) var checking = false
    @Published private(set) var updating: Release?
    /// 显示在面板和设置里的问题：拒绝更新的原因、上次更新失败的原因
    @Published private(set) var problem: String?
    /// 上次检查的结果，只在设置里显示
    @Published private(set) var checkResult: String?
    @Published private(set) var lastChecked: Date?
    @Published var autoCheck: Bool {
        didSet {
            UserDefaults.standard.set(autoCheck, forKey: Keys.autoCheck)
            if autoCheck { checkIfDue() }
        }
    }

    private var tick: Timer?
    private var poll: Timer?
    private var spawnedAt: Date?

    init() {
        let d = UserDefaults.standard
        autoCheck = d.object(forKey: Keys.autoCheck) as? Bool ?? true
        lastChecked = d.object(forKey: Keys.lastChecked) as? Date
    }

    /// 源码目录（build.sh 写在运行目录的 source-path 里）
    var sourcePath: String? {
        guard let s = try? String(contentsOf: sourcePathURL, encoding: .utf8) else { return nil }
        let p = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return p.isEmpty ? nil : p
    }

    func start() {
        readStatus()
        if autoCheck && updating == nil { Task { await check(manual: false) } }
        // 每小时看一眼是否到了 24 小时；用比较时间的方式，睡眠唤醒后也不会漏
        tick = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { _ in
            Task { @MainActor in Updater.shared.checkIfDue() }
        }
    }

    private func checkIfDue() {
        guard autoCheck, !checking, updating == nil else { return }
        if let last = lastChecked, Date().timeIntervalSince(last) < Self.checkInterval { return }
        Task { await check(manual: false) }
    }

    // MARK: 检查

    func check(manual: Bool) async {
        guard !checking, updating == nil else { return }
        guard let src = sourcePath, FileManager.default.fileExists(atPath: updateScriptURL.path) else {
            checkResult = "找不到源码目录：在源码目录里运行一次 ./app/build.sh 就会记下它"
            return
        }
        checking = true
        let r = await runUpdateScript(["check", src, AppVersion.current.version])
        checking = false
        lastChecked = Date()
        UserDefaults.standard.set(lastChecked, forKey: Keys.lastChecked)

        switch r["status"] {
        case "available":
            let rel = Release(tag: r["tag"] ?? "", version: r["version"] ?? "")
            available = rel
            checkResult = "有新版本 \(rel.version)"
            // 同一个版本只通知一次；手动检查不弹通知（界面上已经能看到）
            if !manual && UserDefaults.standard.string(forKey: Keys.notified) != rel.version {
                UserDefaults.standard.set(rel.version, forKey: Keys.notified)
                Hub.shared.notify(title: "Hearth 有新版本 \(rel.version)", body: "点菜单栏的 Hearth 图标，再点「更新」。更新会重新编译并重启 Hearth。")
            }
        case "uptodate":
            available = nil
            checkResult = "已是最新版本"
        default:
            checkResult = "检查失败：\(r["msg"] ?? "未知错误")"
        }
    }

    // MARK: 更新

    func update() async {
        guard let rel = available, updating == nil, !checking else { return }
        guard let src = sourcePath else { problem = "找不到源码目录，没有更新"; return }
        problem = nil
        // 先做只读检查：工作区干净、在 main、能快进。不满足就停下，不碰源码目录
        let r = await runUpdateScript(["preflight", src, rel.tag])
        guard r["status"] == "ok" else {
            problem = "没有更新：\(r["msg"] ?? "检查源码目录失败")"
            return
        }
        // 用新会话启动，不和 App 绑在一起：build.sh 会先退出 App，再安装、再启动新的
        let args = ["/bin/zsh", "-f", updateScriptURL.path, "run", src, rel.tag, String(getpid())]
        if let err = spawnDetached(args, logPath: updateLogURL.path) {
            problem = "启动更新失败：\(err)"
            return
        }
        updating = rel
        spawnedAt = Date()
        Hub.shared.append(source: "system", text: "开始更新到 \(rel.version)：编译完成后 Hearth 会自动重启", ok: nil)
        startPolling()
    }

    func dismissProblem() { problem = nil }

    private func startPolling() {
        poll?.invalidate()
        poll = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
            Task { @MainActor in Updater.shared.readStatus() }
        }
    }

    private func stopPolling() {
        poll?.invalidate()
        poll = nil
    }

    /// 读 update-status：运行中轮询；启动时读一次，显示上次更新的结果
    private func readStatus() {
        guard let s = parseUpdateStatus() else {
            // 刚启动更新脚本时它还没写状态；半分钟都没写说明没跑起来
            if updating != nil, let t = spawnedAt, Date().timeIntervalSince(t) > 30 {
                finishFailed(version: updating?.version ?? "", msg: "更新脚本没有运行，详见运行目录的 update.log")
            }
            return
        }
        let rel = Release(tag: s["tag"] ?? "", version: s["version"] ?? "")
        switch s["state"] {
        case "running":
            if let pid = Int32(s["pid"] ?? ""), kill(pid, 0) == 0 {
                if updating == nil { updating = rel; startPolling() }  // 例如更新途中 App 被重新打开
            } else {
                try? FileManager.default.removeItem(at: updateStatusURL)
                finishFailed(version: rel.version, msg: "更新中断了（更新进程已退出），详见运行目录的 update.log")
            }
        case "failed":
            try? FileManager.default.removeItem(at: updateStatusURL)
            finishFailed(version: rel.version, msg: s["msg"] ?? "未知错误")
        case "succeeded":
            guard rel.version == AppVersion.current.version else { return }  // 旧 App 还没退出时不处理
            try? FileManager.default.removeItem(at: updateStatusURL)
            stopPolling()
            updating = nil
            available = nil
            problem = nil
            Hub.shared.append(source: "system", text: "已更新到 \(rel.version)", ok: true)
            Hub.shared.notify(title: "Hearth 已更新到 \(rel.version)", body: AppVersion.current.full)
        default:
            break
        }
    }

    private func finishFailed(version: String, msg: String) {
        stopPolling()
        updating = nil
        problem = "更新到 \(version) 失败：\(msg)"
        Hub.shared.append(source: "system", text: problem!, ok: false)
        Hub.shared.notify(title: "Hearth 更新失败", body: msg)
    }
}

// MARK: - 调用 update.sh

/// key=value 每行一个
private func parseKeyValues(_ text: String) -> [String: String] {
    var map: [String: String] = [:]
    for line in text.split(separator: "\n") {
        guard let eq = line.firstIndex(of: "=") else { continue }
        map[String(line[..<eq])] = String(line[line.index(after: eq)...])
    }
    return map
}

private func parseUpdateStatus() -> [String: String]? {
    guard let s = try? String(contentsOf: updateStatusURL, encoding: .utf8) else { return nil }
    let map = parseKeyValues(s)
    return map["state"] == nil ? nil : map
}

/// 跑 update.sh 的 check / preflight，返回解析好的输出
private func runUpdateScript(_ args: [String]) async -> [String: String] {
    await withCheckedContinuation { cont in
        DispatchQueue.global().async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/zsh")
            p.arguments = ["-f", updateScriptURL.path] + args  // -f：不读用户的 zsh 启动文件，免得混进输出
            p.currentDirectoryURL = runtimeDir
            let out = Pipe()
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            p.standardInput = FileHandle.nullDevice
            do { try p.run() } catch {
                cont.resume(returning: ["status": "error", "msg": "无法运行 update.sh：\(error.localizedDescription)"])
                return
            }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            var map = parseKeyValues(String(decoding: data, as: UTF8.self))
            if map["status"] == nil { map = ["status": "error", "msg": "update.sh 没有输出（退出码 \(p.terminationStatus)）"] }
            cont.resume(returning: map)
        }
    }
}

/// 在新会话里启动一个进程（posix_spawn + SETSID），stdin 接 /dev/null、stdout/stderr 追加到日志。
/// CLOEXEC_DEFAULT：除了 0/1/2 不继承 App 的任何文件描述符——尤其是后台桥的 stdin 管道，
/// 否则 App 退出时桥收不到 EOF，新 App 再起一个桥就会和它互踢（约束 1）。
/// 返回 nil 表示成功，否则是错误描述。
private func spawnDetached(_ args: [String], logPath: String) -> String? {
    var attr: posix_spawnattr_t? = nil
    var actions: posix_spawn_file_actions_t? = nil
    guard posix_spawnattr_init(&attr) == 0 else { return "posix_spawnattr_init 失败" }
    defer { posix_spawnattr_destroy(&attr) }
    guard posix_spawn_file_actions_init(&actions) == 0 else { return "posix_spawn_file_actions_init 失败" }
    defer { posix_spawn_file_actions_destroy(&actions) }
    posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
    posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
    posix_spawn_file_actions_addopen(&actions, 1, logPath, O_WRONLY | O_CREAT | O_APPEND, 0o644)
    posix_spawn_file_actions_adddup2(&actions, 1, 2)

    var cargs: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) } + [nil]
    defer { for a in cargs { free(a) } }
    var pid: pid_t = 0
    let rc = posix_spawn(&pid, args[0], &actions, &attr, &cargs, environ)
    guard rc == 0 else { return String(cString: strerror(rc)) }
    // 更新失败时脚本会在 App 还活着的时候退出，收掉它免得留下僵尸进程
    DispatchQueue.global().async { var st: Int32 = 0; waitpid(pid, &st, 0) }
    return nil
}
