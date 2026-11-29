<p align="center"><img src="docs/icon.png" width="128" alt="Hearth"></p>

<h1 align="center">Hearth</h1>

<p align="center">一个住在 macOS 菜单栏里的小型家居控制中心：用小爱同学的语音、或者手动点一下，控制家里的设备。</p>

---

目前接入的第一个设备是 **LG webOS 电视**：对小爱说「打开 PC」「打开 Mac」，电视就切到对应的 HDMI 输入；电视在待机时会先用网络唤醒，再切过去。每次触发都会弹系统通知，菜单栏里有一个仪表盘可以看状态、手动切换、改配置。

*A tiny macOS menu-bar home hub. Say "打开 Mac" to a Xiaomi XiaoAi speaker (or click a button) and Hearth switches your LG webOS TV to that HDMI input — waking it over the network if needed. Voice commands arrive through Bemfa Cloud virtual switches bound to Mi Home.*

## 工作原理

```
小爱同学「打开 Mac」
   → 米家（巴法云虚拟开关，小爱自己回答"已打开"，没有抢答）
   → 巴法云 MQTT 推送 "on"
   → Hearth.app 守护的后台桥 hearth_bridge.py
   → LG 电视 SSAP（wss://电视:3001）切输入；待机时先发 Wake-on-LAN
```

- **语音通道**用的是 [巴法云](https://cloud.bemfa.com) 的 MQTT 虚拟设备。巴法云是米家支持的第三方平台，绑定后每个"主题"在米家里就是一个开关，小爱当它是普通设备来控制：不需要轮询小米的私有接口，也没有封号风险。
- **Hearth.app** 是一个 SwiftUI 菜单栏 App，负责界面、通知、开机启动，并把 Python 后台桥作为子进程守护起来。子进程继承 App 的「本地网络」权限——这也是它必须是一个 App、而不是 launchd 服务的原因（macOS 15 起，后台进程访问局域网设备需要授权）。
- **后台桥**（`bridge/hearth_bridge.py`）订阅巴法云主题、控制设备，通过 stdout 每行一个 JSON 事件把触发和结果告诉 App，通过 stdin 接收 App 的指令。

## 功能

- 菜单栏仪表盘：语音通道状态、设备卡片（当前输入口高亮）、手动切换、最近记录
- 每次触发（语音或手动）弹系统通知，注明耗时、是否唤醒了电视、目标口有没有信号
- 设置窗口：巴法云私钥、电视 IP/MAC、待机唤醒等待时长、输入口与语音主题的对应关系、与电视配对
- 设置页会读取巴法云上各主题的昵称，直接显示成「小爱口令：打开 XX」，主题不存在会提示
- 配置有误时给出明确提示，不会反复重启
- 开机自动启动

## 环境要求

- macOS 15 或更新，Apple Silicon
- Xcode Command Line Tools（`xcode-select --install`），不需要完整的 Xcode
- Python 3.9+（系统自带即可；装了 [uv](https://github.com/astral-sh/uv) 会优先用它）
- 一台 LG webOS 电视，和 Mac 在同一个局域网
- 巴法云账号 + 米家账号 + 小爱音箱（只想手动点按钮的话，巴法云可以先不配）

## 安装

```sh
git clone <this repo> hearth && cd hearth
./scripts/create-signing-identity.sh   # 可选但推荐，见下文
./app/build.sh
```

`build.sh` 会编译并签名 `Hearth.app`，安装到 `/Applications` 并启动；同时在 `~/Library/Application Support/Hearth/` 准备好后台桥和它的 Python 虚拟环境。重复运行 `build.sh` 不会覆盖你的配置、配对密钥和日志。

**关于签名**：macOS 按签名记住 App 的「本地网络」「通知」授权。临时签名（ad-hoc）每次编译身份都会变，重新编译后要重新授权。`scripts/create-signing-identity.sh` 会生成一个只在本机使用的自签证书 `Hearth Local Signing`，`build.sh` 自动用它。也可以用环境变量 `HEARTH_SIGN_IDENTITY` 或 `app/.signing-identity` 文件指定别的证书。

版本号在仓库根目录的 `VERSION` 文件里。编译时 `build.sh` 会把版本、构建号（提交数）和 commit 写进 App，设置窗口的「关于」和菜单栏面板底部都能看到，例如 `版本 0.1.0 (42 · abc1234)`；有未提交的改动时 commit 后面带 `-dirty`，不在 git 仓库里编译时显示 `unknown`。

首次启动会请求两个权限，都要允许：**通知**、**本地网络**。没有弹窗的话去「系统设置 → 隐私与安全性 → 本地网络 / 通知」里打开 Hearth。

## 配置

点菜单栏的 Hearth 图标 → 右上角 ⚙️ 打开设置。所有配置保存在 `~/Library/Application Support/Hearth/config.json`（权限 600），格式见 [`config.example.json`](config.example.json)。

### 1. 电视

1. 填电视的 **IP 地址**和 **MAC 地址**（路由器后台或电视「设置 → 网络」里能看到；有线和无线的 MAC 不一样，填正在用的那个）。
2. 点 **与电视配对**，在电视上用遥控器按「允许」。配对密钥保存在运行目录的 `lgtv-client-key`。
3. 想让待机的电视也能被唤醒，需要在电视上打开 **通过 Wi‑Fi 开机**（webOS 23 在「设置 → 常规 → 外部设备 → 移动设备开机」附近，不同年份的菜单位置略有差异）。

### 2. 语音（巴法云 + 米家 + 小爱）

1. 在 [巴法云控制台](https://cloud.bemfa.com) 的 **MQTT 设备云** 里，用「自定义主题」创建主题。**主题名以 `006` 结尾**表示开关类设备，例如 `pc1006`。然后在「更多设置」里改**昵称**——昵称就是米家和小爱里的设备名，例如「台式机」。
2. 同一个输入口可以建多个主题、起不同的昵称，让小爱认更多说法（例如「台式机」「主机」「PC」都切到 HDMI 1）。
3. 米家 App → 添加设备 → 连接其他平台 → 巴法云，授权后同步设备。要用绑定了小爱音箱的那个小米账号。
4. 把巴法云控制台首页的 **私钥** 填进 Hearth 设置，在「输入口与语音口令」里把主题填到对应的输入口。
5. 对小爱说「打开 台式机」。「关闭 XX」目前不做任何操作。

## 版本和更新

设置窗口的「关于」和菜单栏面板底部显示当前版本，例如 `版本 0.1.0 (42 · abc1234)`：`0.1.0` 来自仓库根目录的 `VERSION`，`42` 是提交数，`abc1234` 是 commit（有未提交的改动时带 `-dirty`，不在 git 仓库里编译时显示 `unknown`）。

Hearth 不下载预编译的 App——换了签名，「本地网络」授权会悄悄失效。更新是在你本机的源码目录里拉新代码、再用你自己的证书重新编译：

- **检查更新**：启动时检查一次，之后每 24 小时一次，看 GitHub 上有没有比当前版本新的 `v*` tag（例如 `v0.2.0`）。设置「关于」里可以关掉自动检查，也可以手动点「检查更新」。只有打了版本 tag 的才算新版本。
- **发现新版本**：弹一条通知，菜单栏面板显示「有新版本 x.y.z」和「更新」按钮。不会自动安装。
- **点「更新」**：Hearth 先检查源码目录（就是你运行 `./app/build.sh` 的那个目录）——没有未提交的改动或未跟踪的文件、在 `main` 分支上、能快进到新版本。任何一项不满足都会停下并告诉你原因，不会动你的代码。满足的话，它会在后台执行 `git merge --ff-only <tag>` 和 `./app/build.sh`：重新编译、安装，然后自动重启 Hearth（后台桥也会重启）。整个过程大约一两分钟。
- **出问题时**：日志在 `~/Library/Application Support/Hearth/update.log`。更新失败时，面板和设置里会显示原因（如果 Hearth 被重启了，下次启动时显示）。也可以随时在源码目录里手动 `git pull && ./app/build.sh`。
- 如果源码目录放在「桌面」或「文稿」里，第一次检查更新时系统会问 Hearth 能否访问这个文件夹，需要允许。
- 配置、配对密钥和日志在更新时都不会被改动。

## 排错

| 现象 | 原因 / 解决 |
|---|---|
| 切换失败，日志里是 `No route to host` | 没有「本地网络」权限。到系统设置里给 Hearth 打开；如果刚换过签名，需要重新授权。 |
| 电视待机时切不过去 | 电视没打开「通过 Wi‑Fi 开机」，或 MAC 填错了。电视待机时会拒绝指令（`Try Again Later`），只能靠网络唤醒。 |
| 语音通道离线 | 私钥填错；或者有另一个程序用同一个私钥连着巴法云——同一个私钥只能有一个连接，会互相踢下线。 |
| 小爱说「已打开」但电视没反应 | 看设置页里该主题有没有被标成「巴法云上没有这个主题」；再看日志 `~/Library/Application Support/Hearth/hearth_bridge.log`。 |
| 设置页提示配置有误 | 按提示修改后点「保存并应用」。 |

## 项目结构

```
app/                    SwiftUI 菜单栏 App
  HearthApp.swift       仪表盘、设置窗口、后台桥守护
  HearthGlyph.swift     标志图形（App 图标和菜单栏图标共用）
  make_icon.swift       生成 App 图标
  build.sh              编译、签名、安装、准备运行目录
  Updater.swift         检查更新、一键更新
  stamp-version.sh      把版本号写进 Info.plist（build.sh 调用）
bridge/
  hearth_bridge.py      后台桥：巴法云 MQTT ↔ 设备
  devices/lgtv.py       LG webOS 电视控制（SSAP + Wake-on-LAN）
scripts/
  create-signing-identity.sh
  update.sh             检查更新 / 一键更新（App 调用，也可以单独跑）
  test-update.sh        update.sh 的离线测试
config.example.json
VERSION                 版本号
```

开发备注：只用命令行工具链编译时没有 SwiftUI 的宏插件，所以视图里用 `@StateObject` + `ObservableObject`，没有用 `@State`。

## 已知限制

- 目前只支持一台 LG 电视，配置格式已经按多设备设计（`devices` 数组），其它设备类型还没实现。
- 巴法云的私钥以明文保存在本机配置文件里（权限 600）。
- LG 在 2026 年的固件里拉黑了开源库常用的签名清单，`lgtv.py` 用的是不带签名的清单，权限写在外层 `permissions`；以后固件再变可能需要调整。

## License

[MIT](LICENSE)
