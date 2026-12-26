#!/usr/bin/env python3
"""vzrmcp browser bridge — one persistent headless Chromium driven over HTTP.

Runs inside the vzrmcp Linux VM (Apple container, no Docker). It listens on
port 9223 inside the VM; the daemon publishes that port on the Mac's loopback
only, so the browser is reachable from vzrmcp and from the iPhone through
vzrmcp's own authenticated REST API — never directly.

A plain single-threaded HTTPServer keeps every Playwright call on the thread
that created the browser, so the sync API is safe. Every action answers JSON:
{"ok": true, "url": ..., "title": ..., "detail": ...}; errors answer
{"ok": false, "error": "..."} with HTTP 200 so clients can read them.
"""

import json
import os
import queue
import sys
import threading
from urllib.parse import parse_qs, urlparse

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

try:
    from playwright.sync_api import sync_playwright
except Exception as exc:  # pragma: no cover - reported in /health
    print("playwright import failed: %s" % exc, file=sys.stderr, flush=True)
    raise

PORT = int(os.environ.get("VZRMCP_BRIDGE_PORT", "9223"))
VIEWPORT = {"width": 1280, "height": 800}
MAX_TEXT = 6000
MAX_RESULT = 4000


def short_error(exc):
    text = str(exc).strip().splitlines()
    line = text[0] if text else exc.__class__.__name__
    return line[:400]


class Browser:
    def __init__(self):
        self.pw = None
        self.browser = None
        self.context = None
        self.page = None
        self._state_lock = threading.Lock()
        self._cached_state = {"ok": True, "url": "about:blank", "title": "", "ready": False, "busy": False}
        self._jobs = queue.Queue()
        self._ready_evt = threading.Event()
        self._init_error = None
        self._worker = threading.Thread(target=self._worker_loop, daemon=True)
        self._worker.start()
        self._ready_evt.wait(timeout=30.0)
        if self._init_error is not None:
            raise self._init_error

    def _update_cached_state(self, ready=None, busy=None, url=None, title=None):
        with self._state_lock:
            if ready is not None:
                self._cached_state["ready"] = ready
            if busy is not None:
                self._cached_state["busy"] = busy
            if url is not None:
                self._cached_state["url"] = url
            if title is not None:
                self._cached_state["title"] = title

    def cached_health(self):
        with self._state_lock:
            snap = dict(self._cached_state)
        return {
            "ok": True,
            "browser": "chromium",
            "ready": snap.get("ready", False),
            "busy": snap.get("busy", False),
            "url": snap.get("url", ""),
            "title": snap.get("title", ""),
            "detail": "",
        }

    def _worker_loop(self):
        try:
            self.start()
        except Exception as exc:
            self._init_error = exc
        finally:
            self._ready_evt.set()
        while True:
            fn, done_evt, box = self._jobs.get()
            self._update_cached_state(busy=True)
            try:
                box["value"] = self._run_on_worker(fn)
            except Exception as exc:
                box["error"] = exc
            finally:
                self._update_cached_state(busy=False)
                done_evt.set()

    def submit(self, fn):
        done_evt = threading.Event()
        box = {}
        self._jobs.put((fn, done_evt, box))
        done_evt.wait()
        if "error" in box:
            raise box["error"]
        return box["value"]

    def start(self):
        self.stop()
        self.pw = sync_playwright().start()
        self.browser = self.pw.chromium.launch(
            headless=True,
            args=[
                "--no-sandbox",
                "--disable-dev-shm-usage",
                "--disable-gpu",
                "--hide-scrollbars",
                "--mute-audio",
            ],
        )
        self.context = self.browser.new_context(viewport=VIEWPORT, locale="en-US")
        self.page = self.context.new_page()
        self.page.set_default_timeout(8000)
        self.page.set_default_navigation_timeout(20000)
        try:
            self.page.goto("about:blank")
        except Exception:
            pass
        self._update_cached_state(ready=True, url="about:blank", title="")

    def stop(self):
        self._update_cached_state(ready=False)
        try:
            if self.browser is not None:
                self.browser.close()
        except Exception:
            pass
        try:
            if self.pw is not None:
                self.pw.stop()
        except Exception:
            pass
        self.browser = None
        self.context = None
        self.page = None
        self.pw = None

    def alive(self):
        try:
            return self.page is not None and not self.page.is_closed()
        except Exception:
            return False

    def state(self, detail=""):
        url = ""
        title = ""
        is_alive = False
        try:
            is_alive = self.alive()
            url = self.page.url if self.page else ""
            if url and url != "about:blank":
                title = self.page.title()
        except Exception:
            pass
        self._update_cached_state(ready=is_alive, url=url, title=title)
        return {"ok": True, "url": url, "title": title, "detail": detail}

    def _run_on_worker(self, fn):
        """Run one action on the Playwright worker thread, relaunching once if crashed."""
        if not self.alive():
            self.start()
        try:
            return fn()
        except Exception as exc:
            message = short_error(exc).lower()
            if "closed" in message or "crashed" in message or "disconnected" in message:
                self.start()
                return fn()
            raise

    def run(self, fn):
        return self.submit(fn)

    # ---- actions ---------------------------------------------------------

    def open(self, body):
        url = str(body.get("url", "")).strip()
        if not url:
            raise ValueError("url is required")
        if "://" not in url:
            url = "https://" + url
        self.page.goto(url, wait_until="domcontentloaded")
        try:
            self.page.wait_for_load_state("networkidle", timeout=2500)
        except Exception:
            pass
        return self.state("Opened " + url)

    def read(self, body):
        text = self.page.evaluate("() => document.body ? document.body.innerText : ''") or ""
        lines = [line.strip() for line in str(text).splitlines()]
        clean = "\n".join([line for line in lines if line])
        total = len(clean)
        result = self.state("")
        result["text"] = clean[:MAX_TEXT]
        result["length"] = total
        result["truncated"] = total > MAX_TEXT
        return result

    def click(self, body):
        selector = str(body.get("selector", "")).strip()
        text = str(body.get("text", "")).strip()
        if selector:
            self.page.locator(selector).first.click()
            return self.state("Clicked " + selector)
        if not text:
            raise ValueError("Give selector or text")
        try:
            self.page.get_by_text(text, exact=False).first.click(timeout=8000)
        except Exception:
            try:
                self.page.get_by_role("button", name=text).first.click(timeout=4000)
            except Exception:
                self.page.get_by_role("link", name=text).first.click(timeout=4000)
        return self.state("Clicked " + text)

    def type_text(self, body):
        selector = str(body.get("selector", "")).strip()
        text = str(body.get("text", "")).strip()
        value = str(body.get("value", ""))
        submit = bool(body.get("submit", False))
        if selector:
            target = self.page.locator(selector).first
        elif text:
            target = self.page.get_by_text(text, exact=False).first
        else:
            raise ValueError("Give selector or text for the field")
        target.click()
        target.fill(value)
        if submit:
            target.press("Enter")
            try:
                self.page.wait_for_load_state("domcontentloaded", timeout=8000)
            except Exception:
                pass
        return self.state(("Submitted " if submit else "Typed into ") + (selector or text))

    def evaluate(self, body):
        script = str(body.get("script", "")).strip()
        if not script:
            raise ValueError("script is required")
        result = self.page.evaluate(script)
        if not isinstance(result, (str, int, float, bool, type(None), list, dict)):
            result = str(result)
        encoded = json.dumps(result, ensure_ascii=False)
        result_state = self.state("")
        result_state["result"] = encoded[:MAX_RESULT]
        result_state["truncated"] = len(encoded) > MAX_RESULT
        return result_state

    def scroll(self, body):
        try:
            dy = int(body.get("dy", 600))
        except Exception:
            dy = 600
        dy = max(-4000, min(4000, dy))
        self.page.mouse.wheel(0, dy)
        try:
            self.page.wait_for_timeout(350)
        except Exception:
            pass
        return self.state("Scrolled %+d px" % dy)

    def back(self, body):
        self.page.go_back(wait_until="domcontentloaded")
        return self.state("Went back")

    def reload(self, body):
        self.page.reload(wait_until="domcontentloaded")
        return self.state("Reloaded")

    def tap(self, body):
        try:
            x = float(body.get("x", 500))
            y = float(body.get("y", 500))
        except Exception:
            raise ValueError("x and y are numbers on the 0..1000 grid")
        x = max(0.0, min(1000.0, x))
        y = max(0.0, min(1000.0, y))
        vp = self.page.viewport_size or VIEWPORT
        px = vp["width"] * x / 1000.0
        py = vp["height"] * y / 1000.0
        self.page.mouse.click(px, py)
        try:
            self.page.wait_for_timeout(220)
        except Exception:
            pass
        return self.state("Tapped %.0f,%.0f" % (x, y))

    def type_keys(self, body):
        text = str(body.get("text", ""))
        if not text:
            raise ValueError("text is required")
        self.page.keyboard.type(text[:4000], delay=8)
        try:
            self.page.wait_for_timeout(160)
        except Exception:
            pass
        return self.state("Typed %d characters" % len(text[:4000]))

    def key(self, body):
        key = str(body.get("key", ""))
        allowed = {
            "Enter", "Backspace", "Tab", "Escape", "ArrowUp", "ArrowDown",
            "ArrowLeft", "ArrowRight", "Home", "End",
        }
        if key not in allowed:
            raise ValueError("unsupported key")
        self.page.keyboard.press(key)
        try:
            self.page.wait_for_timeout(160)
        except Exception:
            pass
        return self.state("Pressed " + key)

    def elements(self, body):
        try:
            limit = int(body.get("limit", 40))
        except Exception:
            limit = 40
        limit = max(1, min(80, limit))
        js = """(limit) => {
            const nodes = Array.from(document.querySelectorAll('a, button, input, textarea, select, [role="button"], [role="link"], [role="textbox"]'));
            const out = [];
            for (const el of nodes) {
                if (out.length >= limit) break;
                const rect = el.getBoundingClientRect();
                if (rect.width < 2 || rect.height < 2) continue;
                const tag = (el.tagName || '').toLowerCase();
                const role = el.getAttribute('role') || '';
                const text = (el.innerText || el.value || el.getAttribute('aria-label') || '').trim().replace(/\\s+/g, ' ').slice(0, 80);
                const placeholder = (el.getAttribute('placeholder') || '').slice(0, 60);
                const href = tag === 'a' ? (el.getAttribute('href') || '').slice(0, 160) : '';
                let selector = tag;
                if (el.id) {
                    selector = '#' + el.id;
                } else if (el.getAttribute('name')) {
                    selector = `${tag}[name="${el.getAttribute('name')}"]`;
                } else if (el.getAttribute('data-testid')) {
                    selector = `${tag}[data-testid="${el.getAttribute('data-testid')}"]`;
                }
                out.push({ index: out.length + 1, tag, role, text, placeholder, href, selector });
            }
            return out;
        }"""
        items = self.page.evaluate(js, limit) or []
        result = self.state("")
        result["count"] = len(items)
        result["elements"] = items
        return result

    def screenshot(self, fmt="png", quality=72):
        if fmt in ("jpeg", "jpg"):
            q = max(30, min(95, int(quality)))
            return self.page.screenshot(type="jpeg", quality=q)
        return self.page.screenshot(type="png")


BR = Browser()
ACTIONS = {
    "open": BR.open,
    "read": BR.read,
    "elements": BR.elements,
    "click": BR.click,
    "type": BR.type_text,
    "eval": BR.evaluate,
    "scroll": BR.scroll,
    "back": BR.back,
    "reload": BR.reload,
    "tap": BR.tap,
    "type_keys": BR.type_keys,
    "key": BR.key,
}


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.0"

    def log_message(self, fmt, *args):
        pass

    def send_json(self, obj, status=200):
        data = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def send_image(self, data, content_type="image/png"):
        self.send_response(200)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        parsed = urlparse(self.path)
        path = parsed.path
        params = parse_qs(parsed.query)
        try:
            if path == "/health":
                self.send_json(BR.cached_health())
            elif path == "/screenshot":
                fmt = (params.get("format", ["png"])[0] or "png").lower()
                try:
                    quality = int(params.get("quality", ["72"])[0])
                except Exception:
                    quality = 72
                if fmt in ("jpeg", "jpg"):
                    data = BR.run(lambda: BR.screenshot("jpeg", quality))
                    self.send_image(data, "image/jpeg")
                else:
                    data = BR.run(lambda: BR.screenshot("png", quality))
                    self.send_image(data, "image/png")
            elif path == "/state":
                self.send_json(BR.cached_health())
            else:
                self.send_json({"ok": False, "error": "unknown path"}, 404)
        except Exception as exc:
            self.send_json({"ok": False, "error": short_error(exc)})

    def do_POST(self):
        path = self.path.split("?")[0].strip("/")
        try:
            length = int(self.headers.get("Content-Length") or 0)
            raw = self.rfile.read(min(length, 1_000_000)) if length > 0 else b"{}"
            try:
                body = json.loads(raw.decode("utf-8") or "{}")
            except Exception:
                body = {}
            action = ACTIONS.get(path)
            if action is None:
                self.send_json({"ok": False, "error": "unknown action: " + path})
                return
            self.send_json(BR.run(lambda: action(body)))
        except Exception as exc:
            self.send_json({"ok": False, "error": short_error(exc)})


if __name__ == "__main__":
    server = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    server.daemon_threads = True
    print("vzrmcp browser bridge listening on :%d" % PORT, flush=True)
    server.serve_forever()
