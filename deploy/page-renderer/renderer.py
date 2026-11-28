"""Run Chromium offline. The caller provides the document and eligible assets."""
import base64
import fcntl
import json
import os
import signal
import socketserver
import select
import tempfile
import time
from urllib.parse import urlsplit


SOCKET = "/render/browser.sock"
MAX_INPUT = 3 * 1024 * 1024
MAX_OUTPUT = 1024 * 1024
ASSET_TYPES = {"Script", "Stylesheet", "XHR", "Fetch"}
CAPTURE = """(() => {
  if (document.readyState !== "complete" || !document.body) return null;
  const nodes = document.querySelectorAll("body *");
  if (nodes.length > 12000) return null;
  const copy = document.documentElement.cloneNode(true);
  const copies = copy.querySelectorAll("body *");
  for (let i = 0; i < nodes.length; i++) {
    const style = getComputedStyle(nodes[i]);
    if (style.display === "none" || style.visibility === "hidden" ||
        style.visibility === "collapse" || style.contentVisibility === "hidden") {
      copies[i].setAttribute("hidden", "");
    }
  }
  return {url: location.href.split("#")[0], html: copy.outerHTML};
})()"""


def origin(url):
    u = urlsplit(url)
    return (u.scheme, u.hostname, u.port or 443)


class BrowserPipe:
    def __init__(self, directory, deadline):
        self.deadline = deadline
        self.buffer = bytearray()
        input_read, self.output = os.pipe()
        self.input, output_write = os.pipe()
        read_fd = fcntl.fcntl(input_read, fcntl.F_DUPFD_CLOEXEC, 5)
        write_fd = fcntl.fcntl(output_write, fcntl.F_DUPFD_CLOEXEC, 5)
        try:
            browser = "/usr/bin/chromium-headless-shell"
            self.pid = os.posix_spawn(browser, [
                browser, "--no-sandbox", "--disable-dev-shm-usage", "--disable-background-networking",
                "--disable-extensions", "--no-proxy-server", "--host-resolver-rules=MAP * ~NOTFOUND",
                "--remote-debugging-pipe", f"--user-data-dir={directory}", "about:blank",
            ], os.environ, setsid=True, file_actions=[
                (os.POSIX_SPAWN_OPEN, 0, "/dev/null", os.O_RDONLY, 0),
                (os.POSIX_SPAWN_OPEN, 1, "/dev/null", os.O_WRONLY, 0),
                (os.POSIX_SPAWN_OPEN, 2, "/dev/null", os.O_WRONLY, 0),
                (os.POSIX_SPAWN_DUP2, read_fd, 3), (os.POSIX_SPAWN_DUP2, write_fd, 4),
            ])
        except OSError:
            os.close(self.input)
            os.close(self.output)
            raise
        finally:
            for fd in (input_read, output_write, read_fd, write_fd):
                os.close(fd)
        os.set_blocking(self.output, False)

    def send(self, message):
        remaining = memoryview(json.dumps(message).encode("utf-8") + b"\0")
        while remaining:
            _, ready, _ = select.select([], [self.output], [], max(0, self.deadline - time.monotonic()))
            if not ready:
                raise TimeoutError
            remaining = remaining[os.write(self.output, remaining):]

    def receive(self):
        while b"\0" not in self.buffer:
            ready, _, _ = select.select([self.input], [], [], min(0.1, max(0, self.deadline - time.monotonic())))
            if not ready:
                return {}
            data = os.read(self.input, 64 * 1024)
            if not data or len(self.buffer) + len(data) > 7 * MAX_OUTPUT:
                raise OSError
            self.buffer.extend(data)
        frame, _, self.buffer = self.buffer.partition(b"\0")
        return json.loads(frame)

    def close(self):
        os.close(self.input)
        os.close(self.output)
        try:
            os.killpg(self.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        os.waitpid(self.pid, 0)


class Page:
    def __init__(self, pipe, exchange, payload, deadline):
        self.pipe = pipe
        self.session = None
        self.exchange = exchange
        self.payload = payload
        self.deadline = deadline
        self.serial = 0
        self.failures = set()
        self.document_sent = False
        self.loaded = False
        self.activity = time.monotonic()
        self.pending = set()

    def send(self, method, **params):
        self.serial += 1
        command = {"id": self.serial, "method": method, "params": params}
        if self.session:
            command["sessionId"] = self.session
        self.pipe.send(command)
        return self.serial

    def next_event(self):
        if time.monotonic() >= self.deadline:
            raise TimeoutError
        message = self.pipe.receive()
        method = message.get("method")
        data = message.get("params", {})
        if method == "Fetch.requestPaused":
            self.respond(data)
        elif method == "Page.loadEventFired" and self.document_sent:
            self.loaded = True
            self.activity = time.monotonic()
        elif method == "Network.requestWillBeSent" and data.get("type") in ASSET_TYPES:
            self.pending.add(data["requestId"])
        elif method in {"Network.loadingFinished", "Network.loadingFailed"}:
            if method == "Network.loadingFailed" and data["requestId"] in self.pending:
                self.failures.add("blocked_resources")
            self.pending.discard(data["requestId"])
        elif method == "Runtime.exceptionThrown" and self.document_sent:
            self.failures.add("script_error")
        elif method in {"Network.webSocketCreated", "Network.webTransportCreated"}:
            self.failures.add("blocked_resources")
        elif method == "Log.entryAdded" and self.document_sent:
            entry = data["entry"]
            if entry["source"] == "security" and entry["level"] == "error":
                self.failures.add("blocked_resources")
        return message

    def call(self, method, **params):
        identity = self.send(method, **params)
        while True:
            message = self.next_event()
            if message.get("id") == identity:
                if "error" in message:
                    raise RuntimeError
                return message.get("result", {})

    def respond(self, event):
        item = event["request"]
        url = item["url"]
        kind = event["resourceType"]
        request_id = event["requestId"]
        content = None
        if not self.document_sent and kind == "Document" and url == self.payload["url"] and item["method"] == "GET":
            self.document_sent = True
            content = self.payload
        elif kind in ASSET_TYPES:
            self.activity = time.monotonic()
            if item["method"] == "GET" and origin(url) == origin(self.payload["url"]):
                content = self.exchange(url, kind)
            if not content:
                self.failures.add("blocked_resources")
        elif kind == "Document":
            self.failures.add("blocked_navigation")

        if content:
            headers = [{"name": "Content-Type", "value": content["content_type"]}]
            headers.extend({"name": name, "value": value} for name, value in content.get("headers", {}).items())
            self.send("Fetch.fulfillRequest", requestId=request_id, responseCode=200, responseHeaders=headers, body=content["body"])
        else:
            self.send("Fetch.failRequest", requestId=request_id, errorReason="BlockedByClient")

    def render(self):
        targets = self.call("Target.getTargets")["targetInfos"]
        target = next(item["targetId"] for item in targets if item["type"] == "page")
        self.session = self.call("Target.attachToTarget", targetId=target, flatten=True)["sessionId"]
        self.call("Page.enable")
        self.call("Runtime.enable")
        self.call("Log.enable")
        self.call("Network.enable")
        self.call("Network.setBypassServiceWorker", bypass=True)
        self.call("Fetch.enable", patterns=[{"urlPattern": "*"}])
        self.call("Page.navigate", url=self.payload["url"])
        while not self.loaded or self.pending or time.monotonic() - self.activity < 0.65:
            self.next_event()
        frame_id = self.call("Page.getFrameTree")["frameTree"]["frame"]["id"]
        world = self.call("Page.createIsolatedWorld", frameId=frame_id, worldName="Searchdesk capture")["executionContextId"]
        result = self.call("Runtime.evaluate", contextId=world, expression=CAPTURE, returnByValue=True, timeout=1500)
        value = result.get("result", {}).get("value")
        if not value or value["url"] != self.payload["url"] or len(value["html"].encode("utf-8")) > MAX_OUTPUT:
            return {"issues": ["capture_unavailable"]}
        return {"html": value["html"], "issues": sorted(self.failures)}


def render(exchange, payload):
    deadline = time.monotonic() + 14
    with tempfile.TemporaryDirectory(dir="/tmp") as directory:
        pipe = None
        try:
            pipe = BrowserPipe(directory, deadline)
            return Page(pipe, exchange, payload, deadline).render()
        except TimeoutError:
            return {"issues": ["render_timed_out"]}
        except (OSError, ValueError, KeyError, RuntimeError, StopIteration):
            return {"issues": ["capture_unavailable"]}
        finally:
            if pipe:
                pipe.close()


class Handler(socketserver.StreamRequestHandler):
    def setup(self):
        self.request.settimeout(15)
        super().setup()

    def receive(self):
        raw = self.rfile.readline(MAX_INPUT + 1)
        if not raw.endswith(b"\n") or len(raw) > MAX_INPUT:
            raise ValueError
        return json.loads(raw)

    def send(self, value):
        self.wfile.write(json.dumps(value, ensure_ascii=False).encode("utf-8") + b"\n")

    def get_asset(self, url, kind):
        self.send({"asset_url": url, "kind": kind})
        return self.receive().get("asset")

    def handle(self):
        try:
            payload = self.receive()
            body = base64.b64decode(payload["body"], validate=True)
            if len(body) > 2 * 1024 * 1024 or origin(payload["url"])[0] != "https":
                raise ValueError
            self.send(render(self.get_asset, payload))
        except (OSError, ValueError, TypeError, KeyError):
            return


if __name__ == "__main__":
    try:
        os.unlink(SOCKET)
    except FileNotFoundError:
        pass
    with socketserver.UnixStreamServer(SOCKET, Handler) as server:
        os.chmod(SOCKET, 0o660)
        server.serve_forever()
