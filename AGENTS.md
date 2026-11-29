# AGENTS.md — Hearth 交接说明

给接手这个项目的 agent / 开发者。先读这份，再动代码。面向用户的说明在 [README.md](README.md)。
本机特有的信息（这台 Mac 的配置、用户偏好、待办）如果存在，在 `AGENTS.local.md`（不入库）。

## 项目定位

Hearth 是用户自己的"家居控制中心"（类似一个极简的 Home Assistant），形态是 macOS 菜单栏 App。
**LG 电视只是第一个接入的设备**，以后会加更多设备类型——设计和改动都要往"多设备"方向走，不要把电视写死进框架。

核心场景是**功能开关**（"打开 X" → 执行一个确定的动作），不是语音问答。

## 架构

```
小爱「打开 Mac」→ 米家（巴法云虚拟开关）→ 巴法云 MQTT → hearth_bridge.py → 设备
                                                         ↑ stdin 指令 / stdout JSON 事件
                                                    Hearth.app（菜单栏 UI、通知、守护进程）
```

| 组件 | 位置 | 说明 |
|---|---|---|
| App | `app/HearthApp.swift` | SwiftUI `MenuBarExtra`（`.window` 样式）+ 设置 `Window`。`Hub` 是单例状态中心，守护后台桥子进程 |
| 图标 | `app/HearthGlyph.swift`、`app/make_icon.swift` | 房子 + 火苗。菜单栏模板图和 App 图标共用一套路径；`build.sh` 生成 `.icns` |
| 后台桥 | `bridge/hearth_bridge.py` | paho-mqtt 订阅巴法云主题；调用设备控制器；和 App 之间走 stdin/stdout |
| LG 控制器 | `bridge/devices/lgtv.py` | SSAP over `wss://<ip>:3001` + Wake-on-LAN。配置全来自环境变量 |
| 构建 | `app/build.sh` | 编译、签名、装到 `/Applications`、同步运行目录、建 venv |
| 检查更新 / 一键更新 | `app/Updater.swift`、`scripts/update.sh` | 见下面「检查更新与一键更新」。`scripts/test-update.sh` 是它的离线测试 |
| 版本号 | `VERSION`、`app/stamp-version.sh` | `VERSION` 是版本号唯一来源；`build.sh` 调 `stamp-version.sh` 把版本、构建号（`git rev-list --count HEAD`）、短 hash（`HearthGitCommit`，有未提交改动加 `-dirty`）写进 Info.plist，不在 git 里时写 `unknown`。`app/Info.plist` 里的版本键只是占位 |

### 运行目录 `~/Library/Application Support/Hearth/`

`config.json`（唯一的配置来源，600）、`hearth_bridge.py`、`devices/lgtv.py`、`.venv/`、`lgtv-client-key`（配对密钥，600）、`hearth_bridge.log`。
更新相关：`update.sh`（`scripts/update.sh` 的副本）、`source-path`（源码目录的绝对路径，`build.sh` 每次写入）、`update.log`、`update-status`（更新进行中/失败/成功，App 读完就删）。
`build.sh` 只覆盖代码文件，**绝不能覆盖 `config.json`、密钥和日志**。

### config.json

```jsonc
{
  "bemfa": {"uid": "<32位hex私钥，同时是 MQTT client_id>", "host": "bemfa.com", "port": 9501},
  "devices": [{
    "type": "lgtv", "name": "LG 电视", "ip": "...", "mac": "...", "wake_timeout": 30,
    "lgtv_path": "",          // 空 = 用内置 devices/lgtv.py；非空 = 外部目录（有 .venv 就用它的 python）
    "inputs": [{"id": "1", "name": "PC", "symbol": "desktopcomputer", "topics": ["pc1006"]}]
  }]
}
```

App 端模型是 `HearthConfig`（Codable，`key: UUID` 只用于列表、不写文件）。目前桥和 UI 都只处理**第一个** `type == "lgtv"` 的设备。

### App ⇄ 后台桥协议

- **stdin（App → 桥）**，每行一条：`switch <输入口id>`、`state`、`pair`。**stdin EOF = 退出**（断开 MQTT 后 `os._exit(0)`）。
- **stdout（桥 → App）**，每行一个 JSON，都带 `ts`：

| type | 字段 | 含义 |
|---|---|---|
| `mqtt` | `connected`, `detail` | 巴法云连接状态 |
| `tv` | `power`（`Active`/`standby`/`unreachable`/`unknown`）, `input`, `app`, `msg` | 电视状态 |
| `trigger` | `input`, `source`（`voice`/`manual`） | 开始执行 |
| `result` | `input`, `source`, `ok`, `secs`, `woke`, `no_signal`, `msg` | 执行结果，App 据此弹通知 |
| `pair` | `status`（`waiting`/`done`）, `ok`, `msg` | 配对过程 |
| `config_error` | `msg` | 配置有误，随后以**退出码 3** 结束 |

- 日志只写 stderr 和 `hearth_bridge.log`，**stdout 只能输出 JSON 事件**。
- App 的重启规则：退出码 3 → 不重启（等用户改配置）；保存设置 → 先关 stdin、等旧进程退出、再立刻起新进程；其它退出 → 5 秒后重启。

## 检查更新与一键更新

**不下载预编译的 App**：换签名的二进制会让「本地网络」授权悄悄失效（约束 3）。「更新」= 在本机源码目录里快进到新的版本 tag，再用固定证书跑 `build.sh`。

- 更新来源是 `origin` 上的 `vX.Y.Z` tag（`git fetch --tags`），只有比 App 自己的版本（`CFBundleShortVersionString`）新才算有更新；`v1.0.0-rc1` 这类不认。合到 main 但没打 tag 的提交不会推给用户。
- App 启动时检查一次，之后每小时看一下是否距上次检查满 24 小时；设置「关于」里可以关掉自动检查、手动检查。自动检查发现新版本时弹通知（同一版本只弹一次），面板显示「有新版本 x.y.z」和「更新」。**不自动安装**。开关、上次检查时间、已通知的版本都在 UserDefaults（`local.hearth.app`），不进 `config.json`。
- 点「更新」：先跑 `update.sh preflight`（只读：工作区干净——包括没有未跟踪的文件、在 main 上、能快进到 tag），不满足就在界面上说明原因并停下。满足才用 `posix_spawn` + `POSIX_SPAWN_SETSID` + `POSIX_SPAWN_CLOEXEC_DEFAULT` 启动 `update.sh run`：新会话、只继承 0/1/2（**不能让它继承后台桥的 stdin 管道**，否则 App 退出时桥收不到 EOF，新 App 再起一个桥就会互踢）。
- `update.sh run` 先复制自己到临时文件再执行（`git merge` 和 `build.sh` 都会改写脚本本身），再做一次 preflight，`git merge --ff-only <tag>`，然后 `./app/build.sh`——单桥进程的「先退出 App → 等待 → 安装 → 再启动」顺序完全由 `build.sh` 负责，更新流程不绕过它。最后确认装好的版本对、旧 pid 已退出、新 App 已启动，才写 `state=succeeded`。失败写 `state=failed` 和原因；如果 App 已经被退出却没装上新的，会把旧的重新打开。
- App 更新期间每 2 秒读 `update-status`；启动时也读一次，显示上次更新失败的原因（`running` 但进程已不在 = 中断，也按失败显示）。
- 实测（2026-11，用一个临时的 hardened runtime 探针 App 经 `open` 启动）：普通 `Process`、`posix_spawn`+SETSID、`nohup` 三种方式起的子进程在 App 被 `osascript quit` 后都活着（被 launchd 收养），子进程里的 `osascript -e 'quit app …'` 也能退出这个 App（返回 0）。现在用 SETSID 是为了保险，不依赖这个行为。
- App 是从 launchd 启动的，PATH 很短：`update.sh run` 会把 `/opt/homebrew/bin`、`/usr/local/bin`、`~/.local/bin` 加到 PATH 前面，`build.sh` 才能找到 `uv`。
- 源码目录在「桌面」「文稿」等受保护的位置时，App 第一次检查更新时系统会弹窗问 Hearth 能否访问该文件夹，要允许。
- 测试：`./scripts/test-update.sh`（临时目录里的本地 bare 仓库 + 假 `build.sh` + 假进程名，不联网、不碰运行目录和 `/Applications`）。

## 发布流程

由**仓库所有者**发布；agent 只有在所有者明确要求时才打 tag，**测试用的 tag 绝对不要推到 GitHub**（会推给所有用户）。

1. 要发布的改动都已经合进 main，并且用 `open /Applications/Hearth.app` 实测过。
2. 在一个提交里只改 `VERSION`（如 `0.1.0` → `0.2.0`），按普通流程合进 main。
3. 在 main 上那个提交处打 tag，tag 名 = `v` + `VERSION` 的内容：`git switch main && git pull --ff-only && git tag v0.2.0 && git push origin v0.2.0`。
4. 推送 tag 之后，各台机器上的 Hearth 最晚 24 小时内会提示更新。

tag 和 `VERSION` 必须一致：不一致时更新会在安装后报「装好的 App 版本是 …」失败。已推送的 tag 不要移动或删除，有问题就发下一个版本号。

## 必须遵守的约束（踩过的坑）

1. **同一个巴法云私钥只能有一个 MQTT 连接。** client_id = 私钥，第二个连接会把第一个踢掉，表现为来回掉线。任何时候只能跑一个 `hearth_bridge.py`：调试前先退出 App；重启必须"先停后起"。检查：`pgrep -fl hearth_bridge.py`。
2. **macOS「本地网络」权限。** macOS 15+ 的后台进程访问局域网设备需要授权，否则连接报 `No route to host`（errno 65）。launchd 服务拿不到这个授权，所以项目改成了 App。App 从 `/Applications` 启动时，子进程（Python 桥）会继承 App 的授权。
   - **测试陷阱**：你的终端本身有局域网权限，直接在 shell 里运行 `Contents/MacOS/Hearth` 或桥脚本永远能连上，测不出权限问题。验证要用 `open /Applications/Hearth.app`。
3. **签名身份要固定。** macOS 按签名记住授权。临时签名每次编译身份都变，权限会悄悄失效。`build.sh` 的选择顺序：`$HEARTH_SIGN_IDENTITY` → `app/.signing-identity`（不入库）→ 钥匙串里的 `Hearth Local Signing` → 临时签名。改 bundle id（`local.hearth.app`）也会让授权失效。
4. **只有 Command Line Tools，没有 Xcode。** SwiftUI 的 `@State` 宏插件不可用（报 `SwiftUIMacros.StateMacro could not be found`），所以**视图状态用 `@StateObject` + `ObservableObject`**，不要写 `@State`。编译参数：`-parse-as-library -swift-version 5 -target arm64-apple-macos15.0`。多个 swift 文件含顶层代码时（如图标生成器），要把入口文件改名为 `main.swift` 再编译。
5. **设置窗口不能在启动时自己弹出。** 设置窗口用了 `.defaultLaunchBehavior(.suppressed)`（这是部署目标设为 macOS 15 的原因）。打开设置时要先 `dismiss()` 收起菜单栏面板，再 `openWindow` 并 `activate`。
6. **macOS 表单（`.formStyle(.grouped)`）会把 TextField 的占位文字当作左侧标签、把内容推到右侧**。需要自定义排版的行要加 `.labelsHidden()`、`.textFieldStyle(.roundedBorder)`，占位文字用 `prompt:`。
7. **LG 电视：**
   - 待机时 3001 端口开着，但会拒绝指令（`1008 Try Again Later`），只能先发 Wake-on-LAN（电视上要打开"通过 Wi‑Fi 开机"），再每 2 秒重试，最多等 `wake_timeout` 秒。实测唤醒约 9 秒。
   - 2026 年起 LG 固件拉黑了开源库常用的带签名清单（`403 blacklisted certificate`）。`lgtv.py` 用的是**不带签名的清单**，权限写在外层 `permissions`。缺权限会报 `401 insufficient permissions`，补上之后要重新配对。
   - `CONTROL_TV_STANBY` 是 LG 自己的拼写，不是笔误。
   - 短时间内连接太频繁，电视也可能回 `Try Again Later`。
8. **巴法云：**
   - 主题名的后三位决定设备类型：`006` = 开关，米家里推送的是 `on`/`off`。米家和小爱里显示的设备名是主题的**昵称**，在巴法云控制台「更多设置」里改。
   - 切换成功后，桥会向 `<topic>/set` 发 `on`/`off` 同步米家里的开关状态。按巴法云文档，`/set` 只更新状态、不推送给订阅者，**这一点没有实测验证过**。
   - "关闭 XX" 目前是空操作，这是有意为之。
   - 网页控制台每次打开主题页都会弹"增强服务"付费框，自动化操作时**只能点「取消」，不要点「提交订单」**。
9. **虚拟机共享目录（virtio-fs）**：在共享目录里编译偶尔会误报 `input file was modified during the build`，重跑一次就好；git 写配置偶尔报 `unknown error occurred while reading the configuration files`，重试即可。

## 测试方法

```sh
# 只做类型检查（快）
swiftc -parse-as-library -swift-version 5 -target arm64-apple-macos15.0 -typecheck app/HearthApp.swift app/HearthGlyph.swift app/Updater.swift

# 检查更新 / 拒绝更新 / 执行更新的离线测试（不联网、不安装）
./scripts/test-update.sh

# 编译 + 安装 + 启动
./app/build.sh

# 确认只有一个后台桥、看日志
pgrep -fl hearth_bridge.py
tail -f ~/Library/Application\ Support/Hearth/hearth_bridge.log

# 不开口模拟一次语音触发（走完整链路：巴法云 → App → 设备）
UID_=$(python3 -c "import json,os;print(json.load(open(os.path.expanduser('~/Library/Application Support/Hearth/config.json')))['bemfa']['uid'])")
curl -s https://apis.bemfa.com/va/postJsonMsg -H 'Content-Type: application/json' \
  -d "{\"uid\":\"$UID_\",\"topic\":\"<主题>\",\"type\":1,\"msg\":\"on\"}"

# 列出巴法云上的主题和昵称（设置页也是用这个接口读昵称）
curl -s "https://apis.bemfa.com/va/alltopic?uid=$UID_&type=1"

# 测配置校验（不会连 MQTT）：把桥复制到临时目录，放一个错误的 config.json，期望退出码为 3
```

- 模拟触发会**真的切换电视**。测试时尽量发给电视当前所在的输入口，或者先告诉用户。
- 不要在 App 运行时另外再起一个桥（见约束 1）。

## 扩展新设备类型

1. `bridge/devices/` 里加一个控制器，配置通过环境变量或参数传入，**不要写死任何地址**。
2. `hearth_bridge.py`：参照 `LGTV` 类写一个设备类，在 `load_config` 里按 `type` 分发；主题到动作的映射要支持多个设备（目前的 `topic_to_input` 只覆盖一台电视）；事件里加上设备标识。
3. App：`HearthConfig.Device` 现在的字段是按 lgtv 设计的，加新类型时需要调整模型（比如按类型拆分，或者加可选字段），并保证旧的 `config.json` 还能解码。仪表盘每个设备一张 `DeviceCard`，设置窗口每个设备一个 Section。
4. 更新 `config.example.json`、README 和本文档。

## 决策记录（为什么是现在这样）

- **没有用"轮询小爱对话记录"的方案**（xiaogpt / mi-gpt 那一类）：实现过，能用，但小爱总是先抢着回答；每秒都要请求小米的私有接口，有封号风险；还要应付验证码和旧版 App 标识被拒（`-127`）等问题。用户的需求是功能开关，不是问答，所以整套方案已经删除。
- **没有用 Home Assistant**：HA 接小爱用的是同一套小米云接口，同样会抢答，只是多了一层。已经装过又删掉了。
- **没有刷机**：用户的小爱音箱 Play（L05B）跑的是 NuttX 系统，没有可用的刷机方案。open-xiaoai 只支持 LX06 和 OH2P。
- **选巴法云**：它是米家正式支持的第三方平台，小爱当它是普通设备，自己回答"已打开"，不会抢答；推送延迟约 1 秒；没有账号风险。
- **App 而不是 launchd 服务**：为了拿到"本地网络"权限，见约束 2。
- **配置用 JSON 文件（600），私钥不放钥匙串**：本地自签名加上 hardened runtime 的情况下，用钥匙串会多出访问授权弹窗，私钥也会存在两个地方。
- **Python 桥保留下来，没有用 Swift 重写 MQTT 和 SSAP**：现成的代码稳定可用；自己手写 MQTT 的成本和出错风险更高。

## 规矩

- 仓库是**公开**的：不提交 `config.json`、私钥、配对密钥、IP、MAC 或个人路径。推送前扫描一遍（可参考 `.gitignore`）。
- UI 文案和文档用中文。
- 改动要切实可验证：Swift 改动至少过一遍类型检查；碰到设备或权限的改动，要用 `open` 启动的 App 实测。
