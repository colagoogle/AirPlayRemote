#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
AirPlay Remote 命令行客户端（车机端 / PC 都能跑，只依赖标准库）

用法：
    python3 ar-client.py <iPhone IP> info
    python3 ar-client.py 192.168.1.23 tap 585 1200
    python3 ar-client.py 192.168.1.23 swipe 100 2000 900 2000 300
    python3 ar-client.py 192.168.1.23 home
    python3 ar-client.py 192.168.1.23 recents
    python3 ar-client.py 192.168.1.23 wake
    python3 ar-client.py 192.168.1.23 keepawake on
    python3 ar-client.py 192.168.1.23 gesture 0,585,2500 60,585,2500 300,585,1600

1.0.1 新增：
    python3 ar-client.py 192.168.1.23 config                 # 读配置
    python3 ar-client.py 192.168.1.23 set touchEnabled off   # 改配置（port 除外，要注销）
    python3 ar-client.py 192.168.1.23 log 200                # 最近 200 条插件日志
    python3 ar-client.py 192.168.1.23 logclear               # 清空日志

坐标一律按 iPhone 物理像素（iPhone 12 = 1170x2532），起步时用 info 确认宽高。
"""

import json
import socket
import sys
import time

PORT = 6100
TOKEN = ""          # 插件里配了 token 就填这里


class Client:
    def __init__(self, host, port=PORT, timeout=5.0):
        self.sock = socket.create_connection((host, port), timeout=timeout)
        self.sock.settimeout(timeout)
        self.buf = b""

    def send(self, obj):
        line = (json.dumps(obj, separators=(",", ":")) + "\n").encode()
        self.sock.sendall(line)

    def recv(self):
        while b"\n" not in self.buf:
            chunk = self.sock.recv(4096)
            if not chunk:
                raise ConnectionError("对端关闭连接")
            self.buf += chunk
        line, self.buf = self.buf.split(b"\n", 1)
        return json.loads(line.decode())

    def call(self, obj):
        if TOKEN:
            self.send({"op": "auth", "token": TOKEN})
            auth = self.recv()
            if not auth.get("ok"):
                raise PermissionError("token 校验失败")
        self.send(obj)
        return self.recv()

    def close(self):
        try:
            self.sock.close()
        except OSError:
            pass


def fmt(resp):
    return json.dumps(resp, ensure_ascii=False, indent=2)


def main():
    if len(sys.argv) < 3:
        print(__doc__)
        return 1

    host = sys.argv[1]
    cmd = sys.argv[2]
    args = sys.argv[3:]

    c = Client(host)
    try:
        if cmd == "info":
            print(fmt(c.call({"op": "info"})))

        elif cmd == "ping":
            t0 = time.time()
            r = c.call({"op": "ping"})
            print(fmt(r))
            print(f"往返 {(time.time() - t0) * 1000:.1f} ms")

        elif cmd == "tap":
            x, y = float(args[0]), float(args[1])
            ms = float(args[2]) if len(args) > 2 else 60
            print(fmt(c.call({"op": "tap", "x": x, "y": y, "ms": ms})))

        elif cmd == "swipe":
            x1, y1, x2, y2 = map(float, args[:4])
            ms = float(args[4]) if len(args) > 4 else 300
            print(fmt(c.call({"op": "swipe", "x1": x1, "y1": y1,
                              "x2": x2, "y2": y2, "ms": ms})))

        elif cmd == "gesture":
            pts = []
            for token in args:
                parts = [float(v) for v in token.split(",")]
                pts.append(parts)
            print(fmt(c.call({"op": "gesture", "points": pts})))

        elif cmd in ("home", "recents"):
            # 先问一下屏幕尺寸，别把坐标写死
            info = c.call({"op": "info"})
            w = float(info.get("width") or 1170)
            h = float(info.get("height") or 2532)
            x = w / 2.0
            if cmd == "home":
                # 从最底边快速上滑再抬手 -> 回主屏
                pts = [[0, x, h - 6], [50, x, h - 6],
                       [260, x, h * 0.60], [330, x, h * 0.60]]
            else:
                # 上滑到中间停住再抬手 -> 任务管理器
                pts = [[0, x, h - 6], [50, x, h - 6],
                       [320, x, h * 0.45], [1000, x, h * 0.45]]
            print(fmt(c.call({"op": "gesture", "points": pts})))

        elif cmd == "wake":
            force = "force" in args or "1" in args
            payload = {"op": "wake"}
            if force:
                payload["force"] = True
            print(fmt(c.call(payload)))

        elif cmd == "keepawake":
            on = (len(args) > 0 and args[0].lower() in ("on", "1", "true"))
            print(fmt(c.call({"op": "keepawake", "on": on})))

        elif cmd == "release":
            print(fmt(c.call({"op": "release"})))

        elif cmd == "config":
            print(fmt(c.call({"op": "config"})))

        elif cmd == "set":
            if len(args) < 2:
                print("用法：set <key> <value>，key = touchEnabled / autoKeepAwake / port / token")
                return 1
            key, raw = args[0], args[1]
            if key == "port":
                value = int(raw)
            elif key in ("touchEnabled", "autoKeepAwake"):
                value = raw.lower() in ("on", "1", "true", "yes")
            else:
                value = raw
            print(fmt(c.call({"op": "set", "key": key, "value": value})))

        elif cmd == "log":
            limit = int(args[0]) if args else 200
            r = c.call({"op": "log", "since": 0, "limit": limit})
            entries = r.get("entries") or []
            for e in entries:
                ts = time.strftime("%H:%M:%S", time.localtime(e.get("t", 0)))
                ms = int((e.get("t", 0) % 1) * 1000)
                print(f"{ts}.{ms:03d} {e.get('l', 'I')} {e.get('m', '')}")
            print(f"-- 共 {len(entries)} 条 / 缓冲 {r.get('count')} 条，last={r.get('last')}")

        elif cmd == "logclear":
            print(fmt(c.call({"op": "logclear"})))

        else:
            print(f"未知命令：{cmd}")
            print(__doc__)
            return 1

    finally:
        c.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
