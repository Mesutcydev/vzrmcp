# vzrmcp Design System

Source of truth: [`Sources/Design/Tokens.swift`](../apps/desktop-bridge/Sources/Design/Tokens.swift) and [`Sources/Design/Components.swift`](../apps/desktop-bridge/Sources/Design/Components.swift).

## Principles
1. **Native first.** System fonts, semantic system colors, standard controls (`Toggle`, `Form`, `GroupBox`, `NavigationSplitView`, `List`). No hardcoded hex values. Light, Dark and Increase Contrast come for free.
2. **One vocabulary.** Every state (VM, risk, activity, connectivity) maps to a `VZStatus`; the same meaning always has the same color *and* symbol.
3. **Calm by default.** Color is reserved for state and the single primary action on a screen.
4. **Never color alone.** Banners and badges pair color with a symbol or text label.
5. **Quiet when hidden.** UI work (polling, streaming, animation) stops when the window or popover is not visible.

## Tokens (`VZ`)

| Group | Tokens |
| :-- | :-- |
| Spacing (4pt grid) | `xxs 2` · `xs 4` · `sm 8` · `md 12` · `lg 16` · `xl 20` · `xxl 32` |
| Radius | `control 6` (fields, code) · `card 10` (cards, banners) · `device 28` (phone bezel) |
| Layout | `pageWidth 960` · sidebar `180/205/240` · inspector `260` · popover `310` · window min `740×520` · QR `152` |
| Typography | `pageTitle` `cardTitle` `body` `secondary` `caption` `label` `mono` `monoSmall` — semantic text styles only (Dynamic Type safe) |
| Motion | `quick 0.18s` · `standard 0.25s` ease-out |
| Surfaces | `window` · `field` · `stage` · `separator` (system semantic colors) |

## Status (`VZStatus`)

| Status | Color | Symbol | Used for |
| :-- | :-- | :-- | :-- |
| `neutral` | secondary | `circle` | Stopped, not created, offline |
| `active` | accent | `circle.fill` | VM activity |
| `success` | green | `checkmark.circle.fill` | Running, safe, clear queue |
| `info` | blue | `info.circle.fill` | Starting, low risk, actions |
| `caution` | orange | `exclamationmark.triangle.fill` | Building, medium risk, needs approval |
| `danger` | red | `xmark.octagon.fill` | Error, high risk |

Domain types expose `.status` (`LinuxVM`, `RiskLevel`, `ActivityKind`); their `tint` properties derive from it, so there is exactly one color mapping.

## Components

| Component | Purpose |
| :-- | :-- |
| `VZPage` | Scrolling page with standard padding, reading width and window background |
| `VZCard(title) { }` | Titled grouped surface (native `GroupBox`), optional trailing view |
| `StatusBadge(text:status:)` | Capsule state indicator |
| `VZBanner(status:title:message:) { actions }` | Inline non-modal message with symbol and actions |
| `VZCopyField` | Labeled monospaced value + Copy |
| `VZCodeBlock` | Selectable monospaced block |
| `.vzInset()` | Recessed field surface modifier |
| `VZKeyValue` | Label/value row |
| `VZIconButton` | Icon-only button with required accessible title |
| `VZToast` | Transient confirmation (material, non-interactive) |

## Rules
- Use `VZ.Space`/`VZ.Radius` instead of literals; add a token before adding a new number.
- Use `VZStatus` for any state color; never pick `.green/.orange/.red` directly in views.
- Prefer native controls and `.buttonStyle(.bordered/.borderedProminent)`; one `borderedProminent` per region.
- Icon-only controls must carry a title (`VZIconButton`) for VoiceOver and tooltips.
- Format ports and counters with `Text(verbatim:)` to avoid locale grouping (`7.740`).
- New pages start with `VZPage`; new groups start with `VZCard`.
