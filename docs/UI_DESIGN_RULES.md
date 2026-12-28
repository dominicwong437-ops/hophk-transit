# HopHK Transit — UI Design System Rules (UI-0)

This document locks the shared **UI-0** contract referenced by every `UI-ALL` commit. All screens, sheets, and shared widgets MUST comply with these tokens, accessibility guarantees, and copy rules in both light and dark themes.

## 1. Light & Dark Token Table (`HopHkColors`)

All foreground/background pairs are registered on both `HopHkTheme.lightTheme()` and `HopHkTheme.darkTheme()` via the `ThemeExtension<HopHkColors>` (`HopHkColors.of(context)`). Every text/background pair meets or exceeds WCAG 2.1 AA (`>= 4.5:1`).

| Token Pair | Light Hex (fg / bg) | Light Ratio | Dark Hex (fg / bg) | Dark Ratio |
|---|---|---|---|---|
| `textPrimary` / `cardSurface` | `#0F172A` / `#FFFFFF` | 17.85:1 (AAA) | `#F1F5F9` / `#162032` | 14.90:1 (AAA) |
| `textSecondary` / `cardSurface` | `#475569` / `#FFFFFF` | 7.58:1 (AAA) | `#CBD5E1` / `#162032` | 10.99:1 (AAA) |
| `textMuted` / `cardSurface` | `#64748B` / `#FFFFFF` | 4.76:1 (AA) | `#94A3B8` / `#162032` | 6.36:1 (AA) |
| `textPrimary` / `surfaceBg` | `#0F172A` / `#F5F7FA` | 16.63:1 (AAA) | `#F1F5F9` / `#0B1220` | 17.09:1 (AAA) |
| `accentTeal` / `cardSurface` | `#00796B` / `#FFFFFF` | 5.32:1 (AA) | `#2DD4BF` / `#162032` | 8.77:1 (AAA) |
| `selectedFg` / `selectedBg` | `#FFFFFF` / `#00796B` | 5.32:1 (AA) | `#042F2E` / `#2DD4BF` | 7.77:1 (AAA) |
| `etaLiveFg` / `etaLiveBg` | `#047857` / `#ECFDF5` | 5.21:1 (AA) | `#34D399` / `#064E3B` | 5.06:1 (AA) |
| `etaSchedFg` / `etaSchedBg` | `#92400E` / `#FFFBEB` | 6.84:1 (AA) | `#FCD34D` / `#451A03` | 10.39:1 (AAA) |
| `etaStaleFg` / `etaStaleBg` | `#475569` / `#F1F5F9` | 6.92:1 (AA) | `#CBD5E1` / `#1E293B` | 9.85:1 (AAA) |
| `dangerFg` / `dangerBg` | `#991B1B` / `#FEF2F2` | 7.60:1 (AAA) | `#FCA5A5` / `#450A0A` | 8.51:1 (AAA) |
| `cardBorder` (non-text) | `#E2E8F0` on `#FFFFFF` | structural | `#263449` on `#162032` | structural |

### Brightness-Aware ETA Chips
- Always resolve ETA chip colors via `HopHkTheme.etaChipColorsOf(context, style)` or `HopHkTheme.etaChipColors(style, brightness: brightness)` so dark-mode ETA chips never render dark-on-dark.

## 2. Shared Three-State Widgets (`app/lib/ui/widgets/ui_state_views.dart`)
All screens with asynchronous or optional data MUST use the shared brightness-aware widgets:
- `HopHkLoadingView({String? message})` — default `載入中…`
- `HopHkEmptyView({required IconData icon, required String title, String? subtitle, Widget? action})`
- `HopHkErrorView({required String message, VoidCallback? onRetry, String retryLabel = '重試'})`
- `HopHkUnverifiedDataNotice({String message = '暫未有已核實資料'})` — strictly for unverified/absent datasets (e.g. live `bbi_rule == 0`). Never say `沒有優惠`.

## 3. Copy & Language Rules
- Use **written Traditional Chinese (書面語)** across all user-facing copy.
- No Cantonese colloquialisms.
- No English developer jargon in user-facing UI (e.g. no `Tier-A`, `Stop code:`, or raw `Scheduled`).

## 4. Colour Rule — Filled = Selected Only
- **Filled accent colour (`selectedBg`/`selectedFg`) is reserved strictly for the active/selected state and the primary CTA.**
- Unselected chips, tabs, action pills, and secondary controls MUST use an outlined or transparent surface.

## 5. Fake-Display Ban
- NEVER fabricate or hardcode counts, MTR exits (e.g. `出口 A`), platforms (e.g. `1 號月台`), BBI discounts, or ETAs.
- When verified data is absent (e.g. live `bbi_rule == 0`), show `轉乘優惠 ›` (with NO count) and `暫未有已核實資料` (`HopHkUnverifiedDataNotice`) inside the sheet.
- Any `UI-ALL` fixture views are preview/test-only and MUST NEVER be reachable with fixture data in production builds.

## 6. Route Badge Rule
- Official operator colour + mode icon + route code only (no operator name prefix).
- MTR uses official line name + official line colour (no `港鐵` prefix).

## 7. Section-Fare ONE-Marker Rule
- Show a slim amber divider `分段收費起點 · $X.X` between fare sections alongside the per-stop fare column.
- Do NOT render a redundant section-fare pill on the stop row itself.

## 8. Service Status Dot Scope & Accessibility Rule
- `ServiceStatusIndicator` renders a **visual dot/icon ONLY** (ZERO inline status prose).
- Wrapped in `Semantics(label: serviceStatusLabelZh(tone))` and `Tooltip(message: serviceStatusLabelZh(tone), triggerMode: TooltipTriggerMode.tap)`:
  - `ServiceStatusTone.normal` → `正常服務`
  - `ServiceStatusTone.amber` → `延誤或部分受阻`
  - `ServiceStatusTone.red` → `暫停服務或嚴重受阻`
  - `ServiceStatusTone.grey` → `非服務時間`
- **Scope:**
  - **Journey Planner results:** NO status dot (all returned routes are in operation).
  - **Route Detail:** Keep the 4-state status dot (routes are searchable outside service hours).

## 9. Scenario 3 — Last-Bus Warning Definition
- Implemented in `computeRouteServiceStatus` (`app/lib/ui/route_service_status.dart`).
- Entering `RouteDetailScreen` from Journey Planner (`RouteDetailEntrySource.planRoute`) with no higher-severity (`red`/`amber`) disruption resolves to `ServiceStatusTone.amber` (`isLastBus: true`) **if and only if**:
  1. `etaMatchesRoute` holds (exact `route_uid` and `direction`),
  2. `boardingStopEtaCount == 1`, AND
  3. every preceding stop (`seq < boardingSeq`) has `<= 1` remaining live ETA (`precedingStopsMaxEtaCount != null && precedingStopsMaxEtaCount <= 1`).
- Entering from search/browse (`RouteDetailEntrySource.searchRoute`) never triggers Scenario 3 (`isLastBus: false`).
