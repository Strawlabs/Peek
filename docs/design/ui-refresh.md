# UI refresh: finance-grade, calm, verifiable

Status: implemented for the shell, the verification flow (Upload files → Anthropic → Spend verification) and the Overview. Other screens inherit the tokens but keep their old layouts (see [Coverage](#coverage)).

This extends the Stitch design system rather than replacing it. The Stitch token names (`background`, `surface-container-*`, `on-surface`, `primary`, …) are kept, with new values, so every screen moves together. New tokens are additive.

## Why

Peek wants to be **the independent verifier of AI savings claims**. A CFO opening it should see numbers that visibly reconcile, with the evidence one click away. The old UI read as a generic enterprise admin dashboard.

### Audit of the old look

Screenshots: `docs/design/screenshots/before-*`.

| What we saw | Why it felt traditional |
|---|---|
| Navy "glass" cards with blur, glow and a border on every box | Decoration competes with the numbers, and every panel has the same weight |
| Headings rendered at body size: `text-headline-*`, `text-body-*` and `text-label-*` were used everywhere but never defined | There is no hierarchy. The page title "Pilot Report" was 14px. |
| Sidebar labels, buttons and Material icons in JetBrains Mono | It reads like a terminal, and long labels truncate ("Executive Overv…") |
| 15 flat nav items in three lists, with a dashed, highlighted "Proxy Playground" | A dense menu with no priority. Admin tools are as loud as the product. |
| `UPPERCASE 10–11px` labels on every stat and table header | Shouty, and hard to read at a glance |
| Stat boxes ("TOTAL SPEND (30D) $0.00 Analyze Spend →") | The boxes carry no trend or context, and the CTA is crammed into the tile |
| Pilot report: four equal KPI tiles, then a table-like list | The reconciliation story (invoice = charges, the gate, the checks) was not the hero |
| Pill buttons in lavender with dark text, emoji in toasts (✅ ℹ️ 🎉) | Consumer-app feel |
| Header: org badge, a search field that did nothing, a stock avatar photo from a third-party URL | Clutter, and a needless external request |
| Mobile: the header overflowed and the tables scrolled the whole page sideways | Broken at 390px |
| Overview showed $0.00 for the pilot demo | It only reads proxy telemetry, so the reconciled ledger was invisible from the home page |

## Principles

1. **Numbers first.** The largest thing on a screen is a reconciled figure. Use tabular figures (`.num`) for every number so columns line up.
2. **Show the check, not just the claim.** Every headline total sits next to its proof: a status (icon + word), the gate it is measured against, and the evidence IDs.
3. **Calm surfaces, one accent.** Neutral graphite (dark) or paper (light), and one indigo accent for interaction. Colour beyond that means status or a data series, nothing else.
4. **Fewer borders, more space.** Panels are flat with one hairline border. Inside a panel, separate by space and a single divider. Never box inside a box.
5. **Every state is designed:** loading (skeleton rows), empty (icon, sentence and next action), error (inline alert with the server's message) and success.

## Tokens

All tokens are in `src/index.css`. The dark values are in `@theme` and the light values in `:root[data-theme="light"]`. The theme is chosen before first paint by a small script in `index.html` (saved choice, otherwise `prefers-color-scheme`), and is toggled from the header or the command palette (`src/lib/theme.ts`).

### Colour

| Role | Token | Dark | Light |
|---|---|---|---|
| Canvas | `background` | `#0c0e12` | `#f6f7f9` |
| Sidebar | `surface-container-low` | `#101317` | `#fbfbfc` |
| Panel | `surface-container` | `#14171c` | `#ffffff` |
| Raised, hover | `surface-container-high` | `#1b1f26` | `#f1f3f6` |
| Overlay (menus, palette) | `surface-container-lowest` | `#090b0e` | `#ffffff` |
| Hairline | `outline-variant` | `#272c35` | `#e3e6eb` |
| Ink | `on-surface` | `#e8ebf0` | `#14171c` |
| Muted ink | `on-surface-variant` | `#a3abb8` | `#4b5361` |
| Faint ink (labels) | `outline` | `#8a93a1` | `#5f6876` |
| Accent | `primary` / `on-primary` | `#8b98ff` / `#0c0e1f` | `#4352d8` / `#ffffff` |
| Selected nav | `secondary-container` | `#1f2430` | `#eceefb` |
| Positive | `positive` / `positive-soft` | `#4ade80` / `#0f2a1b` | `#047857` / `#e7f6ef` |
| Negative | `negative` / `negative-soft` | `#f87171` / `#2f1416` | `#b42318` / `#fdecea` |
| Warning | `warning` / `warning-soft` | `#fbbf24` / `#2d2410` | `#a15c07` / `#fdf3dc` |

**Contrast (WCAG 2.1).** The lowest ratios, computed against the canvas, a panel and a raised surface:

- **Dark:** muted 7.1, faint 5.3, accent 6.3, negative 6.0. Text on the accent is 7.3.
- **Light:** muted 7.0, faint 5.1, accent 5.5, positive 4.9, warning 4.7, negative 5.9. Text on the accent is 6.1.

All of these clear AA (4.5:1 for body text).

**Legacy bridge.** Unrefreshed screens hard-code dark-tuned Tailwind hues, such as `text-emerald-400` on `bg-emerald-950`. In light mode, `index.css` remaps those steps (the `200`–`400` text steps to deep `700` hues; the `700`–`950` fills to `50`–`300` tints) so the old screens stay readable. Delete the bridge once every screen uses the semantic tokens.

### Data-viz palette

Categorical colours are fixed in order, `viz-1` to `viz-6`: blue, orange, aqua, yellow, magenta, green. There are separate steps for each theme, from the dataviz reference palette.

Validated with the palette checker against our own panel surfaces:

- **Dark (`#15181e`):** all checks pass; worst adjacent CVD ΔE is 10.1.
- **Light (`#ffffff`):** all checks pass; worst adjacent CVD ΔE is 11.8. Four hues are below 3:1 contrast against white, so every chart carries a legend with the name, amount and share as text. Colour is never the only carrier.

Rules:

- **Single-series bars** (team, tool) use the accent.
- **"Unassigned"** uses `warning`.
- **"Not stated" and "unspecified"** use neutral `outline`.
- **Colour follows the row's position** in the backend's order, never its rank after filtering.
- **Status colours** (positive, negative, warning) are never used as series colours, and always come with an icon and a word.

### Type

| Token | Size / line height | Use |
|---|---|---|
| `text-display-lg` | 40 / 44 | Reserved |
| custom (`Metric size="lg"`) | 28–32 / 36–40, semibold, tabular | Hero figures |
| `text-headline-lg` | 24 / 32, semibold, −1.5% tracking | Page title |
| `text-headline-md` | 20 / 28 | Section title, stat values |
| `text-headline-sm` | 15 / 24, semibold | Panel title |
| `text-body-md` | 14 / 22 | Body |
| `text-body-sm` | 13 / 20 | Secondary text, table cells |
| `text-label-md` | 13 / 20, medium | Buttons, nav, field labels |
| `text-label-sm` | 12 / 16 | Captions, column headers |

Geist is used throughout, and Geist Mono only for identifiers (snapshot and run IDs, key fingerprints, schema versions). There are no uppercase labels. The `font-label-*` families moved from JetBrains Mono to Geist, which fixes the terminal look on every screen.

### Space, radius, elevation

- **Grid:** 4px base. Pages pad 16px on mobile and 32px on desktop, with a 1280px max width. Panels pad 20px, and gutters are 16px.
- **Radius:** 6px controls, 8px inputs and buttons, 12px panels.
- **Elevation:** one panel shadow (almost invisible) and one overlay shadow for menus and the palette. No blur, glow or glass.

## Components

These live in `src/components/ui/` (shared class strings in `styles.ts`).

| Component | Rule |
|---|---|
| `PageHeader` | Small eyebrow (section), title, one-line description, actions on the right. No breadcrumbs: the sidebar shows where you are. |
| `Panel` | The only container. A title and an optional description sit in the header. Never nest panels. |
| `Metric` | Label above a tabular value, an optional detail line, and an optional `Sparkline` on the right. Replaces stat boxes. |
| `Sparkline` | 96×28 SVG line and area in the accent colour, with a dot on the latest point. Has an `aria-label` and a native tooltip with min and max. |
| `Meter` | A share against a threshold: a track, a fill, and a tick labelled at the gate (for example the 20% unassigned gate). `role="meter"`. |
| `BarList` | Ranked rows: the name, the amount, the share of the total, and a thin bar scaled to the largest row. |
| `ShareBar` | One 100%-stacked bar with 2px gaps, plus a legend with a swatch, name, amount and share. For composition (vendor, model maker). |
| `StatusBadge` | An icon and a word in a soft tint. Tones: positive, negative, warning, neutral, accent. Never colour alone. |
| `EmptyState` | An icon in a circle, a one-line title, one sentence, and the next action. |
| `InlineAlert` | Tinted row with an icon. `role="alert"` for errors, `status` otherwise. |
| `Skeleton` / `LoadingRows` | Shimmer bars sized like the content. |
| Buttons (`btn.*`) | Primary (filled accent), secondary (panel with hairline), ghost, icon. 36px high; one primary per region. |

**Tables** are reserved for row-shaped evidence: files, seats and runs. Headers use `text-label-sm`, in sentence case. Numeric cells are right-aligned and tabular. On small screens, a table scrolls inside its panel, not the page.

## Shell

- **Sidebar (240px):** a brand mark, the organization card (name and role), then grouped navigation:
  - Overview
  - **Data sources:** Upload files, Anthropic (owners and admins)
  - **Verify:** Spend verification
  - **Analyze**
  - **Govern**
  - **Admin:** collapsed unless you are on one of its pages

  32px rows, Lucide line icons at 16px, sentence-case labels. Arrow keys move between items; Esc closes it on mobile. One model (`src/lib/navigation.ts`) feeds both the sidebar and the palette, so role guards are applied once. The guards are unchanged:
  - Viewers lose Gateway keys, Users and Organizations.
  - Only owners and admins see Import and Connect Anthropic.
- **Header (56px):** menu (mobile), a "Search or jump to… ⌘K" trigger, a theme toggle, and an initials avatar menu. The search field that held unused state is replaced by the palette. The third-party avatar photo is gone.
- **Command palette (⌘K / Ctrl K):** jump to any page the role can see, or run an action (switch theme, sign out). Typing filters the list, ↑/↓ move, Enter runs, Esc closes and focus returns to where it was. It uses `role="dialog"` with a combobox and listbox.

## Naming: no "pilot" in the product

"Pilot" is a sales stage, not something the customer does, and it makes verified numbers sound provisional. Customer-facing names describe the job instead:

| Old | New |
|---|---|
| Pilot (nav group) | Data sources, Verify |
| Pilot Import / Import files | Upload files |
| Connect Anthropic | Anthropic |
| Pilot Report | Spend verification |
| Build a snapshot / Run | Run verification |
| Pilot gate | Verification result |
| Conservation checks | Integrity checks |
| Unassigned share, 20% gate | Unattributed spend, 20% limit |
| Unit economics, marginal / fully loaded per unit | Cost per outcome: usage cost / all-in cost per outcome |
| By model maker | By model provider |

Screen ids (`pilot-import`, `pilot-report`), tables and functions keep their names.

## Guided setup

A four-step checklist takes a workspace from empty to its first verified period: **upload invoices → add seat inventory → add usage → verify spend**. Progress is derived from what is already loaded (`raw_manifest` rows by source kind, and whether a `report_snapshot` exists; see `src/lib/useSetupProgress.ts`).

- **Overview:** a full card for owners and admins until every step is done.
- **Data pages:** a compact bar with a "Next: …" button that goes to the page for the next step.
- **Upload files** preselects the first required source (invoices, then seats) that isn't loaded yet. The usage exports (Claude Team, ChatGPT) sit under "Usage exports, optional", because connecting Anthropic syncs Claude usage instead. The drop zone clears after a successful upload.
- **File preview:** choosing a CSV shows its first five rows (empty columns hidden) before anything is sent, so the customer can see what Peek is about to read. It is parsed in the browser; nothing new goes to the server.
- **Anthropic sync and Run verification** default to the loaded invoices' period, not the previous calendar month.
- **Business outcome:** a labelled step on Run verification ("What did AI help deliver?", "How many this period?"). There are no demo defaults, and "Cost per outcome" has a **Change** button that reopens it.
- **Cost per outcome shows its arithmetic:** each figure is written as cost ÷ outcomes = cost per outcome (usage charges, and seats + usage + tax), using the values already in the report's `unit_metric`. An "Outcome types" row marks support tickets resolved as Available and other outcomes (pull requests merged, documents processed, hours saved) as In progress.
- **Overview without proxy traffic:** the gateway telemetry block is replaced by one line, so a new customer doesn't see "Spend $0.00" next to reconciled spend.
- **Workspace switcher:** the organization card in the sidebar switches between workspaces.

## Verification screens

- **Spend verification:** the hero is the reconciliation.
  - **Invoice total, charges billed and the difference**, set out as an equation, with "Reconciled to the cent" or "Does not match invoices".
  - Next to it, **the pilot gate** (both criteria) and **the live conservation checks**, with counts.
  - Below the figures, **the unassigned share on a meter** against the 20% gate, with the headroom in points, and **coverage** (spend with usage data, identities matched).
  - **Breakdowns:** share bars by vendor and model maker; bar lists by team and tool.
  - Then **unit economics**, **idle seats**, and an **Evidence** panel with the snapshot, run and calculation IDs.
  - **Build a snapshot** is a disclosure; it opens by default when there is no report yet.
  - The difference and the shares within a breakdown are display arithmetic on the snapshot's own figures. Nothing is re-computed.
- **Upload files:** the sources are a step list, and each step shows **Loaded** when a file of that kind is in the manifest. A drop zone wraps the native file input. Results use badges, stats and inline alerts listing the errors by row and column.
- **Connect Anthropic:**
  - **Credential panel:** a segmented key type and a key field with a fingerprint-only note. Test connection and Sync sit apart.
  - **"What Peek needs" panel:** the requirements for each organization type, plus three assurances: never stored, read-only, and invoices remain the authority.
  - **Results:** capabilities are listed with a status badge each.
- **Overview:** it leads with **Reconciled AI spend** from the latest verification: the invoice total, the reconciled badge, unassigned against the gate, idle seats, cost per unit, and spend by vendor. This reads `report_snapshot`, which Spend verification already reads; nothing is computed. Gateway telemetry follows as one metric strip with sparklines (daily buckets), a segmented date range, and empty states.

## Accessibility

- AA contrast in both themes (see the contrast checks under [Colour](#colour)).
- A `:focus-visible` ring in the accent colour, 2px with a 2px offset, on every control.
- Keyboard: the nav takes Tab and ↑/↓; the palette takes ⌘K, ↑/↓, Enter and Esc; menus close on Esc and on an outside click; source pickers and segmented controls are `radiogroup`s.
- `prefers-reduced-motion` turns off transitions, spinners and the skeleton shimmer.
- Status is always an icon and a word. Charts have text equivalents (the legends show the values; meters and sparklines carry `aria-*`).

## Charts: no library

Every chart here is a sparkline, a meter, a bar list or a share bar: a few `div`s or one SVG path. Hand-rolled components ship 0 KB of new dependencies and follow the tokens in both themes. Reconsider a small library only when we need axes, time-series zoom or crosshair tooltips (for example on Spend analytics).

## Coverage

| Screen | State |
|---|---|
| Shell: sidebar, header, command palette, loading and error screens | Refreshed |
| Overview | Refreshed |
| Upload files | Refreshed |
| Anthropic | Refreshed |
| Spend verification | Refreshed |
| Gateway keys, Gateway reports | Refreshed |
| Login, Spend analytics, Governance, Users & roles, Organizations | **Old layout.** Inherits the new palette, type scale, flat panels and focus ring through the tokens, plus the light-mode legacy bridge. These still use uppercase labels, Material icons and per-page colours. |

Next candidates: Spend analytics (charts with axes), then Governance.

## Removed: simulated features

Removed on 2026-12-26. Each of these showed invented results as if they were real. Bring one back only when something real is behind it.

| Removed | What it did |
|---|---|
| Proxy playground | Invented tokens, cost and latency (at least $0.0025 a request) and saved them to `requests` and `budgets` as usage |
| Ask Peek | Fixed answers from the browser, sent through the same simulation and marked "Logged" |
| Provider wizard, provider switches, Connected models | Marked a provider connected without checking the key, and listed models and prices from a fixed table. Real connections are on the Anthropic page |
| Slack, Teams, Datadog, Jira, Snowflake, PagerDuty, the notification log and the bell | Took real secrets, waited a second and reported success. Nothing was sent |
| Token benefit | Savings were fixed percentages of a cost the user typed. "Deploy Policy Rule" only showed a message. Nothing fills `outcomes`. Real findings are on Savings |
| Cost forecast report, scheduled reports, the report progress bar | +8% a month, "$7,500" of savings, made-up history; schedules were kept in one browser and never ran |
| Settings, "US-East (Virginia)", subscription plans | Switches with no effect, a region nobody has chosen, and a plan stored only in the browser |

**Hidden for launch:** Spend analytics, Reports, Governance, Gateway keys and the Overview's gateway section. The switch is `GATEWAY_SCREENS_ENABLED` in `src/lib/features.ts`. The code and data are kept.

What stays is real: gateway keys, policies, budgets, spend analytics, and three reports on recorded gateway requests.

Known limits:

- The gateway (`v1-chat-completions`) refuses every Peek key, because Supabase checks for a login token first. The Gateway keys page says so. The gateway is left as it is: Phase 2 replaces it.
- The browser loads the newest 1,000 gateway requests, so gateway totals cover at most those.
- Rows the playground saved earlier are still in `requests` and `budgets`, and can't be told apart for certain from real ones.
- The model rule checks only the Marketing team using `gpt-4o`. The policy form says so.
