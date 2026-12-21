# vzrmcp Design System — Dot-Matrix / Field Unit

Visual language aligned with the **Framed Twin-Clasp Bond box** dot-matrix app icon and `Vamp Assistant`'s hardware aesthetic.

## Core Principles
1. **Dot-matrix identity**: Static circular dot geometry drawn via `Canvas` (`DotBondMark`, `DotPackGlyph`, `DotLED`, `DotMeter`, `DotRule`, `DotMatrixBackdrop`) — **0.0% idle CPU** (zero timers or looping shaders).
2. **Hardware surfaces**: Warm stone in Light mode (`#E8E7E3` ground, `#F6F5F2` module cards), black-edition in Dark mode (`#111111` ground, `#1B1B1D` module cards), and always-dark recessed LCD readouts (`#141416` / `#09090B`).
3. **One signature accent**: Vamp crimson (`#D71921` Light / `#FF3B30` Dark) matching the Bond box combination lock dot, reserved for active switches, the focal icon dot, and critical alerts.
4. **Silkscreen typography**: Tracked uppercase monospaced labels (`FieldPrint`) paired with clean system sans titles and locale-safe `Text(verbatim:)` for ports, tool counts, and token budgets.

## Files
- [Tokens.swift](../apps/desktop-bridge/Sources/Design/Tokens.swift) — `VZ.Palette` adaptive colors, spacing (`4pt` grid), radii, typography, and `VZStatus`.
- [DotPrimitives.swift](../apps/desktop-bridge/Sources/Design/DotPrimitives.swift) — `DotBondMark`, `DotLogoTile`, `DotPackGlyph`, `DotLED`, `DotMeter`, `DotRule`, `DotMatrixBackdrop`, `FieldPrint`, `DotCard`, `DotLCDPanel`.
- [Components.swift](../apps/desktop-bridge/Sources/Design/Components.swift) — `VZPage`, `VZCard`, `StatusBadge`, `VZCopyField`, dark LCD `VZCodeBlock`, `VZBanner`, `VZToast`, `VZKeyValue`, `VZIconButton`.
