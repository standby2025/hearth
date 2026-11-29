"""Hearth 的后台桥：巴法云虚拟开关 -> 家里的设备（目前支持 LG 电视切输入）。

小爱/米家 "打开台式机" -> 巴法云 MQTT 推送 "on" -> 这里执行 lgtv input 1。

所有配置都在同目录的 config.json（由 Hearth.app 的设置界面维护）。
由 Hearth.app 作为子进程运行和守护（App 有"本地网络"权限，子进程继承）：
- stdout：每行一个 JSON 事件，给 App 显示和发通知
- stdin：App 发来的指令，每行一个："switch <输入口>" / "state" / "pair"；stdin 关闭即退出
配置有问题时输出 {"type": "config_error"} 并以退出码 3 结束，App 不会反复重启。
"""
from __future__ import annotations  # 兼容 macOS 自带的 Python 3.9

import json
import logging
import os
import re
import subprocess
import sys
import threading
import time
from pathlib import Path

import paho.mqtt.client as mqtt

HERE = Path(__file__).resolve().parent
CONFIG_PATH = HERE / "config.json"
EXIT_CONFIG_ERROR = 3

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s %(levelname)s %(message)s",
    handlers=[logging.FileHandler(HERE / "hearth_bridge.log", encoding="utf-8"), logging.StreamHandler(sys.stderr)],
)
log = logging.getLogger("hearth")
lock = threading.Lock()
out_lock = threading.Lock()
client: mqtt.Client | None = None


def emit(**event):
    event["ts"] = time.time()
    with out_lock:
        sys.stdout.write(json.dumps(event, ensure_ascii=False) + "\n")
        sys.stdout.flush()


class ConfigError(Exception):
    pass


class LGTV:
    """一台 LG 电视：输入口、对应的巴法主题、lgtv 脚本调用。"""

    def __init__(self, d: dict):
        self.name = d.get("name") or "LG 电视"
        self.ip = (d.get("ip") or "").strip()
        self.mac = (d.get("mac") or "").strip()
        self.wake_timeout = int(d.get("wake_timeout") or 30)
        custom = (d.get("lgtv_path") or "").strip()
        if custom:  # 使用外部的 lgtv.py（它自己管理配对密钥；有 .venv 就用它的 Python）
            base = Path(os.path.expanduser(custom))
            venv_py = base / ".venv/bin/python"
            self.cmd = [str(venv_py if venv_py.exists() else sys.executable), str(base / "lgtv.py")]
            self.key_file = None
        else:  # 默认使用内置的 devices/lgtv.py，配对密钥存在运行目录
            base = HERE / "devices"
            self.cmd = [sys.executable, str(base / "lgtv.py")]
            self.key_file = str(HERE / "lgtv-client-key")
        self.inputs = {str(i.get("id")): i for i in d.get("inputs") or []}
        self.topic_to_input = {t: iid for iid, i in self.inputs.items() for t in i.get("topics") or []}

        if not re.fullmatch(r"\d{1,3}(\.\d{1,3}){3}", self.ip):
            raise ConfigError(f"{self.name}：IP 地址格式不对（{self.ip or '空'}）")
        if not re.fullmatch(r"[0-9a-fA-F]{2}([:-][0-9a-fA-F]{2}){5}", self.mac):
            raise ConfigError(f"{self.name}：MAC 地址格式不对（{self.mac or '空'}）")
        if not Path(self.cmd[1]).exists():
            raise ConfigError(f"{self.name}：找不到 lgtv.py（{base}）")
        if not self.inputs:
            raise ConfigError(f"{self.name}：至少要配置一个输入口")

    def run(self, *args: str, timeout: int = 20) -> subprocess.CompletedProcess:
        env = dict(os.environ, LGTV_IP=self.ip, LGTV_MAC=self.mac)
        if self.key_file:
            env["LGTV_KEY_FILE"] = self.key_file
        try:
            return subprocess.run(self.cmd + list(args), capture_output=True, text=True, timeout=timeout, env=env)
        except subprocess.TimeoutExpired:
            return subprocess.CompletedProcess(self.cmd + list(args), 1, "", "timeout")


def load_config() -> tuple[dict, LGTV]:
    try:
        cfg = json.loads(CONFIG_PATH.read_text(encoding="utf-8"))
    except FileNotFoundError:
        raise ConfigError("还没有配置文件，请在 Hearth 设置里填写")
    except json.JSONDecodeError as e:
        raise ConfigError(f"配置文件不是合法的 JSON：{e}")
    bemfa = cfg.get("bemfa") or {}
    if not re.fullmatch(r"[0-9a-fA-F]{32}", (bemfa.get("uid") or "").strip()):
        raise ConfigError("巴法云私钥没填或格式不对（应为 32 位十六进制）")
    tvs = [d for d in cfg.get("devices") or [] if d.get("type") == "lgtv"]
    if not tvs:
        raise ConfigError("没有配置 LG 电视")
    return bemfa, LGTV(tvs[0])


def tail(r: subprocess.CompletedProcess) -> str:
    text = (r.stdout or r.stderr).strip()
    return text.splitlines()[-1][-200:] if text else ""


def switch_input(tv: LGTV, inp: str, source: str):
    emit(type="trigger", input=inp, source=source)
    with lock:  # 连续触发时排队，避免同时连电视
        t0 = time.time()
        woke = False
        r = tv.run("input", inp)
        if r.returncode != 0:
            log.warning("input %s failed (%s), trying wake-on-lan", inp, tail(r))
            woke = True
            tv.run("wake")
            deadline = time.time() + tv.wake_timeout  # 电视开机后 SSAP 才接受指令，每 2 秒重试一次
            while time.time() < deadline:
                time.sleep(2)
                r = tv.run("input", inp)
                if r.returncode == 0:
                    break
        secs = time.time() - t0
        log.info("input %s -> rc=%s %.1fs %s", inp, r.returncode, secs, tail(r))
        emit(type="result", input=inp, source=source, ok=r.returncode == 0, secs=round(secs, 1),
             woke=woke, msg=tail(r), no_signal="no signal" in (r.stdout or ""))
    if r.returncode == 0 and client is not None:
        sync_states(tv, client, inp)
    report_state(tv)


def pair(tv: LGTV):
    """重新配对：电视上会弹出授权提示，需要在 90 秒内用遥控器确认。"""
    emit(type="pair", status="waiting")
    with lock:
        r = tv.run("pair", timeout=100)
    emit(type="pair", status="done", ok=r.returncode == 0, msg=tail(r))
    if r.returncode == 0:
        report_state(tv)


def report_state(tv: LGTV):
    r = tv.run("state", timeout=10)
    if r.returncode != 0:
        msg = tail(r)
        # 待机时电视还在线但拒绝指令；连不上则多半是 IP 错了或电视断网
        power = "standby" if "Try Again Later" in msg else "unreachable"
        emit(type="tv", power=power, input=None, msg=msg)
        return
    power, app = "unknown", ""
    for line in r.stdout.splitlines():
        if line.startswith("power:"):
            power = json.loads(line.split(":", 1)[1]).get("state", "unknown")
        elif line.startswith("app:"):
            app = json.loads(line.split(":", 1)[1]).get("appId", "")
    inp = app.rsplit("hdmi", 1)[1] if "com.webos.app.hdmi" in app else None
    emit(type="tv", power=power, input=inp, app=app)


def sync_states(tv: LGTV, c: mqtt.Client, active: str):
    """让米家里的开关状态和电视一致：当前输入口的主题为 on，其余为 off。
    发到 <topic>/set 只更新状态，不会再推给订阅者，避免回环。"""
    for topic, iid in tv.topic_to_input.items():
        c.publish(f"{topic}/set", "on" if iid == active else "off")


def stdin_loop(tv: LGTV):
    for line in sys.stdin:
        parts = line.split()
        if not parts:
            continue
        if parts[0] == "switch" and len(parts) > 1 and parts[1] in tv.inputs:
            threading.Thread(target=switch_input, args=(tv, parts[1], "manual"), daemon=True).start()
        elif parts[0] == "state":
            threading.Thread(target=report_state, args=(tv,), daemon=True).start()
        elif parts[0] == "pair":
            threading.Thread(target=pair, args=(tv,), daemon=True).start()
    log.info("stdin closed, exiting")  # App 退出或重载配置时关闭 stdin，跟着退出，避免残留同名 MQTT 客户端
    if client is not None:
        client.disconnect()
    os._exit(0)  # 在子线程里，sys.exit 只会结束本线程


def main():
    global client
    try:
        bemfa, tv = load_config()
    except ConfigError as e:
        log.error("config error: %s", e)
        emit(type="config_error", msg=str(e))
        sys.exit(EXIT_CONFIG_ERROR)

    def on_connect(c, userdata, flags, reason_code, properties=None):
        log.info("connected to bemfa: %s", reason_code)
        emit(type="mqtt", connected=not reason_code.is_failure, detail=str(reason_code))
        for t in tv.topic_to_input:
            c.subscribe(t, qos=1)

    def on_disconnect(c, userdata, flags, reason_code, properties=None):
        log.warning("disconnected from bemfa: %s", reason_code)
        emit(type="mqtt", connected=False, detail=str(reason_code))

    def on_message(c, userdata, msg):
        payload = msg.payload.decode(errors="ignore").strip().lower()
        inp = tv.topic_to_input.get(msg.topic)
        log.info("recv %s: %s", msg.topic, payload)
        if inp is None:
            return
        if payload.startswith("on"):
            threading.Thread(target=switch_input, args=(tv, inp, "voice"), daemon=True).start()
        else:
            log.info("ignore '%s' (关闭 不做任何操作)", payload)

    client = mqtt.Client(mqtt.CallbackAPIVersion.VERSION2, client_id=bemfa["uid"].strip())
    client.on_connect = on_connect
    client.on_disconnect = on_disconnect
    client.on_message = on_message
    client.reconnect_delay_set(min_delay=1, max_delay=60)
    threading.Thread(target=stdin_loop, args=(tv,), daemon=True).start()
    threading.Thread(target=report_state, args=(tv,), daemon=True).start()
    client.connect_async(bemfa.get("host") or "bemfa.com", int(bemfa.get("port") or 9501), keepalive=60)
    client.loop_forever(retry_first_connection=True)


if __name__ == "__main__":
    main()
