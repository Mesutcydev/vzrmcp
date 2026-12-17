# How to Use vzrmcp (Plain-English Guide for Everyone)

You do **not** need to be a programmer to use vzrmcp. This guide walks you through turning it on, connecting it to **Vezir** on your iPhone, and understanding the safety lock that protects you from accidental clicks or purchases.

---

## What Does vzrmcp Actually Do?

Think of vzrmcp as a **safe remote control bridge** between your computer (Mac or Linux) and your AI assistant (like **Vezir** on your iPhone, or Claude/Codex on your computer):

1. **You turn the Bridge ON** with one click on your desktop.
2. **You see a live screen console** inside the vzrmcp window showing every button on the screen.
3. **Private info is hidden automatically** — one-time verification codes (OTPs), passwords, and credit card numbers are scrubbed locally before an AI ever sees them.
4. **A built-in Safety Firewall protects you** — if an AI tries to tap something risky like **Pay**, **Buy**, **Transfer**, **Delete**, or a password box, vzrmcp **freezes the action** and waits for you to click **Approve** or **Reject**.

---

## Part 1 — Using vzrmcp on Mac (30 Seconds)

1. Double-click **vzrmcp.app** on your Desktop.
2. Click the big circular **Power Ring** in the center (or the **ON / OFF** toggle in the top-right corner).
3. The badge at the top turns green (**`LIVE · :7740`**) and the **Live Console** opens right inside the window.
4. Want to turn it off? Flip the top-right toggle to **OFF** (or click the small antenna icon in your Mac's top Menu Bar → **Turn Server OFF**).

| Button in Top Bar | What It Does |
| :--- | :--- |
| **Console** | Shows the live iPhone screen frame, clickable boxes, and the Safety Approval Queue |
| **Connect Vezir** | Shows your Wi-Fi link, QR code, and secret Bearer Token for pairing your iPhone |
| **Activity** | Shows live device count, pending approvals, and real-time server logs |
| **ON / OFF Switch** | Starts or stops the server instantly |
| **Safari Icon** | Opens the same Live Console in your normal web browser if you prefer |

---

## Part 2 — Using vzrmcp on Linux

1. Open a Terminal in the `vzrmcp` folder and run the one-line installer:
   ```bash
   ./apps/linux-bridge/install-linux.sh
   ```
   *(Optional on Ubuntu/Debian for the built-in console screen: `sudo apt install python3-gi gir1.2-gtk-3.0 gir1.2-webkit2-4.1`)*
2. Double-click **vzrmcp** on your Desktop (or open it from your Applications menu).
3. Click **Turn Server ON** in the top-right corner.
4. Want it running automatically in the background on a headless Linux box? Run:
   ```bash
   systemctl --user enable --now vzrmcp-bridge.service
   ```

---

## Part 3 — Connecting Vezir on Your iPhone (No Cables Needed)

Make sure your **iPhone and your Mac/Linux computer are on the same Wi-Fi network**.

1. On your computer, open **vzrmcp** and turn the switch **ON**.
2. Click the **Connect Vezir** tab at the top of the vzrmcp window.
3. Make sure **"Listen on Wi-Fi LAN (0.0.0.0)"** is checked (if you change it, toggle the server OFF then ON once).
4. Copy two things from that page:
   - **MCP Endpoint URL** (looks like `http://192.168.1.25:7740/mcp`)
   - **Bearer Token** (looks like `pl-9a8b7c6d5e4f12`)
5. On your iPhone, open **Vezir**:
   - Go to **Settings › Connections › Add a connection**.
   - Tap **vzrmcp**.
   - Paste the **MCP Endpoint URL** and the **Bearer Token**.
   - Tap **Connect**.
6. That's it! Now you can ask Vezir things like *"Use vzrmcp to check what's on the connected phone screen."*

---

## Part 4 — Understanding the Colors & Safety Firewall

Inside the **Console** screen, each box drawn over the iPhone has a color that tells you its safety level at a glance:

| Box Color | Meaning | What Happens When Tapped |
| :--- | :--- | :--- |
| **Blue** | Safe navigation button (e.g., Search, Back, Open Cart) | Runs right away |
| **Amber / Yellow** | Sensitive or financial action (e.g., **Pay**, **Buy**, **Checkout**, **Delete**) | **Blocked automatically** — appears in the **Policy Firewall Queue** on the right for your 1-tap **Approve & Run** or **Reject** |
| **Red** | Password, CVV, or secret credential field | **Blocked automatically** and its typed value is replaced with `[REDACTED:SECRET]` |

> **Extra Safety Lock (Anti-Bait-and-Switch):** Even after you click **Approve**, if the phone screen suddenly changes (for example, a popup jumps in front of the button), vzrmcp cancels the tap automatically and asks again so the AI can never accidentally click the wrong thing.

---

## Part 5 — Quick Troubleshooting

| Problem | Easy Fix |
| :--- | :--- |
| Browser says `{"error":"Route not found"}` | Open `http://127.0.0.1:7740/` for the visual Console. `/mcp` and `/api/v1/vezir/envelope` are API links for Vezir/AI apps. |
| Vezir on iPhone says **"Couldn't reach it"** | Confirm both devices are on the **same Wi-Fi**, the switch in vzrmcp is **ON**, and **"Listen on Wi-Fi LAN (0.0.0.0)"** is checked. |
| Vezir says **"Unauthorized (401)"** | Copy the exact **Bearer Token** from the **Connect Vezir** tab and paste it in Vezir › Settings › Connections › vzrmcp › **Update token**. |
| Mac asks for Screen Recording permission | Open **System Settings › Privacy & Security › Screen & System Audio Recording** and enable vzrmcp / Terminal when using iPhone Mirroring. |
| Tapping or typing on a physical iPhone says `pymobiledevice3 not found` | Install it once in Terminal: `pipx install pymobiledevice3`. This drives the iPhone's touch screen and keyboard over Xcode's CoreDevice tunnel, so no extra Mac permission or window is needed. |
| A multi-step request in Vezir stops after opening the app | Update vzrmcp, then refresh the vzrmcp connection in Vezir (Connections › vzrmcp) so the new `phone_task` tool appears; ask again with "Use vzrmcp to …" so Vezir performs the whole sequence in one call. |
| Vezir only opens the app and never scrolls | Refresh the connection (Load tools again) and phrase one request with the whole task, e.g. "Use vzrmcp to open Safari, go to thevamp.app and scroll to the middle." The `phone_task` executor supports `wait_for_text`, `assert_text` and `scroll_to_text` now. |
| vzrmcp task finishes while you are in another app | The new vzrmcp-aware Vezir (build 89+) keeps the turn alive and shows a Dynamic Island / Lock Screen activity; allow Notifications for Vezir to get the "Vezir finished" banner, and refresh the vzrmcp connection once after updating either app. |
| Remote (Wi-Fi) REST calls return 401 | All `/api/v1/*` routes now require the Bearer token from non-loopback clients. Pass `Authorization: Bearer <token>` (Vezir's live preview does this automatically); the Mac's own desktop app and web console on 127.0.0.1 are exempt. |
| You want to replay a task | Ask Vezir to save it with `phone_recipe_save` (or call the tool) and later run it with `phone_recipe_run`; `phone_recipe_list` shows saved recipes. |
| Want to stop everything immediately? | Flip the top-right toggle to **OFF** or quit **vzrmcp** — the background server stops immediately. |


---

## Linux VM preview, guide and control (v0.5.0 / Vezir 1.0 build 98+)

Ask Vezir to start the Linux VM or use the vzrmcp **VM** page on the Mac. While a VM tool runs, Vezir's preview card above the composer shows the VM's Chromium screen (a compact 480 px JPEG thumbnail refreshed with ETag/304 requests). Tap the card to expand, and open it full-screen to fetch the crisp 1280 px PNG.

In full-screen VM preview, **Control** asks for confirmation and then gives a short-lived (two-minute) remote for that browser only: tap or drag the page to click/scroll, type in the field, and use Enter, Backspace, Back, Reload. Control ends when you press **Done**, close the sheet, background the app or let the timer run out. Never type passwords or payment details — the server audits every gesture and stops accepting the token at expiry.

MCP clients can read the same guidance programmatically: `prompts/list` offers `linux_vm_guide` and one prompt per saved phone recipe; `resources/list` exposes `vzrmcp://linux-vm/status`, `vzrmcp://linux-vm/guide`, `vzrmcp://linux-vm/screen` and `vzrmcp://phone/recipes`. `vm_task` runs an ordered VM plan in one tool call. On the Mac, `scripts/build-linux-vm-image.sh` saves a prebuilt image tar for fast first starts, and `VZRMCP_VM_CPUS`, `VZRMCP_VM_MEMORY_MB`, `VZRMCP_VM_IDLE_SECS` and `VZRMCP_VM_CONTROL_TTL` tune resources, idle auto-stop and control expiry.
