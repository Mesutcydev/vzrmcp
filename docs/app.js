/* ==========================================================================
   vzrmcp GitHub Page — Interactive Controls & Data (Zero Dependencies)
   ========================================================================== */

(function () {
  "use strict";

  // ------------------------------------------------------------------------
  // 1. Theme Switcher (Field Stone Light / Black Edition Dark)
  // ------------------------------------------------------------------------
  const root = document.documentElement;
  const themeBtn = document.getElementById("themeToggle");
  const themeLabel = document.getElementById("themeLabel");
  const themeLed = document.getElementById("themeLed");

  function applyTheme(theme) {
    root.setAttribute("data-theme", theme);
    if (themeLabel) themeLabel.textContent = theme === "dark" ? "BLACK" : "STONE";
    if (themeLed) {
      themeLed.className = "led " + (theme === "dark" ? "crimson" : "amber");
    }
    const heroImg = document.getElementById("heroShotImg");
    const heroChrome = document.getElementById("heroShotChrome");
    if (heroImg) {
      heroImg.src = theme === "dark" ? "screenshots/v1-tools-dark.jpg" : "screenshots/v1-tools-light.jpg";
    }
    if (heroChrome) {
      heroChrome.textContent =
        theme === "dark"
          ? "vzrmcp v1.0.0 · NATIVE MACOS 15 SWIFTUI · BLACK EDITION"
          : "vzrmcp v1.0.0 · NATIVE MACOS 15 SWIFTUI · FIELD STONE";
    }
    try {
      localStorage.setItem("vzrmcp-theme", theme);
    } catch (_) {}
  }

  let savedTheme = null;
  try {
    savedTheme = localStorage.getItem("vzrmcp-theme");
  } catch (_) {}

  const initialTheme =
    savedTheme ||
    (window.matchMedia && window.matchMedia("(prefers-color-scheme: dark)").matches
      ? "dark"
      : "light");
  applyTheme(initialTheme);

  if (themeBtn) {
    themeBtn.addEventListener("click", () => {
      const next = root.getAttribute("data-theme") === "dark" ? "light" : "dark";
      applyTheme(next);
    });
  }

  // ------------------------------------------------------------------------
  // 2. Interactive Screenshot Gallery & Full-Screen Lightbox
  // ------------------------------------------------------------------------
  const SHOTS = [
    {
      id: "v1-tools-light",
      src: "screenshots/v1-tools-light.jpg",
      chrome: "vzrmcp v1.0.0 · MCP TOOLBOX · FIELD STONE (LIGHT)",
      eyebrow: "01 · NATIVE MACOS 15 · MCP TOOLBOX (LIGHT)",
      title: "Toggle 4 modular tool packs with live 8K context budgeting",
      desc: "The v1.0.0 SwiftUI Tools view pairs an always-dark recessed LCD readout with toggleable Tool Packs and explicitly shared Mac Workspace folders — built on warm Field Stone hardware surfaces.",
      bullets: [
        "Recessed dark LCD panel displays exposed tools (34), active packs (4/4), context estimate (~4.2K), and a live 16-dot 8K model meter.",
        "Each pack uses a static 7×7 dot-matrix glyph drawn via SwiftUI Canvas at 0.0% idle CPU.",
        "Mac Workspace Folders enforces explicit user folder consent with canonical symlink guards."
      ]
    },
    {
      id: "v1-tools-dark",
      src: "screenshots/v1-tools-dark.jpg",
      chrome: "vzrmcp v1.0.0 · MCP TOOLBOX · BLACK EDITION (DARK)",
      eyebrow: "02 · NATIVE MACOS 15 · BLACK EDITION (DARK)",
      title: "Automatic Black Edition dark appearance with Vamp Crimson accents",
      desc: "Matches macOS Dark Mode automatically with deep #111111 hardware grounds, #1B1B1D module cards, crisp hairlines, and 4 live pack LED indicators anchored in the sidebar footer.",
      bullets: [
        "Adapts automatically to macOS Light, Dark, and High Contrast system appearances.",
        "Single signature Vamp Crimson accent reserved for active selection beacons, focal icon dots, and critical actions.",
        "Full keyboard shortcuts (⌘1–⌘6) across Tools, Linux VM, Phone, Approvals, Connect, and Activity."
      ]
    },
    {
      id: "v1-approvals",
      src: "screenshots/v1-approvals.jpg",
      chrome: "vzrmcp v1.0.0 · POLICY FIREWALL APPROVALS",
      eyebrow: "03 · NATIVE MACOS 15 · POLICY APPROVALS",
      title: "Human-in-the-loop approvals with fail-closed risk tiers",
      desc: "Every MEDIUM or HIGH risk action — sending messages, writing Mac workspace files, running Shortcuts, or touching Passwords/Payments — pauses here until you click Approve, Allow Once, or Reject.",
      bullets: [
        "Distinct visual hierarchy: green Approve for MEDIUM risk vs. crimson Allow Once for HIGH risk fail-closed tickets.",
        "Every ticket is bound to an Anti-TOCTOU frame sequence so screen changes cancel stale taps automatically.",
        "Chronological Recent Decisions log records every paused, approved, and rejected action."
      ]
    },
    {
      id: "v1-connect",
      src: "screenshots/v1-connect.jpg",
      chrome: "vzrmcp v1.0.0 · EPHEMERAL v2 QR & BONJOUR CONNECT",
      eyebrow: "04 · NATIVE MACOS 15 · CONNECT & PAIRING",
      title: "Zero-config Bonjour discovery & 180-second single-use QR pairing",
      desc: "Pair Vezir or any LocalMCPKit iOS app over local Wi-Fi without ever exposing your Mac's internal admin key. Every QR scan generates a 6-digit verification code and mints a revocable per-device token.",
      bullets: [
        "Single-use 180s QR secret (vzp_) with 6-digit SAS verification code (e.g. 482 · 917).",
        "Live Bonjour _mcp._tcp advertisement with TXT metadata for instant zero-config discovery.",
        "Paired Devices table lists every connected iPhone or desktop client with allowed packs and 1-click Revoke."
      ]
    },
    {
      id: "watchtower",
      src: "screenshots/watchtower.jpg",
      chrome: "vzrmcp · LIVE CONSOLE · :7740",
      eyebrow: "05 · LIVE CONSOLE & POLICY GUARD",
      title: "Watch every tap live — and freeze risky actions before they run",
      desc: "The embedded live console pairs an interactive iPhone viewport with a chronological Event Feed and the out-of-band Guard Queue for inspecting screen elements and policy tickets.",
      bullets: [
        "Real-time Event Feed shows local PII scrubbing ('2 secrets kept off the wire') before pixels or text leave your Mac.",
        "4-tier Guard Queue classifies every action into SAFE, LOW, MEDIUM, or HIGH risk outside the LLM.",
        "Anti-TOCTOU frame check verifies Frame #1284 has not changed before a single-use approval ticket executes."
      ]
    },
    {
      id: "linuxvm",
      src: "screenshots/linuxvm.jpg",
      chrome: "vzrmcp · LINUX VM · APPLE CONTAINER (ARM64)",
      eyebrow: "06 · LINUX SANDBOX & HEADLESS CHROMIUM",
      title: "A real Linux VM & Chromium browser on your Mac — with zero Docker",
      desc: "Powered by Apple's native container runtime, vzrmcp boots a persistent Debian arm64 micro-VM with Python 3.12, a shared /workspace folder, and Playwright-driven Chromium.",
      bullets: [
        "14 dedicated MCP tools (vm_exec, vm_read_file, browser_open, browser_click, browser_eval, vm_task).",
        "Loopback-only browser bridge (127.0.0.1:9223) with time-boxed, user-confirmed remote control tokens.",
        "Persistent /workspace shared folder + last 8 commands and full JSONL audit log."
      ]
    },
    {
      id: "models",
      src: "screenshots/models.jpg",
      chrome: "vzrmcp · LOCAL MODELS · OPENAI-COMPATIBLE (:7755)",
      eyebrow: "07 · LOCAL GGUF MODELS OVER WI-FI",
      title: "Run private GGUF models in isolated Apple containers for your iPhone",
      desc: "Host local quantized models (Qwen2.5 1.5B, 3B, 7B) right on your Mac with an OpenAI-compatible Wi-Fi endpoint so Vezir and other local agents get fast, private inference.",
      bullets: [
        "One-click Download & Start for quantized Q4_K_M models with clear RAM and context readouts.",
        "OpenAI-compatible /v1 endpoint authenticated with your bridge bearer token over local Wi-Fi.",
        "Pairs cleanly with modular Tool Packs so smaller 1.5B–8B models never overflow their 8K context window."
      ]
    },
    {
      id: "v1-menubar",
      src: "screenshots/v1-menubar.jpg",
      chrome: "vzrmcp v1.0.0 · NATIVE MACOS MENUBAREXTRA POPOVER",
      eyebrow: "08 · NATIVE MENUBAREXTRA POPOVER",
      title: "Quietly runs in your menu bar at 0.0% idle CPU via SSE",
      desc: "Closing the main window keeps phoned running silently in the macOS menu bar with instant access to Bridge Server, Phone Mirroring, Apple container VMs, and pending pairing/approval alerts.",
      bullets: [
        "Surfaces pending pairing requests and Policy Firewall approvals right at the top of the popover.",
        "Toggle Bridge Server, Phone Mirroring, and local Apple container VMs in one click."
      ]
    }
  ];

  let activeShotIndex = 0;

  const galImg = document.getElementById("galleryImg");
  const galChrome = document.getElementById("galleryChrome");
  const galEyebrow = document.getElementById("galleryEyebrow");
  const galTitle = document.getElementById("galleryTitle");
  const galDesc = document.getElementById("galleryDesc");
  const galBullets = document.getElementById("galleryBullets");
  const galTabs = document.querySelectorAll("[data-shot-tab]");
  const galThumbs = document.querySelectorAll("[data-shot-thumb]");

  function selectShot(index) {
    activeShotIndex = (index + SHOTS.length) % SHOTS.length;
    const shot = SHOTS[activeShotIndex];
    if (galImg) {
      galImg.src = shot.src;
      galImg.alt = shot.title;
    }
    if (galChrome) galChrome.textContent = shot.chrome;
    if (galEyebrow) galEyebrow.textContent = shot.eyebrow;
    if (galTitle) galTitle.textContent = shot.title;
    if (galDesc) galDesc.textContent = shot.desc;
    if (galBullets) {
      galBullets.innerHTML = shot.bullets
        .map((b) => `<li><span class="led green"></span><span>${b}</span></li>`)
        .join("");
    }
    galTabs.forEach((btn, idx) => {
      const isOn = idx === activeShotIndex;
      btn.setAttribute("aria-selected", String(isOn));
      btn.classList.toggle("active", isOn);
    });
    galThumbs.forEach((btn, idx) => {
      btn.classList.toggle("active", idx === activeShotIndex);
    });
  }

  galTabs.forEach((btn) => {
    btn.addEventListener("click", () => selectShot(Number(btn.dataset.shotTab)));
  });
  galThumbs.forEach((btn) => {
    btn.addEventListener("click", () => selectShot(Number(btn.dataset.shotThumb)));
  });

  // Lightbox
  const lightbox = document.getElementById("lightbox");
  const lbImg = document.getElementById("lbImg");
  const lbTitle = document.getElementById("lbTitle");
  const lbCaption = document.getElementById("lbCaption");
  const lbClose = document.getElementById("lbClose");
  const lbPrev = document.getElementById("lbPrev");
  const lbNext = document.getElementById("lbNext");
  let lbIndex = 0;

  function openLightbox(index) {
    lbIndex = (index + SHOTS.length) % SHOTS.length;
    const shot = SHOTS[lbIndex];
    if (!lightbox || !lbImg) return;
    lbImg.src = shot.src;
    lbImg.alt = shot.title;
    if (lbTitle) lbTitle.textContent = shot.chrome;
    if (lbCaption) lbCaption.textContent = shot.title + " — " + shot.desc;
    lightbox.classList.add("open");
    document.body.style.overflow = "hidden";
  }

  function closeLightbox() {
    if (!lightbox) return;
    lightbox.classList.remove("open");
    document.body.style.overflow = "";
  }

  document.querySelectorAll("[data-open-lightbox]").forEach((el) => {
    el.addEventListener("click", () => {
      const raw = el.dataset.openLightbox;
      let idx = 0;
      if (raw === "current") {
        idx = activeShotIndex;
      } else if (raw === "hero") {
        idx = root.getAttribute("data-theme") === "dark" ? 1 : 0;
      } else {
        idx = Number(raw);
      }
      openLightbox(idx);
    });
  });

  if (lbClose) lbClose.addEventListener("click", closeLightbox);
  if (lbPrev) lbPrev.addEventListener("click", () => openLightbox(lbIndex - 1));
  if (lbNext) lbNext.addEventListener("click", () => openLightbox(lbIndex + 1));
  if (lightbox) {
    lightbox.addEventListener("click", (e) => {
      if (e.target === lightbox) closeLightbox();
    });
  }
  document.addEventListener("keydown", (e) => {
    if (!lightbox || !lightbox.classList.contains("open")) return;
    if (e.key === "Escape") closeLightbox();
    if (e.key === "ArrowLeft") openLightbox(lbIndex - 1);
    if (e.key === "ArrowRight") openLightbox(lbIndex + 1);
  });

  // Initialize gallery
  selectShot(0);

  // ------------------------------------------------------------------------
  // 3. Interactive Tool Packs Calculator + 16-Dot 8K Model Budget Meter
  // ------------------------------------------------------------------------
  const PACK_DATA = {
    web: { tools: 2, tokens: 240 },
    mac_workspace: { tools: 8, tokens: 720 },
    linux_vm: { tools: 14, tokens: 1550 },
    phone: { tools: 10, tokens: 1650 }
  };

  const packToggles = document.querySelectorAll("[data-pack-toggle]");
  const meterPips = document.querySelectorAll("#dotMeter .dot-meter-pip");
  const statTools = document.getElementById("statTools");
  const statPacks = document.getElementById("statPacks");
  const statTokens = document.getElementById("statTokens");
  const statPct = document.getElementById("statPct");

  function updateBudget() {
    let totalTools = 0;
    let totalTokens = 0;
    let activeCount = 0;

    packToggles.forEach((input) => {
      const id = input.dataset.packToggle;
      const card = document.querySelector(`[data-pack-card="${id}"]`);
      if (input.checked) {
        activeCount++;
        totalTools += PACK_DATA[id].tools;
        totalTokens += PACK_DATA[id].tokens;
        if (card) card.classList.remove("is-off");
      } else {
        if (card) card.classList.add("is-off");
      }
    });

    const ratio = Math.min(Math.max(totalTokens / 8192, 0), 1);
    const pct = Math.round(ratio * 100);
    const count = meterPips.length || 16;
    const litCount = ratio === 0 ? 0 : Math.max(1, Math.round(ratio * count));
    const warnStart = Math.floor(count * 0.75);

    meterPips.forEach((pip, idx) => {
      pip.className = "dot-meter-pip";
      if (idx < litCount) {
        if (idx >= warnStart) {
          pip.classList.add("lit-crimson");
        } else if (idx === litCount - 1 && litCount >= count / 2) {
          pip.classList.add("lit-amber");
        } else {
          pip.classList.add("lit-normal");
        }
      }
    });

    if (statTools) statTools.textContent = String(totalTools);
    if (statPacks) statPacks.textContent = `${activeCount}/4`;
    if (statTokens) {
      statTokens.textContent =
        totalTokens >= 1000 ? `~${(totalTokens / 1000).toFixed(1)}K` : `~${totalTokens}`;
    }
    if (statPct) statPct.textContent = `${pct}% OF 8K BUDGET`;
  }

  packToggles.forEach((input) => {
    input.addEventListener("change", updateBudget);
  });
  updateBudget();

  // ------------------------------------------------------------------------
  // 4. Complete 34-Tool Filterable Reference Table
  // ------------------------------------------------------------------------
  const ALL_TOOLS = [
    // Web Research (2)
    { name: "web_search", pack: "web", packLabel: "Web Research", ro: true, guard: "SSRF-safe public IPs", desc: "Search the public web and return compact structured results." },
    { name: "web_fetch", pack: "web", packLabel: "Web Research", ro: true, guard: "DNS-pinned every hop", desc: "Fetch a public webpage and convert HTML into clean, compact Markdown." },
    // Mac Workspace (8)
    { name: "mac_list_files", pack: "mac_workspace", packLabel: "Mac Workspace", ro: true, guard: "Shared folders only", desc: "List directories and files inside user-approved Mac folders." },
    { name: "mac_read_file", pack: "mac_workspace", packLabel: "Mac Workspace", ro: true, guard: "Canonical symlink guard", desc: "Read text file contents strictly within shared Mac folders." },
    { name: "mac_search_files", pack: "mac_workspace", packLabel: "Mac Workspace", ro: true, guard: "Shared folders only", desc: "Search file names and text across explicitly shared Mac folders." },
    { name: "mac_write_file", pack: "mac_workspace", packLabel: "Mac Workspace", ro: false, guard: "Requires Approval", desc: "Create or update a file in a shared folder after human Policy approval." },
    { name: "mac_clipboard_read", pack: "mac_workspace", packLabel: "Mac Workspace", ro: true, guard: "Auto PII-redacted", desc: "Read the Mac clipboard with OTPs, cards, API keys, and tokens scrubbed." },
    { name: "mac_clipboard_write", pack: "mac_workspace", packLabel: "Mac Workspace", ro: false, guard: "Low risk", desc: "Place text onto the Mac clipboard for easy pasting." },
    { name: "mac_run_shortcut", pack: "mac_workspace", packLabel: "Mac Workspace", ro: false, guard: "Requires Approval", desc: "Run a named Apple Shortcut on the Mac after Policy Firewall approval." },
    { name: "mac_notify", pack: "mac_workspace", packLabel: "Mac Workspace", ro: false, guard: "Low risk", desc: "Post a native macOS notification banner to alert the user." },
    // Linux Sandbox & Browser (14)
    { name: "vm_status", pack: "linux_vm", packLabel: "Linux VM", ro: true, guard: "Workspace sandbox", desc: "Inspect Linux VM state, CPU/RAM specs, current browser URL, and recent history." },
    { name: "vm_start", pack: "linux_vm", packLabel: "Linux VM", ro: false, guard: "Apple container", desc: "Build (first time) and boot the persistent arm64 Debian micro-VM." },
    { name: "vm_stop", pack: "linux_vm", packLabel: "Linux VM", ro: false, guard: "Preserves /workspace", desc: "Stop the Linux VM while preserving all shared /workspace files on Mac." },
    { name: "vm_exec", pack: "linux_vm", packLabel: "Linux VM", ro: false, guard: "Audited · blocks .vzrmcp", desc: "Run a non-interactive shell command (Python 3.12, bash) inside the VM." },
    { name: "vm_read_file", pack: "linux_vm", packLabel: "Linux VM", ro: true, guard: "Clamped to /workspace", desc: "Read a relative text file (up to 200 KB) from the VM workspace." },
    { name: "vm_write_file", pack: "linux_vm", packLabel: "Linux VM", ro: false, guard: "Clamped to /workspace", desc: "Write a relative text file (up to 200 KB) inside the VM workspace." },
    { name: "vm_list_files", pack: "linux_vm", packLabel: "Linux VM", ro: true, guard: "Clamped to /workspace", desc: "List files and folders inside the shared /workspace directory." },
    { name: "browser_open", pack: "linux_vm", packLabel: "Linux VM", ro: false, guard: "Headless Chromium", desc: "Navigate the VM's Chromium browser to a URL (live preview in Vezir)." },
    { name: "browser_read", pack: "linux_vm", packLabel: "Linux VM", ro: true, guard: "Read-only extract", desc: "Extract current URL, title, and visible text from the VM browser." },
    { name: "browser_click", pack: "linux_vm", packLabel: "Linux VM", ro: false, guard: "Audited gesture", desc: "Click a web element by CSS selector or visible text inside Chromium." },
    { name: "browser_type", pack: "linux_vm", packLabel: "Linux VM", ro: false, guard: "Audited input", desc: "Fill a web form input by CSS selector or label, with optional submit." },
    { name: "browser_scroll", pack: "linux_vm", packLabel: "Linux VM", ro: false, guard: "Audited gesture", desc: "Scroll the active Chromium page vertically by a pixel offset." },
    { name: "browser_eval", pack: "linux_vm", packLabel: "Linux VM", ro: false, guard: "Sandbox JS", desc: "Evaluate a JavaScript expression in the browser page and return JSON." },
    { name: "vm_task", pack: "linux_vm", packLabel: "Linux VM", ro: false, guard: "1–24 ordered steps", desc: "Run a multi-step shell + browser plan in one tool call." },
    // Phone Control (10)
    { name: "phone_list_devices", pack: "phone", packLabel: "Phone Control", ro: true, guard: "SAFE_READ", desc: "Enumerate connected CoreDevice iPhones, Simulators, and Mirroring targets." },
    { name: "phone_select_transport", pack: "phone", packLabel: "Phone Control", ro: false, guard: "LOW_RISK", desc: "Switch active transport (CoreDevice, Continuity Mirror, simctl, demo)." },
    { name: "phone_observe", pack: "phone", packLabel: "Phone Control", ro: true, guard: "PII-redacted + 4×8 tile", desc: "Capture normalized 0..1000 ScreenSnapshot with local PII redaction." },
    { name: "phone_act", pack: "phone", packLabel: "Phone Control", ro: false, guard: "4-Tier Policy Firewall", desc: "Execute one phone gesture (tap, swipe, type, button, launch_app, open_url)." },
    { name: "phone_task", pack: "phone", packLabel: "Phone Control", ro: false, guard: "Pauses on Medium/High", desc: "Run an ordered phone workflow (tap_text, wait_for_text, scroll_to_text) in one call." },
    { name: "phone_recipe_list", pack: "phone", packLabel: "Phone Control", ro: true, guard: "SAFE_READ", desc: "List saved named phone_task automation recipes." },
    { name: "phone_recipe_save", pack: "phone", packLabel: "Phone Control", ro: false, guard: "Up to 50 recipes", desc: "Save or update a reusable deterministic recipe (1–20 steps)." },
    { name: "phone_recipe_run", pack: "phone", packLabel: "Phone Control", ro: false, guard: "4-Tier Policy Firewall", desc: "Replay a saved recipe with 0-token determinism through the firewall." },
    { name: "phone_recipe_delete", pack: "phone", packLabel: "Phone Control", ro: false, guard: "Destructive hint", desc: "Delete a saved phone automation recipe by name." },
    { name: "phone_policy_status", pack: "phone", packLabel: "Phone Control", ro: true, guard: "No self-approval", desc: "Inspect pending Policy Firewall tickets (approvals happen only on Mac)." }
  ];

  const toolTableBody = document.getElementById("toolTableBody");
  const toolFilterBtns = document.querySelectorAll("[data-tool-filter]");
  const toolSearch = document.getElementById("toolSearch");
  const toolCountLabel = document.getElementById("toolCountLabel");
  let currentPackFilter = "all";

  function renderToolsTable() {
    if (!toolTableBody) return;
    const q = (toolSearch ? toolSearch.value : "").trim().toLowerCase();
    const filtered = ALL_TOOLS.filter((t) => {
      const packOk = currentPackFilter === "all" || t.pack === currentPackFilter;
      const queryOk =
        !q ||
        t.name.toLowerCase().includes(q) ||
        t.desc.toLowerCase().includes(q) ||
        t.packLabel.toLowerCase().includes(q) ||
        t.guard.toLowerCase().includes(q);
      return packOk && queryOk;
    });

    if (toolCountLabel) {
      toolCountLabel.textContent = `Showing ${filtered.length} of ${ALL_TOOLS.length} tools`;
    }

    if (filtered.length === 0) {
      toolTableBody.innerHTML =
        '<tr><td colspan="5" style="text-align:center;padding:24px;">No matching MCP tools found.</td></tr>';
      return;
    }

    toolTableBody.innerHTML = filtered
      .map((t) => {
        const roBadge = t.ro
          ? '<span class="pill green">READ-ONLY</span>'
          : '<span class="pill amber">ACTION</span>';
        return `
          <tr>
            <td><code>${t.name}</code></td>
            <td><strong>${t.packLabel}</strong></td>
            <td>${roBadge}</td>
            <td>${t.guard}</td>
            <td>${t.desc}</td>
          </tr>
        `;
      })
      .join("");
  }

  toolFilterBtns.forEach((btn) => {
    btn.addEventListener("click", () => {
      currentPackFilter = btn.dataset.toolFilter;
      toolFilterBtns.forEach((b) => b.classList.toggle("active", b === btn));
      renderToolsTable();
    });
  });

  if (toolSearch) {
    toolSearch.addEventListener("input", renderToolsTable);
  }
  renderToolsTable();

  // ------------------------------------------------------------------------
  // 5. Interactive Local PII Redactor Simulator
  // ------------------------------------------------------------------------
  const redactorToggle = document.getElementById("redactorToggle");
  const redactorStateBadge = document.getElementById("redactorStateBadge");
  const redactorRows = document.querySelectorAll("[data-raw-val]");

  function updateRedactorDemo() {
    const isRedacted = !redactorToggle || redactorToggle.checked;
    if (redactorStateBadge) {
      redactorStateBadge.textContent = isRedacted ? "REDACTOR ON · SAFE FOR AI" : "RAW SCREEN (NEVER SENT)";
      redactorStateBadge.className = "pill " + (isRedacted ? "green" : "crimson");
    }
    redactorRows.forEach((el) => {
      el.textContent = isRedacted ? el.dataset.maskedVal : el.dataset.rawVal;
      el.classList.toggle("is-masked", isRedacted);
    });
  }

  if (redactorToggle) {
    redactorToggle.addEventListener("change", updateRedactorDemo);
  }
  updateRedactorDemo();

  // ------------------------------------------------------------------------
  // 6. Quick Start Tabs & One-Click Copy Buttons
  // ------------------------------------------------------------------------
  const qsTabs = document.querySelectorAll("[data-qs-tab]");
  const qsPanels = document.querySelectorAll("[data-qs-panel]");

  qsTabs.forEach((tab) => {
    tab.addEventListener("click", () => {
      const target = tab.dataset.qsTab;
      qsTabs.forEach((t) => {
        const active = t === tab;
        t.classList.toggle("active", active);
        t.setAttribute("aria-selected", String(active));
      });
      qsPanels.forEach((panel) => {
        panel.hidden = panel.dataset.qsPanel !== target;
      });
    });
  });

  document.querySelectorAll("[data-copy-target]").forEach((btn) => {
    btn.addEventListener("click", async () => {
      const codeEl = document.getElementById(btn.dataset.copyTarget);
      if (!codeEl) return;
      const text = codeEl.textContent || "";
      try {
        await navigator.clipboard.writeText(text);
        const orig = btn.textContent;
        btn.textContent = "COPIED ✓";
        setTimeout(() => {
          btn.textContent = orig;
        }, 1600);
      } catch (_) {
        // Fallback
        const ta = document.createElement("textarea");
        ta.value = text;
        document.body.appendChild(ta);
        ta.select();
        document.execCommand("copy");
        document.body.removeChild(ta);
        const orig = btn.textContent;
        btn.textContent = "COPIED ✓";
        setTimeout(() => {
          btn.textContent = orig;
        }, 1600);
      }
    });
  });
})();
