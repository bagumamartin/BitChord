"""One HTTP proxy and one SOCKS5 proxy, both with an optional login, in front of
a small origin that serves a file and echoes web socket text.

Every name is sent to the origin, so the checks can ask for hosts that do not
exist: only a request that really went through a proxy can be answered."""
import base64, hashlib, socket, struct, sys, threading

BODY = bytes(i * 7 % 251 for i in range(300_000))
LOGIN = (b"listener", b"s3cret:word")
seen = []

def serve(handler):
    s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("127.0.0.1", 0)); s.listen(64)
    def loop():
        while True:
            c, _ = s.accept()
            threading.Thread(target=guard, args=(handler, c), daemon=True).start()
    threading.Thread(target=loop, daemon=True).start()
    return s.getsockname()[1]

def guard(handler, c):
    try: handler(c)
    except (OSError, EOFError, ValueError): pass
    finally: c.close()

def head(c):
    data = b""
    while not data.endswith(b"\r\n\r\n"):
        b = c.recv(1)
        if not b: raise EOFError
        data += b
    return data

def exact(c, n):
    data = b""
    while len(data) < n:
        b = c.recv(n - len(data))
        if not b: raise EOFError
        data += b
    return data

def headers(raw):
    out = {}
    for line in raw.split(b"\r\n")[1:]:
        if b":" in line:
            k, v = line.split(b":", 1); out[k.strip().lower()] = v.strip()
    return out

def origin(c):
    while True:
        h = headers(head(c))
        if h.get(b"upgrade", b"").lower() == b"websocket":
            key = base64.b64encode(hashlib.sha1(h[b"sec-websocket-key"] + b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11").digest())
            c.sendall(b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " + key + b"\r\n\r\n")
            _, n = exact(c, 2); n &= 127
            mask = exact(c, 4); text = bytes(b ^ mask[i % 4] for i, b in enumerate(exact(c, n)))
            c.sendall(bytes([0x81, n]) + text); c.recv(64); return
        c.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: audio/flac\r\nContent-Length: %d\r\n\r\n" % len(BODY) + BODY)

def pump(a, b):
    def one(x, y):
        try:
            while (d := x.recv(65536)): y.sendall(d)
        except OSError: pass
        for s in (x, y):
            try: s.shutdown(socket.SHUT_RDWR)
            except OSError: pass
    t = threading.Thread(target=one, args=(a, b), daemon=True); t.start(); one(b, a); t.join()

def http_proxy(login):
    def handle(c):
        while True:
            raw = head(c); h = headers(raw)
            if login:
                want = b"Basic " + base64.b64encode(b":".join(LOGIN))
                if h.get(b"proxy-authorization") != want:
                    seen.append("http-407")
                    c.sendall(b"HTTP/1.1 407 Proxy Authentication Required\r\nProxy-Authenticate: Basic realm=\"p\"\r\nContent-Length: 0\r\n\r\n"); continue
            break
        method, target, _ = raw.split(b"\r\n")[0].split(b" ")
        up = socket.create_connection(("127.0.0.1", ORIGIN))
        if method == b"CONNECT":
            seen.append("http-connect " + target.decode()); c.sendall(b"HTTP/1.1 200 OK\r\n\r\n")
        else:
            seen.append("http-get " + target.decode()); up.sendall(raw)
        pump(c, up)
    return handle

def socks(login):
    def handle(c):
        _, n = exact(c, 2); methods = exact(c, n)
        if login:
            if 2 not in methods: seen.append("socks-nologin"); c.sendall(b"\x05\xff"); return
            c.sendall(b"\x05\x02"); exact(c, 1)
            u = exact(c, exact(c, 1)[0]); p = exact(c, exact(c, 1)[0])
            ok = (u, p) == LOGIN; c.sendall(b"\x01" + (b"\x00" if ok else b"\x01"))
            if not ok: seen.append("socks-refused"); return
        else: c.sendall(b"\x05\x00")
        _, _, _, kind = exact(c, 4)
        host = exact(c, exact(c, 1)[0]).decode() if kind == 3 else "ip:" + exact(c, 4 if kind == 1 else 16).hex()
        port = struct.unpack(">H", exact(c, 2))[0]
        seen.append(f"socks {host}:{port}")
        up = socket.create_connection(("127.0.0.1", ORIGIN))
        c.sendall(b"\x05\x00\x00\x01\x7f\x00\x00\x01\x00\x00"); pump(c, up)
    return handle

ORIGIN = serve(origin)
print(serve(http_proxy(False)), serve(http_proxy(True)), serve(socks(False)), serve(socks(True)), flush=True)
for line in sys.stdin:   # each line asks what the proxies saw since the last one
    print("|".join(seen), flush=True); seen.clear()
