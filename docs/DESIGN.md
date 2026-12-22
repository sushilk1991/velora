# Velora design guidelines

How Velora looks, moves, and speaks across the Mac app, the iPhone
companion, and the website. Read this before adding a screen, a HUD state,
a settings card, or a page. Tokens named here exist in code; if you need a
value that is not here, add the token first, then use it.

```
                 brand mark  ──►  app icon, favicon, OG image, header
                     │
   ┌─────────────────┼─────────────────┐
   ▼                 ▼                 ▼
 Mac app           iPhone            Website
 HUDStyle.swift    (alpha)           styles.css :root
 SettingsDesign.swift                script.js / scene.js
```

## 1. The brand mark

A serif italic **V** with an apricot full stop, on a sky plate (deep sky at
the top-left running to sky at the bottom-right, with a soft lighter-sky
bloom low-left). The V is the wordmark's own letter (Instrument Serif); the
full stop is the point of the product: the sentence is finished, and it was
finished here.

- Source of truth: `scripts/make-icon.py`. It regenerates every asset from
  one vector description. Never hand-edit a PNG; edit the script and re-run:

  ```sh
  uv run --script scripts/make-icon.py
  ```

  Outputs: `Resources/AppIcon.icns`, `Resources/branding/AppIcon-1024.png`,
  `Resources/branding/velora-mark.svg`, the iOS `AppIcon-1024.png`,
  `site/assets/velora-mark.svg`, `site/assets/app-icon.png` (must stay
  under 50 000 bytes, the site test enforces it) and `site/assets/og.png`.
- The macOS icon sits on Apple's 824 px squircle inside a 1024 canvas;
  the iOS icon is full-bleed. The site uses the SVG mark everywhere it can
  and the PNG only for `apple-touch-icon`.
- The menubar item stays the SF Symbol `waveform` as a template image; the
  mark never appears in the menubar.
- Do not add taglines, gradients, or extra glyphs to the mark. It has to
  read at 16 px.

### Palette

Brand v2 (2026-09): warm ink and paper surfaces, one sky accent, apricot
reserved for the headline's full stop and "learned" moments.

| Token | Hex | Where |
|---|---|---|
| Plate origin | `#0b5ea0` `VeloraBrand.skyPlate` | icon gradient start (top-left) |
| Sky-deep | `#0f74c5` `VeloraBrand.skyDeep` | icon gradient middle; the accent on light surfaces |
| Sky | `#4dacf6` `VeloraBrand.sky` | icon gradient end; the accent on dark surfaces |
| Sky link | `#71bfff` `VeloraBrand.skyLink` | links on dark surfaces |
| Apricot | `#e78a45` `VeloraBrand.apricot` | the full stop; warm accent on dark, site `--accent-2` |
| Apricot-deep | `#c06325` `VeloraBrand.apricotDeep` | warm accent on light |
| Ink window / opaque plate | `#161311` / `#201d1b` | `VeloraPanel.canvas` / `.card` in dark |
| Paper window / opaque plate | `#f4f1ed` / `#ffffff` | `VeloraPanel.canvas` / `.card` in light |

Dynamic pairs pick the right side per appearance: `VeloraBrand.accent`
(sky / sky-deep), `VeloraBrand.warm` (apricot / apricot-deep),
`VeloraBrand.link`. Surfaces above the window are translucent (§3); the
selected row and quiet pills are white 11 % / ink 7.5 % (`.selection`);
card edges and dividers use `.hairline` (white 7 % / ink 6 %, 35 % under
Increase Contrast). Secondary text is `.ink2`, hints and placeholders `.ink3`. A
selected or active surface takes `.accentSoft` (sky 14 % / sky-deep 10 %)
with accent text; `.warmSoft` with `.warmInk` marks a kind or a caution tag. A primary button is sky with ink text on dark, sky-deep with
white text on light (`VeloraPanel.onAccent`). The HUD keeps its warm-dark
smoked fill; only its accent hue changed. Apricot is never a status
colour. The app takes system semantic colours for everything that is not
brand: `VeloraStatus.success`, `.warning`, `.danger` map to the system
green/orange/red and are the only status colours.

## 2. Type

- **Display (site):** Instrument Serif, regular and italic, self-hosted in
  `site/assets/*.woff2`. Used for headlines, the hero demo text and the
  wordmark. The italic is the "voice" — it carries the second, emotional
  line of a headline (`It reads like you wrote it.`).
- **Display (app):** the system serif (New York) via `design: .serif`,
  regular weight, 30 pt (34 pt hero), through `SerifHeadline`. It draws the
  closing full stop in `VeloraBrand.warm`; pass the sentence without it. The
  app never bundles a webfont.
- **Body:** the system sans everywhere (SF on Apple platforms). Never load a
  second webfont.
- **Mono:** system monospace for shortcuts, timers, ledgers, and anything
  measured (`0 B audio`).
- App text sizes: 26 pt serif for pane titles (`PaneTitle`, tracking −0.3),
  11 pt semibold capitals for card headers
  (`CardHeaderLabel`, tracking 0.6, `.ink3`), 13 pt medium for row labels,
  12 pt `.ink2` for sub-captions, `.caption` for helper text, 20 pt serif
  with monospaced digits for stat values.
  Do not introduce a new size without a token in `SettingsDesign.swift`.

## 3. Spacing, radius, elevation

App (`HUDStyle.swift`, `SettingsDesign.swift`):

| Token | Value |
|---|---|
| `VeloraSpacing.xs / s / m / l / xl` | 4 / 8 / 12 / 16 / 20 pt |
| `VeloraSpacing.section` | 24 pt between the cards of a pane (20 pt in the Stats and Modes grids) |
| `VeloraSpacing.cardInset` | 18 pt: a card's text edge on both sides |
| `VeloraSpacing.rowInset / rowMinHeight` | 11 / 50 pt: a card row (`.groupRowInsets()`) |
| `WindowShellMetrics.detailTop / Leading / Trailing` | 20 / 24 / 36 pt around a pane |
| `WindowShellMetrics.headerGap / scrollFoot` | 20 pt under a pane header, 36 pt under the last card |
| `VeloraRadius.control / tile / row / card` | 6 / 8 / 10 / 16 pt |
| `VeloraRadius.sidebar / capsule / window` | 18 / 14 / 18 pt (window is cosmetic; AppKit owns the corners) |
| `HUDGeometry.height` | 56 pt pill |
| Card | `.veloraCard()`: a glass fill lit from the top (white 7.5 → 4.5 % on dark, 90 → 72 % on light), a hairline, a `GlassRim`; on light a contact shadow (ink 5 %, radius 1, y 0.5) under an ambient one (ink 5 %, radius 14, y 6) |
| Opaque plate | `VeloraPanel.card`, only where a surface floats over other content (a chart callout) |
| Icon tile | flat tile colour, lit from the top (white 20 % fading out by mid-height, black 10 % at the foot), a 0.5 pt rim bright at the top, a hairline shadow under the white symbol (`IconTile`) |
| Card header | `CardHeaderBar`: 18 pt above, 6 pt below, no rule under it |
| Divider | `GroupDivider`: 1 pt hairline, inset to the card's text edge |
| Well | `VeloraPanel.raised` fill (white 6 % / ink 4.5 %), 0.5 pt hairline (`.veloraWell()`): fields, editors, segmented tracks, chips, sample boxes |
| Key | `VeloraPanel.key` (white 16 % / white): what stands proud of a well, a selected segment or a keycap |
| Sidebar | `SidebarSurface`, inset 10 pt, rows 36 pt, 4 pt apart |
| Window ground | `WindowBackdrop`: material, `VeloraPanel.canvasTint`, then `WindowGlow` at 38 % (100 % in Onboarding, About and Update) |

Site (`styles.css :root`): `--r-xs … --r-xl` (0.5 → 2.25 rem), shadows
`--shadow-sm/md/lg/accent`, shell 76 rem, gutter `clamp(1.25rem, 4.5vw, 3rem)`.

Rules:

- **Concentric corners.** A nested surface's radius = outer radius − padding.
  A 16 pt card with an editor 6 pt inside it gives the editor 10 pt.
- **Glass is three layers** (`VeloraGlass.swift`): a live material, a
  calibrated tint, a specular rim.

  ```
  rim ────── bright along the top edge, gone by the middle
  tint ───── canvasTint 86 / 84 %, sidebar 76 / 72 %, HUD smoke 76 → 90 %
  material ─ NSVisualEffectView behind the window; Liquid Glass on macOS 26
  ```

  Only surfaces that float take a material: the window, the sidebar, the
  HUD, popovers. Cards scroll, so they are drawn glass, never a material.
- **The tint carries the contrast.** Taking the material as pure black or
  pure white, which it never is, body text still clears 9:1 on the canvas,
  6:1 in the sidebar and 6:1 on the HUD. Thinning a tint means redoing that
  sum. Reduce Transparency swaps the material and canvas tint for the solid
  `VeloraPanel.canvas`.
- A window with a `WindowBackdrop` must be clear and non-opaque, which
  `MainWindowController.applyShellChrome` sets.
- A window parked off-display has nothing behind it, so a material draws a
  flat grey in `--window-snapshot` (never blank) and the tint, glow and rim
  show the look. `--snapshot` draws no material at all.
- **No box in a box.** A card's rows are plain; a well is for something you
  type in or pick from. An editor that is the whole card shows its well only
  while focused. No dashed outlines on an add control: a quiet fill.
- **Panes scroll to the window's edge.** Use `PaneScroll`: overlay scroller,
  a 16 pt fade under the header, the pane's margins inside the scroll view.
- Feature bands on the site are always the deep sky `--feature`, in both
  themes. They do not flip with the theme.

## 4. Motion

App (`VeloraMotion`, in `HUDStyle.swift`):

| Token | Use |
|---|---|
| `quick` (150 ms ease-out) | hover, toggles, chips |
| `standard` (250 ms ease-out) | HUD state changes |
| `spring` (0.28 / 0.82) | HUD pill resize, confirmations, chips in and out |
| `springSlow` (0.36 / 0.84) | window-level transitions, Stats range switch |
| `modeSwitch` (0.30 / 0.84) | the HUD pill following a new app or mode |
| `glide` (0.32 / 0.86) | a selection pill sliding to its new row or segment |
| `press` (0.22 / 0.7) | a control sinking under the pointer and springing back |
| `pressScale` / `pressScaleLarge` | 0.97 for capsules and chips, 0.985 for rows and cards |

Wrap every non-hover animation in `VeloraMotion.unlessReduced(_:_:)` with
`accessibilityReduceMotion`: the state still changes, it just doesn't move.

The app's interaction vocabulary, each built once and reused:

- **One pill, sliding.** A list or segmented control draws its selection
  as a single matched-geometry pill that glides to the new row
  (`SidebarRowFrame(pillSpace:)`, the Modes rail, `VeloraSegmented`, the
  HUD mode strip). The main sidebar and Modes rail glide only in the key
  window, where a click, ⌘1–⌘5 or an arrow moved them.
- **Press.** `.buttonStyle(.capsule)` and `.primaryCapsule` lift a step on
  hover and sink to `pressScale` on press. A row or card that draws its own
  hover and selection takes `.buttonStyle(.pressable)`: no chrome, just the
  1.5 % sink.
- **Confirm in place.** A button that copies says so on itself:
  `VeloraConfirmLabel` turns `Copy` into a green `✓ Copied` and back. A
  saved mode shows `ModeSavedMark` (the check pops, the word rises).
- **Numbers roll.** A value that changes with a range (`StatTile`, the
  History strip) uses `.contentTransition(.numericText())`; charts animate
  their marks to the new series.
- **Hover reads a mark.** Stats' words chart and hour heatmap light the
  mark under the pointer and show a `StatsCallout` (what it is over its
  value) instead of a tooltip.

Site (`--ease`, `--ease-soft`, `--ease-both`):

- Reveals rise 1.4 rem, un-blur from 6 px, 780 ms, staggered 90 ms per
  `--reveal-order`. The observer fires at the first visible pixel so a fast
  scroll never lands on a blank card.
- Headlines marked `data-split` reveal word by word (46 ms per word) from a
  clipped line box. The mechanism is in `script.js`; do not hand-wrap words.
- Ambient loops (marquee, voice bars, record pulse) run only while on
  screen; the WebGL field stops when off screen or in a hidden tab.
- The hero field swells while the demo "listens" via the `velora:voice`
  event. Any new demo that represents speech should dispatch the same event.
- **Reduced motion is a contract.** `@media (prefers-reduced-motion: reduce)`
  collapses every transition and animation to 0.01 ms and the JS checks
  `reducedMotion()` before scripting anything. Never add `transition: all`.
- No motion for its own sake: an animation must show a state change (typing
  landing, a correction applied, a bar counting up) or it is removed.

## 5. Copy voice

Velora is *plain but not blunt, confident but not salesy*. The reader is a
person who types for a living and does not trust "AI" claims.

- Lead with the outcome in the reader's words (the Bar Test: could you say it
  to a friend?). "Say the messy version. It types the clean one."
- One idea per sentence. Cut "seamlessly", "powerful", "leverage", "AI-powered",
  emoji, exclamation marks in body copy, and borrowed slang ("no cap", "vibes").
- Humour is recognition, not slang: the joke is how people actually speak
  ("wait, no, Thursday"), one per section, never at the reader's expense.
  Humour is off in permissions, errors, the 404 page, security and privacy
  claims, accessibility strings, the iPhone alpha warning, fine print,
  comparison cells and prices.
- Privacy sentences are literal. Wherever "never" or "nothing" sits near the
  network, the same surface names the three network paths: the model downloads
  (first run, and first use of speaker separation), optional GitHub update
  checks and installs, iCloud dictionary sync whenever iCloud Drive is signed
  in. Sync has no switch in the app; do not call it optional or off by default.
- State the boundary next to the promise. Every feature page ends with
  "The fine print". A claim that cannot be traced to code does not ship.
- British "-ise" spelling on the site (recognised, capitalised); the app
  follows macOS conventions (Title Case for buttons and menu items).

### Casing and punctuation

| Element | Style | Example |
|---|---|---|
| Buttons, menu items, tabs | Title Case | `Download for Mac`, `Open History` |
| Pane action buttons that read as a phrase | Sentence case | `Start meeting notes…`, `Open data folder`, `Add example` |
| Pane titles, row labels | Sentence case | `Personal dictionary` |
| Card headers, header tags | Written in sentence case, drawn in capitals | `WRITING BACKEND`, `BUILT-IN` |
| Row badges (mode, source, state) | Title Case, never capitals | `Email`, `Slack Huddle`, `Recommended` |
| Labels, toggles | Sentence case, no period | `Pause music while dictating` |
| Helper / subtitle text | Sentence, ends with a period | `Fix spelling and grammar in selected text, no microphone needed.` |
| Menu items that open a window or ask | trailing `…` (U+2026) | `Transcribe File…` |
| Shortcuts | glyph notation, no plus signs; a lone modifier names its side | `⌃⇧S`, `⌥⇧E`, `Right ⌥` |
| Dashes | none in UI copy, model names or descriptions; use a full stop, colon or comma | `Downloading Velora 1.2.3 (42%)` |
| Numbers with units | space before every unit | `1.6 GB`, `0.9 s`, `2.3 s` |

### Canonical names

Use exactly these, capitalised as shown, everywhere: **Dictation**,
**Stream Typing**, **Voice Edit**, **Proofread**, **Action Mode**,
**Meetings** (the pane; its output is "meeting notes"), **Dictionary**,
**History**, **Stats**, **Modes**, **Models**. "Safe Voice Edit" is retired.

Destructive verbs: **Delete** (a record), **Remove** (from a list),
**Forget** (a learned term). Never "Clear" for data.

Privacy line, verbatim: **Your voice never leaves this Mac.** Scope it to
audio and transcripts; iCloud dictionary sync (whenever iCloud Drive is
signed in) means "everything" would be false.

## 6. The HUD

The pill by the cursor is the product's face. Rules:

- One state at a time: standby, listening, polishing, inserted, error,
  meeting. Each has a fixed geometry in `HUDGeometry`; text never reflows the
  pill mid-state.
- Listening shows the dot, the waveform, a status word and a monospaced
  timer. Inserted collapses to a circle with a check. Error is 320 pt with a
  single retry chip.
- The Proofread diff is the one taller state: 420 pt wide, a status line over
  one to three lines of changes (88 pt at most), sized once on entry. Deleted
  words are struck through in red, inserted words green, each on a tint of
  its own colour (`HUDDiffPalette`); long unchanged stretches shrink to `…`.
- The pill and the mode strip are the same smoked glass (`HUDGlass`, thinner
  at the top where light pools) with the same two-stroke bevel
  (`HUDGlassRim`). A key drawn on them is a `hudKeycap`.
- The HUD never takes focus and never appears over a secure input field.
- Copy in the HUD is ≤ 4 words, present tense: `Listening`, `Transcribing`,
  `Pasted at your cursor`, `Proofread text on clipboard`. Two phrases join
  with a full stop, never a dash: `Couldn't transcribe. Try again`.
- Right-click menu, in this order: the dictation toggle, Microphone, Recent
  Transcriptions (only when history has entries), Open Velora, Hide Pill.
  Quit lives in the menubar menu only.
- Settings → General has one "Show pill" picker: Always, While dictating,
  Never (`PillVisibility`, stored in `hud.visible` + `hud.alwaysVisible`).

## 7. Settings

- The main window's sidebar is a `FloatingSidebar` of `SidebarRow`s, each a
  22 pt flat-colour `IconTile` (`VeloraTileColor`), a title and a ghost
  `Kbd` shortcut hint (text only, no box). Modes take a tile colour too (`VeloraTileColor.mode(named:)`).
  Rows run Modes ⌘1,
  History ⌘2, Stats ⌘3, Dictionary ⌘4, Meetings ⌘5, then Settings ⌘, at the
  foot.
- The selected sidebar row is always the neutral `sidebarSelection` pill
  with a semibold label, never an accent fill; an unselected row under the
  pointer takes `sidebarHover`. Keyboard focus adds one thing: a 1.5 pt
  accent ring at 65 % on the selected pill (`SidebarRowChrome`). Typing
  fields use the same ring (`veloraFocusRing`), since plain fields draw none.
- A menu or popover opened from the main window goes through
  `ShellTriggers.swift`: `HeaderMenu` (the `···` button, `ActionMenuItem`
  entries), `CapsuleOptionMenu`, or `.veloraPopover`. Each puts a real
  `NSView` under the pointer that opens an `NSMenu` or `NSPopover` on mouse
  down. Do not use SwiftUI `Menu` or `.popover` in this window.
- Stats is its own pane: range `VeloraSegmented` and Share in the header, a
  serif headline, four tiles, then chart `GroupCard`s and the share card.
  The share card (`IntelligenceShareCard`) carries totals only, never
  dictated words or app names. History keeps a one-line strip linking to it.
- Both windows carry an empty unified `NSToolbar` (`applyShellChrome`), so
  the traffic lights sit inside the floating sidebar's rounded corner. The
  pane title has its own line 12 pt lower (`WindowShellMetrics.detailTop`);
  header controls stay inside the 52 pt title band, which the selftest
  checks.
- Every pane opens with a `PaneHeader` (26 pt serif title, trailing
  controls), then `GroupCard`s in a `PaneScroll`. The Modes rail's title
  shares the other panes' left edge, so switching panes never shifts it.
- One card style. `GroupCard` is a `.veloraCard()`. Its header sits inside
  the card in small capitals (with an optional trailing link or caption),
  then `GroupRow`s (13 pt medium label, 12 pt sub-caption, trailing control,
  50 pt minimum) separated by `GroupDivider`s, and an optional
  `SettingsFooter` below. Free-form content under a header takes
  `.cardBodyInsets()`.
- A choice among two to four options is a `VeloraSegmented` (a well,
  one `key` pill with a hairline rim that slides to the selection, a
  hover wash on the others), not a native segmented picker. A badge on
  a list row is a `VeloraBadge`, tinted with its mode's colour or neutral;
  `VeloraTag` (small capitals) is for a header only.
- Buttons outside Forms use `.buttonStyle(.capsule)` (glass, 28 pt) or
  `.primaryCapsule` (accent fill lit by a top sheen, a faint accent glow).
  One primary per pane. Both answer hover and press (§4).
- A permission's status is a `PermissionPill`: the glyph in the status
  colour, the word in its text shade (`VeloraStatus.successText`,
  `.warningText`, `.dangerText`), a hairline rim of the colour.
- A pane's one sentence of welcome or celebration is a `SerifHeadline`.
  Onboarding uses the same `WindowBackdrop`, `SerifHeadline` step titles
  and `.primaryCapsule` buttons.
- One SF Symbol per concept, fixed (sidebar symbols in `SettingsTab.symbol`,
  feature cards in the Shortcuts pane, menu items in
  `StatusItemController.swift`):

  | Concept | Symbol |
  |---|---|
  | Menubar item | `waveform` (template) |
  | General | `gearshape.fill` |
  | Advanced | `gearshape.2.fill` |
  | Dictation | `mic.fill` |
  | Stream Typing | `text.cursor` |
  | Voice Edit | `wand.and.stars` |
  | Proofread | `text.badge.checkmark` |
  | Action Mode | `sparkles` |
  | Meetings | `person.2.wave.2.fill` |
  | Dictionary | `character.book.closed.fill` |
  | Models | `cpu.fill` |
  | Modes | `slider.horizontal.3` |
  | Terminal mode | `terminal` |
  | Learned word (Dictionary) | `pencil.line` |
  | Auto-learned word (Dictionary) | `text.magnifyingglass` |
  | History | `clock.arrow.circlepath` |
  | Stats | `chart.bar.xaxis` |
  | Shortcuts | `keyboard.fill` |
  | About | `info.circle.fill` |

  If a concept already has a symbol, reuse it; a new symbol needs a row here.
- Shortcuts render through `KeycapsLabel`, never as plain text.
- Metrics use `StatTile` (12 pt secondary label over a serif tabular
  value, an optional caption and a sparkline or day strip, on the
  `GroupCard` fill; `emphasis: .accent` for the one number that matters).
  No ad hoc `HStack(Text, Spacer, Text)`.
- A card that can be turned off dims to 50 % and disables its rows; it does
  not hide them.

## 8. The website

- Static, self-hosted, no analytics. `scripts/test-site.py` is the contract:
  run `make test-site` after any change; it fails on remote scripts, a
  second `h1`, a missing section id, a stale honesty string, or a favicon
  over budget.
- Every page has the same header and footer and links to the brand SVG.
  `og:image` is always `https://sushilk1991.github.io/velora/assets/og.png`.
- Light and dark palettes are defined twice on purpose (`prefers-color-scheme`
  and `[data-theme]`) and must stay identical. The test compares them.
- New feature ⇒ four edits: a bento tile or index row on `index.html`, a
  page in `features/`, a link in the previous/next chain, and a line in
  the comparison table if a competitor differs.
- The "New" badge lives on at most one feature at a time, the most recent
  one.

## 9. Checklist for a UI change

1. Uses existing tokens (`VeloraSpacing`, `VeloraRadius`, `VeloraMotion`,
   site `--*` variables). No literal `8`, `12`, `0.25s`.
2. Copy follows §5: casing, canonical names, ellipsis, shortcut glyphs.
3. Symbol is the one from §7's table.
4. Works in light and dark, and in `prefers-reduced-motion`.
5. Screenshot both themes (`.build/debug/Velora --window-snapshot <dir> --all`
   for the app's real windows; the local server for the site) and look at them before claiming done.
6. `make test` is green; for site changes `make test-site` specifically.
7. Icon or brand change ⇒ re-run `scripts/make-icon.py` and commit every
   output together.
