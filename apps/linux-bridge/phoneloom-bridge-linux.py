#!/usr/bin/env python3
"""
PhoneLoom Bridge for Linux — Native GTK + WebKitGTK ON/OFF Desktop App & Embedded Console.

Features:
- One-click Turn Server ON / OFF switch managing the Rust `phoned` daemon
- Embedded Live Web Console (WebKit2GTK) matching PhoneLoom's dark Studio palette (#090B10)
- Connect Vezir tab with LAN IP detection, Streamable HTTP MCP URL, and Bearer Token controls
- Live Daemon Activity log stream
- Graceful fallback to Tkinter + default browser if PyGObject / WebKit2GTK are not installed
"""

from __future__ import annotations

import json
import os
import shutil
import socket
import subprocess
import sys
import threading
import time
import uuid
import webbrowser
from pathlib import Path
from typing import Callable, Optional

CONFIG_DIR = Path.home() / ".config" / "phoneloom"
CONFIG_FILE = CONFIG_DIR / "bridge.json"


def detect_lan_ip() -> str:
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.settimeout(0.5)
        s.connect(("8.8.8.8", 80))
        ip = s.getsockname()[0]
        s.close()
        return ip
    except OSError:
        return "127.0.0.1"


def resolve_phoned_binary() -> Optional[Path]:
    candidates = [
        Path(__file__).resolve().parent / "phoned",
        Path(__file__).resolve().parents[2] / "target" / "release" / "phoned",
        Path(__file__).resolve().parents[2] / "target" / "debug" / "phoned",
        Path.home() / ".local" / "bin" / "phoned",
        Path("/usr/local/bin/phoned"),
    ]
    for c in candidates:
        if c.is_file() and os.access(c, os.X_OK):
            return c
    found = shutil.which("phoned")
    return Path(found) if found else None


class BridgeController:
    def __init__(self, on_update: Optional[Callable[[], None]] = None) -> None:
        self.on_update = on_update
        self.process: Optional[subprocess.Popen[str]] = None
        self.is_running = False
        self.port = 7740
        self.bind_lan = True
        self.lan_ip = detect_lan_ip()
        self.token = self._load_or_create_token()
        self.logs: list[str] = []
        self._log(f"PhoneLoom Bridge (Linux) ready on {self.lan_ip}")

    @property
    def console_url(self) -> str:
        return f"http://127.0.0.1:{self.port}/"

    @property
    def mcp_url(self) -> str:
        host = self.lan_ip if self.bind_lan else "127.0.0.1"
        return f"http://{host}:{self.port}/mcp"

    def _load_or_create_token(self) -> str:
        CONFIG_DIR.mkdir(parents=True, exist_ok=True)
        if CONFIG_FILE.is_file():
            try:
                data = json.loads(CONFIG_FILE.read_text(encoding="utf-8"))
                tok = str(data.get("token", "")).strip()
                if tok:
                    return tok
            except Exception:
                pass
        tok = f"pl-{uuid.uuid4().hex[:14]}"
        self._save_token(tok)
        return tok

    def _save_token(self, tok: str) -> None:
        CONFIG_DIR.mkdir(parents=True, exist_ok=True)
        CONFIG_FILE.write_text(json.dumps({"token": tok}, indent=2), encoding="utf-8")
        try:
            os.chmod(CONFIG_FILE, 0o600)
        except OSError:
            pass

    def rotate_token(self) -> str:
        if self.is_running:
            return self.token
        self.token = f"pl-{uuid.uuid4().hex[:14]}"
        self._save_token(self.token)
        self._log("Rotated Bearer token")
        self._notify()
        return self.token

    def start(self) -> None:
        if self.is_running:
            return
        self.lan_ip = detect_lan_ip()
        binary = resolve_phoned_binary()
        if not binary:
            self._log("ERROR: phoned binary not found. Run `cargo build --release -p phoned` or install-linux.sh.")
            self._notify()
            return

        host = "0.0.0.0" if self.bind_lan else "127.0.0.1"
        cmd = [str(binary), "serve", "--host", host, "--port", str(self.port)]
        if self.token.strip():
            cmd.extend(["--token", self.token.strip()])

        self.process = subprocess.Popen(
            cmd,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            bufsize=1,
        )
        self.is_running = True
        self._log(f"Started phoned on {host}:{self.port}")
        self._notify()

        def reader() -> None:
            proc = self.process
            if not proc or not proc.stdout:
                return
            for line in proc.stdout:
                cleaned = line.strip()
                if cleaned:
                    self._log(cleaned)
                    self._notify()
            proc.wait()
            self.is_running = False
            self.process = None
            self._log("Bridge stopped")
            self._notify()

        threading.Thread(target=reader, daemon=True).start()

    def stop(self) -> None:
        if self.process:
            try:
                self.process.terminate()
                self.process.wait(timeout=2)
            except Exception:
                try:
                    self.process.kill()
                except Exception:
                    pass
            self.process = None
        self.is_running = False
        self._notify()

    def toggle(self) -> None:
        if self.is_running:
            self.stop()
        else:
            self.start()

    def _log(self, msg: str) -> None:
        ts = time.strftime("%H:%M:%S")
        self.logs.insert(0, f"[{ts}] {msg}")
        if len(self.logs) > 120:
            self.logs = self.logs[:120]

    def _notify(self) -> None:
        if self.on_update:
            self.on_update()


def run_gtk_ui() -> bool:
    try:
        import gi  # type: ignore

        gi.require_version("Gtk", "3.0")
        from gi.repository import Gdk, GLib, Gtk  # type: ignore
    except Exception:
        return False

    webkit_mod = None
    try:
        import gi  # type: ignore

        gi.require_version("WebKit2", "4.1")
        from gi.repository import WebKit2  # type: ignore

        webkit_mod = WebKit2
    except Exception:
        try:
            import gi  # type: ignore

            gi.require_version("WebKit2", "4.0")
            from gi.repository import WebKit2  # type: ignore

            webkit_mod = WebKit2
        except Exception:
            webkit_mod = None

    css = b"""
    window, box, notebook, stack { background-color: #090b10; color: #f1f5fb; }
    .toolbar { background-color: #0c0f16; border-bottom: 1px solid rgba(255,255,255,0.08); padding: 10px 16px; }
    .card { background-color: #10141d; border: 1px solid rgba(255,255,255,0.08); border-radius: 12px; padding: 16px; }
    .btn-on { background-image: none; background-color: #16a34a; color: #ffffff; border-radius: 999px; font-weight: 700; padding: 8px 18px; border: none; }
    .btn-off { background-image: none; background-color: #dc2626; color: #ffffff; border-radius: 999px; font-weight: 700; padding: 8px 18px; border: none; }
    .pill-live { color: #34d399; font-family: monospace; font-weight: 700; }
    .pill-off { color: #94a3b8; font-family: monospace; font-weight: 700; }
    .mono { font-family: monospace; font-size: 12px; color: #cbd5e1; }
    """
    provider = Gtk.CssProvider()
    provider.load_from_data(css)
    Gtk.StyleContext.add_provider_for_screen(
        Gdk.Screen.get_default(), provider, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION
    )

    win = Gtk.Window(title="PhoneLoom Bridge & Console")
    win.set_default_size(1160, 740)

    root = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=0)
    win.add(root)

    # Top bar
    toolbar = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=12)
    toolbar.get_style_context().add_class("toolbar")
    root.pack_start(toolbar, False, False, 0)

    title_lbl = Gtk.Label(label="PhoneLoom Bridge")
    title_lbl.set_markup("<b>PhoneLoom Bridge</b>")
    toolbar.pack_start(title_lbl, False, False, 0)

    status_lbl = Gtk.Label(label="STANDBY")
    status_lbl.get_style_context().add_class("pill-off")
    toolbar.pack_start(status_lbl, False, False, 8)

    stack = Gtk.Stack()
    stack.set_transition_type(Gtk.StackTransitionType.CROSSFADE)
    stack.set_transition_duration(180)

    switcher = Gtk.StackSwitcher()
    switcher.set_stack(stack)
    toolbar.pack_start(switcher, True, False, 0)

    browser_btn = Gtk.Button(label="Browser")
    toggle_btn = Gtk.Button(label="Turn Server ON")
    toggle_btn.get_style_context().add_class("btn-on")
    toolbar.pack_end(toggle_btn, False, False, 0)
    toolbar.pack_end(browser_btn, False, False, 0)

    root.pack_start(stack, True, True, 0)

    # Tab 1: Console
    console_box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=0)
    standby_lbl = Gtk.Label()
    standby_lbl.set_markup(
        "<span size='x-large' weight='bold'>PhoneLoom Console is Standing By</span>\n\n"
        "<span foreground='#94a3b8'>Click <b>Turn Server ON</b> to boot the local Streamable HTTP MCP bridge,\n"
        "0..1000 viewport console, and out-of-band Policy Firewall.</span>"
    )
    standby_lbl.set_justify(Gtk.Justification.CENTER)
    console_box.pack_start(standby_lbl, True, True, 0)

    webview = webkit_mod.WebView() if webkit_mod else None
    if webview:
        console_box.pack_start(webview, True, True, 0)
    stack.add_titled(console_box, "console", "Console")

    # Tab 2: Connect Vezir
    connect_box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=14)
    connect_box.set_border_width(24)
    card = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=10)
    card.get_style_context().add_class("card")
    connect_box.pack_start(card, False, False, 0)

    mcp_entry = Gtk.Entry()
    mcp_entry.set_editable(False)
    mcp_entry.get_style_context().add_class("mono")

    token_entry = Gtk.Entry()
    token_entry.set_editable(False)
    token_entry.get_style_context().add_class("mono")

    lan_check = Gtk.CheckButton(label="Allow iPhone on Wi-Fi LAN (0.0.0.0)")
    lan_check.set_active(True)

    card.pack_start(Gtk.Label(label="Vezir MCP Endpoint (Settings › Connections › PhoneLoom)", xalign=0), False, False, 0)
    card.pack_start(mcp_entry, False, False, 0)
    card.pack_start(Gtk.Label(label="Bearer Token", xalign=0), False, False, 0)
    card.pack_start(token_entry, False, False, 0)
    card.pack_start(lan_check, False, False, 0)

    btn_row = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
    copy_url_btn = Gtk.Button(label="Copy MCP URL")
    copy_tok_btn = Gtk.Button(label="Copy Token")
    rotate_btn = Gtk.Button(label="Rotate Token")
    btn_row.pack_start(copy_url_btn, False, False, 0)
    btn_row.pack_start(copy_tok_btn, False, False, 0)
    btn_row.pack_start(rotate_btn, False, False, 0)
    card.pack_start(btn_row, False, False, 4)
    stack.add_titled(connect_box, "connect", "Connect Vezir")

    # Tab 3: Activity
    log_view = Gtk.TextView()
    log_view.set_editable(False)
    log_view.set_monospace(True)
    log_scroll = Gtk.ScrolledWindow()
    log_scroll.set_border_width(18)
    log_scroll.add(log_view)
    stack.add_titled(log_scroll, "activity", "Activity")

    clipboard = Gtk.Clipboard.get(Gdk.SELECTION_CLIPBOARD)

    def sync_ui() -> bool:
        mcp_entry.set_text(ctrl.mcp_url)
        token_entry.set_text(ctrl.token)
        lan_check.set_sensitive(not ctrl.is_running)
        rotate_btn.set_sensitive(not ctrl.is_running)
        log_view.get_buffer().set_text("\n".join(ctrl.logs))

        ctx = toggle_btn.get_style_context()
        sctx = status_lbl.get_style_context()
        if ctrl.is_running:
            toggle_btn.set_label("Turn Server OFF")
            ctx.remove_class("btn-on")
            ctx.add_class("btn-off")
            status_lbl.set_text(f"LIVE · :{ctrl.port}")
            sctx.remove_class("pill-off")
            sctx.add_class("pill-live")
            if webview:
                standby_lbl.hide()
                webview.show()
                GLib.timeout_add(350, lambda: (webview.load_uri(ctrl.console_url), False)[1])
        else:
            toggle_btn.set_label("Turn Server ON")
            ctx.remove_class("btn-off")
            ctx.add_class("btn-on")
            status_lbl.set_text("STANDBY")
            sctx.remove_class("pill-live")
            sctx.add_class("pill-off")
            if webview:
                webview.hide()
            standby_lbl.show()
        return False

    ctrl = BridgeController(on_update=lambda: GLib.idle_add(sync_ui))

    toggle_btn.connect("clicked", lambda *_: ctrl.toggle())
    browser_btn.connect("clicked", lambda *_: (ctrl.start() if not ctrl.is_running else None, webbrowser.open(ctrl.console_url)))
    copy_url_btn.connect("clicked", lambda *_: clipboard.set_text(ctrl.mcp_url, -1))
    copy_tok_btn.connect("clicked", lambda *_: clipboard.set_text(ctrl.token, -1))
    rotate_btn.connect("clicked", lambda *_: ctrl.rotate_token())
    lan_check.connect("toggled", lambda w: (setattr(ctrl, "bind_lan", w.get_active()), sync_ui()))
    win.connect("destroy", lambda *_: (ctrl.stop(), Gtk.main_quit()))

    win.show_all()
    if webview:
        webview.hide()
    sync_ui()
    Gtk.main()
    return True


def run_tk_fallback() -> None:
    import tkinter as tk

    root = tk.Tk()
    root.title("PhoneLoom Bridge (Linux)")
    root.geometry("460x360")
    root.configure(bg="#090b10")

    status_var = tk.StringVar(value="STANDBY")
    url_var = tk.StringVar()
    tok_var = tk.StringVar()

    def refresh() -> None:
        url_var.set(ctrl.mcp_url)
        tok_var.set(ctrl.token)
        status_var.set(f"LIVE · :{ctrl.port}" if ctrl.is_running else "STANDBY")
        btn.configure(
            text="Turn Server OFF" if ctrl.is_running else "Turn Server ON",
            bg="#dc2626" if ctrl.is_running else "#16a34a",
        )

    ctrl = BridgeController(on_update=lambda: root.after(0, refresh))

    tk.Label(root, text="PhoneLoom Bridge", font=("Sans", 16, "bold"), fg="#f1f5fb", bg="#090b10").pack(pady=(16, 4))
    tk.Label(root, textvariable=status_var, font=("Monospace", 11, "bold"), fg="#34d399", bg="#090b10").pack()

    btn = tk.Button(root, text="Turn Server ON", command=ctrl.toggle, fg="white", bg="#16a34a", relief="flat", height=2, width=24)
    btn.pack(pady=16)

    tk.Label(root, text="Vezir MCP URL:", fg="#94a3b8", bg="#090b10").pack(anchor="w", padx=24)
    tk.Entry(root, textvariable=url_var, width=48, bg="#10141d", fg="#f1f5fb", relief="flat").pack(padx=24, pady=4)

    tk.Label(root, text="Bearer Token:", fg="#94a3b8", bg="#090b10").pack(anchor="w", padx=24, pady=(8, 0))
    tk.Entry(root, textvariable=tok_var, width=48, bg="#10141d", fg="#f1f5fb", relief="flat").pack(padx=24, pady=4)

    tk.Button(
        root,
        text="Open Live Web Console",
        command=lambda: (ctrl.start() if not ctrl.is_running else None, webbrowser.open(ctrl.console_url)),
        fg="white",
        bg="#3b82f6",
        relief="flat",
        width=24,
    ).pack(pady=16)

    refresh()
    root.protocol("WM_DELETE_WINDOW", lambda: (ctrl.stop(), root.destroy()))
    root.mainloop()


if __name__ == "__main__":
    if not run_gtk_ui():
        run_tk_fallback()
