#!/usr/bin/env python3
"""A stand-in Chromecast for check-cast.sh.

Behaves as a real one does where that matters to a sender: it answers nothing
before a CONNECT, starts no app without a LAUNCH, ignores heartbeats and media
commands from a sender it has not met, announces what it was showing before the
app is up, fetches what it is told to play over HTTP, gives each track its own
media session, says the old one was interrupted, and repeats a track's end each
time it is asked. Prints its port, then one line per thing it saw.

usage: receiver.py cert.pem key.pem
"""
import json, socket, ssl, struct, sys, threading, time, urllib.request

NS = "urn:x-cast:com.google.cast."


def log(*words):
    print(*words, flush=True)


def varint(n):
    out = b""
    while n > 127:
        out += bytes([n & 127 | 128])
        n >>= 7
    return out + bytes([n])


def encode(source, destination, namespace, payload):
    body = b"\x08\x00"
    for field, text in ((2, source), (3, destination), (4, namespace)):
        raw = text.encode()
        body += bytes([field << 3 | 2]) + varint(len(raw)) + raw
    raw = json.dumps(payload).encode()
    body += b"\x28\x00\x32" + varint(len(raw)) + raw
    return struct.pack(">I", len(body)) + body


def decode(body):
    fields, i = {}, 0

    def number():
        nonlocal i
        shift = value = 0
        while True:
            byte = body[i]
            i += 1
            value |= (byte & 127) << shift
            shift += 7
            if byte < 128:
                return value

    while i < len(body):
        key = number()
        value = number()
        if key & 7 == 2:
            value, i = body[i:i + value], i + value
        fields[key >> 3] = value
    return fields[2].decode(), fields[3].decode(), fields[4].decode(), json.loads(fields[6])


class Receiver:
    def __init__(self, conn):
        self.conn, self.lock = conn, threading.Lock()
        self.known, self.app, self.session, self.state = set(), False, 0, None
        self.volume, self.position, self.since, self.length, self.request = 0.4, 0, 0, 0, 0

    def send(self, source, destination, namespace, payload):
        with self.lock:
            self.conn.sendall(encode(source, destination, NS + namespace, payload))

    def receiver_status(self, to, request=0):
        app = {"appId": "CC1AD845", "transportId": "app-1", "sessionId": "app-1", "displayName": "Default Media Receiver"}
        idle = {"appId": "E8C28D3C", "transportId": "idle-1", "sessionId": "idle-1", "displayName": "Backdrop"}
        self.send("receiver-0", to, "receiver", {"type": "RECEIVER_STATUS", "requestId": request, "status": {
            "applications": [app if self.app else idle], "volume": {"level": self.volume, "muted": False}}})

    def now(self):
        return self.position + (time.time() - self.since if self.state == "PLAYING" else 0)

    def media_status(self, to, request=0, state=None, reason=None, session=None, duration=True):
        status = {"mediaSessionId": session or self.session, "playerState": state or self.state, "playbackRate": 1,
                  "currentTime": self.now(), "volume": {"level": 1, "muted": False}, "customData": {"x": {"y": 1}}}
        if reason:
            status["idleReason"] = reason
        if duration:
            status["media"] = {"contentId": "x", "duration": self.length}
        self.send("app-1", to, "media", {"type": "MEDIA_STATUS", "requestId": request, "status": [status]})

    def play(self, to, message):
        media, request = message["media"], message["requestId"]
        if self.session:
            # Real ones report the old track cut short, under the new request.
            self.media_status(to, request, "IDLE", "INTERRUPTED")
        self.session += 1
        self.position, self.state, self.length = message.get("currentTime", 0), "BUFFERING", media.get("duration") or 0
        mine = self.session
        try:
            first = urllib.request.urlopen(urllib.request.Request(media["contentId"], headers={"Range": "bytes=0-"}), timeout=20)
            data = first.read()
            if len(data) != int(first.headers["Content-Length"]):
                raise IOError("short")
            log("fetched", first.status, first.headers["Content-Type"], len(data), media["contentType"])
        except Exception as error:
            log("fetch-failed", error)
            self.state = "IDLE"
            return self.send("app-1", to, "media", {"type": "LOAD_FAILED", "requestId": request, "customData": {"a": [1]}})
        time.sleep(0.2)
        self.state, self.since = ("PLAYING" if message.get("autoplay") else "PAUSED"), time.time()
        self.media_status(to, request)

        def finish():
            while self.session == mine and self.state != "IDLE":
                if self.length and self.now() >= self.length:
                    self.position, self.state = self.length, "IDLE"
                    for _ in range(3):
                        self.media_status(to, 0, "IDLE", "FINISHED")
                    return
                time.sleep(0.05)
        threading.Thread(target=finish, daemon=True).start()

    def handle(self, source, destination, namespace, message):
        kind = message["type"]
        if namespace == NS + "tp.connection":
            if kind == "CONNECT":
                self.known.add((source, destination))
            else:
                self.known.discard((source, destination))
            return log(kind.lower(), destination)
        if (source, destination) not in self.known:
            return log("ignored", namespace.split(".")[-1], kind)
        if kind == "PING":
            log("ping")
            return self.send("receiver-0", source, "tp.heartbeat", {"type": "PONG"})
        request = message.get("requestId", 0)
        if kind == "LAUNCH":
            log("launch", message["appId"])
            self.send("receiver-0", source, "receiver", {"type": "LAUNCH_STATUS", "launchRequestId": request, "status": "USER_ALLOWED"})
            self.receiver_status("*")
            time.sleep(0.2)
            self.app = True
            self.receiver_status(source, request)
            self.receiver_status("*")
        elif kind == "STOP" and namespace.endswith("receiver"):
            log("stopped", message.get("sessionId"))
            self.app = False
            self.receiver_status("*", request)
        elif kind == "SET_VOLUME":
            self.volume = message["volume"]["level"]
            self.receiver_status("*", request)
        elif kind == "LOAD":
            log("load", message.get("sessionId"), message["autoplay"], message["currentTime"], message["media"]["metadata"]["title"])
            threading.Thread(target=self.play, args=(source, message), daemon=True).start()
        elif kind == "GET_STATUS" and self.session:
            self.media_status(source, request, reason="FINISHED" if self.state == "IDLE" else None)
        elif message.get("mediaSessionId") != self.session:
            self.send("app-1", source, "media", {"type": "INVALID_REQUEST", "requestId": request, "reason": "INVALID_MEDIA_SESSION_ID"})
        else:
            here = self.now()
            if kind == "PAUSE":
                self.position, self.state = here, "PAUSED"
            if kind == "PLAY":
                self.since, self.state = time.time(), "PLAYING"
            if kind == "SEEK":
                # One status with the old clock slips out before the answer.
                self.media_status(source, 0)
                time.sleep(0.1)
                self.position, self.since = message["currentTime"], time.time()
            log(kind.lower())
            self.media_status(source, request)

    def run(self):
        try:
            buffer = b""
            while True:
                chunk = self.conn.recv(65536)
                if not chunk:
                    return log("gone")
                buffer += chunk
                while len(buffer) >= 4 and len(buffer) >= 4 + struct.unpack(">I", buffer[:4])[0]:
                    size = struct.unpack(">I", buffer[:4])[0]
                    body, buffer = buffer[4:4 + size], buffer[4 + size:]
                    self.handle(*decode(body))
        except OSError:
            log("gone")


context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(sys.argv[1], sys.argv[2])
server = socket.create_server(("127.0.0.1", 0))
log(server.getsockname()[1])
while True:
    raw, _ = server.accept()
    try:
        conn = context.wrap_socket(raw, server_side=True)
    except (ssl.SSLError, OSError):
        continue
    threading.Thread(target=Receiver(conn).run, daemon=True).start()
