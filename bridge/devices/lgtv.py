#!/usr/bin/env python3
"""LG webOS TV controller (SSAP over wss:3001), used by Hearth.

Configuration comes from the environment (Hearth passes these from config.json):
  LGTV_IP        TV IP address (required)
  LGTV_MAC       TV MAC address, for Wake-on-LAN (required for `wake`)
  LGTV_KEY_FILE  where the pairing key is stored (default: ./client-key next to this script)

Usage:
  lgtv.py inputs                 list HDMI inputs
  lgtv.py input <n|name>         switch input by number (1-4) or label ("m1", "xiaomi")
  lgtv.py screen off|on          blank / un-blank the panel (TV stays on)
  lgtv.py power off              full standby
  lgtv.py wake                   Wake-on-LAN
  lgtv.py state                  power state + current app
  lgtv.py pair                   (re)pair; the TV shows a prompt, accept it

The manifest deliberately has NO `signed`/`signatures` block: LG firmware
blacklisted the widely copied signed manifest (403 "blacklisted certificate").
Permissions live in the outer `permissions` list, which is what the on-screen
prompt grants.
"""
import asyncio, json, os, socket, ssl, sys

TV_IP = os.environ.get("LGTV_IP", "").strip()
TV_MAC = os.environ.get("LGTV_MAC", "").strip()  # may differ between the TV's wifi and ethernet interfaces
HERE = os.path.dirname(os.path.abspath(__file__))
KEY_FILE = os.environ.get("LGTV_KEY_FILE") or os.path.join(HERE, "client-key")

PERMS = ["LAUNCH", "CONTROL_INPUT_TV", "READ_INPUT_DEVICE_LIST", "READ_CURRENT_CHANNEL",
         "CONTROL_POWER", "READ_POWER_STATE", "READ_RUNNING_APPS", "READ_INSTALLED_APPS",
         "CONTROL_AUDIO", "READ_TV_CHANNEL_LIST", "CONTROL_DISPLAY",
         "CONTROL_TV_SCREEN", "CONTROL_TV_POWER", "CONTROL_TV_STANBY"]  # sic: LG spells it STANBY

CTX = ssl.create_default_context()
CTX.check_hostname = False
CTX.verify_mode = ssl.CERT_NONE  # the TV uses a self-signed cert


def die(msg, code=1):
    print(msg, file=sys.stderr)
    sys.exit(code)


def read_key():
    try:
        return open(KEY_FILE).read().strip() or None
    except OSError:
        return None


def register_msg(key):
    p = {"forcePairing": False, "pairingType": "PROMPT",
         "manifest": {"manifestVersion": 1, "appVersion": "1.0", "permissions": PERMS}}
    if key:
        p["client-key"] = key
    return {"type": "register", "id": "register_0", "payload": p}


class TV:
    def __init__(self, fresh=False):
        self.fresh = fresh  # True: register without the saved key (new pairing prompt)

    async def __aenter__(self):
        import websockets
        self.ws = await websockets.connect(f"wss://{TV_IP}:3001", ssl=CTX, open_timeout=6)
        self.n = 0
        try:
            return await self._register()
        except BaseException:
            await self.ws.close()
            raise

    async def _register(self):
        await self.ws.send(json.dumps(register_msg(None if self.fresh else read_key())))
        while True:
            try:
                r = json.loads(await asyncio.wait_for(self.ws.recv(), 90))
            except asyncio.TimeoutError:
                die("TV did not answer the pairing request in 90s (prompt not accepted?)")
            if r["type"] == "registered":
                k = r["payload"].get("client-key")
                if k and k != read_key():
                    fd = os.open(KEY_FILE, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
                    with os.fdopen(fd, "w") as f:
                        f.write(k)
                return self
            if r["type"] == "error":
                die(f"TV refused registration: {r.get('error')}")

    async def __aexit__(self, *a):
        await self.ws.close()

    async def call(self, uri, payload=None):
        self.n += 1
        rid = f"c{self.n}"
        msg = {"type": "request", "id": rid, "uri": uri}
        if payload is not None:
            msg["payload"] = payload
        await self.ws.send(json.dumps(msg))
        while True:
            r = json.loads(await asyncio.wait_for(self.ws.recv(), 15))
            if r.get("id") == rid:
                if r["type"] == "error":
                    raise RuntimeError(f"{uri}: {r.get('error')}")
                return r.get("payload", {})


async def get_inputs(tv):
    p = await tv.call("ssap://tv/getExternalInputList")
    return p.get("devices", [])


def resolve_input(arg, devices):
    a = arg.strip().lower()
    if a.isdigit():
        want = f"HDMI_{int(a)}"
        for d in devices:
            if d["id"] == want:
                return d
        die(f"no input HDMI_{a}; have: {', '.join(d['id'] for d in devices)}")
    if a.upper().startswith("HDMI_") or a.upper().startswith("HDMI"):
        digits = "".join(c for c in a if c.isdigit())
        if digits:
            return resolve_input(digits, devices)
    exact = [d for d in devices if d["label"].lower() == a]
    part = [d for d in devices if a in d["label"].lower()]
    hits = exact or part
    if len(hits) == 1:
        return hits[0]
    if not hits:
        die(f"no input matches '{arg}'; have: " + ", ".join(f"{d['id']}={d['label']}" for d in devices))
    die(f"'{arg}' is ambiguous: " + ", ".join(f"{d['id']}={d['label']}" for d in hits))


def wol():
    mac = bytes.fromhex(TV_MAC.replace(":", ""))
    pkt = b"\xff" * 6 + mac * 16
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
    for addr in ("255.255.255.255", TV_IP):
        if addr:
            s.sendto(pkt, (addr, 9))
    print(f"sent Wake-on-LAN to {TV_MAC}")


async def main(argv):
    if not argv:
        die(__doc__, 2)
    cmd, args = argv[0], argv[1:]

    if cmd == "wake":
        if not TV_MAC:
            die("LGTV_MAC is not set")
        return wol()

    if not TV_IP:
        die("LGTV_IP is not set")

    if cmd == "pair":
        print("Accept the pairing prompt on the TV (old key is kept until this succeeds)...")
        async with TV(fresh=True):
            print("paired; key saved")
        return

    if read_key() is None:
        die("no client-key; run: lgtv.py pair")

    async with TV() as tv:
        if cmd == "inputs":
            for d in await get_inputs(tv):
                print(f"{d['id']}\t{d['label']}\tplugged={d.get('hdmiPlugIn')}\tsignal={d.get('hdmiSignalExist')}")
        elif cmd == "input":
            if not args:
                die("usage: lgtv.py input <n|name>", 2)
            d = resolve_input(" ".join(args), await get_inputs(tv))
            await tv.call("ssap://tv/switchInput", {"inputId": d["id"]})
            note = "" if d.get("hdmiSignalExist") else "  (no signal on that port)"
            print(f"switched to {d['id']} ({d['label']}){note}")
        elif cmd == "screen":
            if not args or args[0] not in ("on", "off"):
                die("usage: lgtv.py screen on|off", 2)
            name = "turnOffScreen" if args[0] == "off" else "turnOnScreen"
            await tv.call(f"ssap://com.webos.service.tvpower/power/{name}", {"standbyMode": "active"})
            print(f"screen {args[0]}")
        elif cmd == "power":
            if args[:1] != ["off"]:
                die("usage: lgtv.py power off   (use 'wake' to turn on)", 2)
            await tv.call("ssap://system/turnOff")
            print("TV going to standby")
        elif cmd == "state":
            try:
                print("power:", json.dumps(await tv.call("ssap://com.webos.service.tvpower/power/getPowerState"), ensure_ascii=False))
            except RuntimeError as e:
                print("power: unavailable:", e)
            try:
                print("app:", json.dumps(await tv.call("ssap://com.webos.applicationManager/getForegroundAppInfo"), ensure_ascii=False))
            except RuntimeError as e:
                print("app: unavailable:", e)
        else:
            die(__doc__, 2)


if __name__ == "__main__":
    try:
        asyncio.run(main(sys.argv[1:]))
    except (OSError, asyncio.TimeoutError) as e:
        die(f"cannot reach TV at {TV_IP}: {e!r} (is it on? try: lgtv.py wake)")
    except RuntimeError as e:
        die(str(e))
