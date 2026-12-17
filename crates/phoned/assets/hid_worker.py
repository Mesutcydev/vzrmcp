#!/usr/bin/env python3
"""Warm CoreDevice HID worker for vzrmcp.

Keeps one userspace RSD tunnel and one Indigo HID service open, then serves
JSON-line commands on stdin so taps/swipes/buttons do not pay tunnel startup
on every action. Typing still uses the universal HID CLI path.
"""
import asyncio
import json
import os
import sys

from pymobiledevice3.remote.userspace_tunnel import establish_userspace_rsd
from pymobiledevice3.remote.core_device.hid_service import (
    DIGITIZER_TARGET_MAIN_SCREEN,
    HID_BUTTON_STATE_DOWN,
    HID_BUTTON_STATE_UP,
    IndigoHIDService,
)

BUTTONS = {
    "home": (0x0C, 0x40, 0.05),
    "lock": (0x0C, 0x30, 0.05),
    "volume-up": (0x0C, 0xE9, 0.05),
    "volume-down": (0x0C, 0xEA, 0.05),
    "siri": (0x0C, 0xCF, 1.0),
}


async def main():
    serial = os.environ.get("VZRMCP_DEVICE_UDID") or None
    rsd = await establish_userspace_rsd(serial=serial)
    service = IndigoHIDService(rsd)
    await service.connect()
    print(json.dumps({"ready": True}), flush=True)
    loop = asyncio.get_running_loop()
    try:
        while True:
            line = await loop.run_in_executor(None, sys.stdin.readline)
            if not line:
                break
            try:
                req = json.loads(line)
                op = req.get("op")
                if op == "tap":
                    x = max(0.0, min(1.0, float(req.get("x", 0.5))))
                    y = max(0.0, min(1.0, float(req.get("y", 0.5))))
                    hold = max(0.02, min(5.0, float(req.get("hold", 0.05))))
                    await service.tap(x, y, hold, DIGITIZER_TARGET_MAIN_SCREEN)
                elif op == "drag":
                    x1 = max(0.0, min(1.0, float(req.get("x1", 0.5))))
                    y1 = max(0.0, min(1.0, float(req.get("y1", 0.5))))
                    x2 = max(0.0, min(1.0, float(req.get("x2", 0.5))))
                    y2 = max(0.0, min(1.0, float(req.get("y2", 0.5))))
                    steps = max(1, min(80, int(req.get("steps", 20))))
                    duration = max(0.05, min(3.0, float(req.get("duration", 0.3))))
                    await service.drag(x1, y1, x2, y2, steps, duration)
                elif op == "button":
                    name = str(req.get("name", "home"))
                    if name not in BUTTONS:
                        raise ValueError("unsupported button: " + name)
                    usage_page, usage_code, hold = BUTTONS[name]
                    await service.send_button(usage_page, usage_code, HID_BUTTON_STATE_DOWN)
                    await asyncio.sleep(hold)
                    await service.send_button(usage_page, usage_code, HID_BUTTON_STATE_UP)
                else:
                    raise ValueError("unsupported op: " + str(op))
                print(json.dumps({"ok": True}), flush=True)
            except Exception as exc:
                print(json.dumps({"ok": False, "error": str(exc)[:300]}), flush=True)
    finally:
        try:
            await service.close()
        except Exception:
            pass
        try:
            await rsd.close()
        except Exception:
            pass


if __name__ == "__main__":
    asyncio.run(main())
