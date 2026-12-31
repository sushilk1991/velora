# One window: fold Settings into the main shell

Date: 2026-11-20. Baseline `587688e` (0.32.2). Status: **shipped** in `4eee4b2`
(backlog item V-29). Related: [`../DESIGN.md`](../DESIGN.md),
[`../../PROGRESS.md`](../../PROGRESS.md).

## 1. What is wrong today

Velora has two shell windows that look almost identical and navigate
differently:

| | Main window | Settings window |
|---|---|---|
| Title | Velora | Settings |
| Size | 1180×760, min 960×620 | 780×640 (fixed minimum) |
| Sidebar | Home, History, Stats, Meetings, Dictionary, Modes + a Settings row + engine status | General, Dictation, Shortcuts, Models, Advanced (coloured tiles) |
| Shortcut | — | ⌘, |
| Frame autosave | `VeloraMain` | `VeloraSettings` |
| Controller | `MainWindowController` | `SettingsWindowController` |
| Chrome | `WindowShell` + glass sidebar | same `WindowShell` + glass sidebar |

The code is explicit about the split (`Sources/Velora/Settings/SettingsViews.swift`):

> Everything that is content rather than preference (History, Stats,
> Meetings, Dictionary, Modes) lives in the main window's `MainPane`;
> About is its own small window.

and (`MainWindowController.swift`):

> Settings is not a pane: it is its own ⌘, window (`SettingsTab`).

That was a defensible line when Settings was a System Settings clone and the
main window was a list of recordings. It is not defensible now:

1. **Two sidebars teach two navigation models.** The main window's sidebar
   is monochrome rows; Settings' is coloured tiles. The same gesture (click
   a row on the left) produces a different visual language one window over.
2. **⌘, opens something that looks like the app but is not the app.** The
   menu bar becomes Velora's, the sidebar is glass, the traffic lights are
   in the same place — so users reasonably expect the rest of the sidebar
   too, and it is not there.
3. **The engine status lives in the wrong window.** A user whose models are
   still downloading or whose engine failed is in Settings, and the one line
   that explains it ("Engine hasn't started. Quit and reopen Velora.") is in
   the other window, at the bottom of a sidebar they cannot see.
4. **Modal-adjacent confusion.** Settings opens *over* the app, activation
   hops between two `holdsActivation` holders (`MainWindowController` and
   `SettingsWindowController` each acquire/release the regular-app
   activation), and closing one leaves the other in a different state.
   Two controllers owning AppKit activation is a bug surface, not a design.
5. **Duplicated shell code.** `applyShellChrome`, `presentShell`,
   `ShellWindow`, `makeShellWindow`, `WindowShell`, `FloatingSidebar` all
   exist to serve both windows; every chrome fix has to be right twice.

The user-facing symptom, in one sentence: *the app has a Settings window
that pretends to be a second app.*

## 2. Target: one window, one sidebar, Settings as a pane with an inner rail

```
┌───────────────────────────────────────────────────────────────────────┐
│ ●●●                                                                   │
│ ┌──────────┐  Settings                              [Search]  [⌘,]    │
│ │ Home     │  ┌────────────────────────────────────────────────────┐  │
│ │ History  │  │ General │ Dictation │ Shortcuts │ Models │ Advanced│  │
│ │ Stats    │  └────────────────────────────────────────────────────┘  │
│ │ Meetings │   ┌──────────────────────────────────────────────────┐   │
│ │ Dictionary│  │ General                                          │   │
│ │ Modes    │   │ ┌──────────────────────────────────────────────┐ │   │
│ │          │   │ │ Appearance                              ▾    │ │   │
│ │ Settings │◀──│ │ Start at login                          [ ]   │ │   │
│ │          │   │ │ Microphone            MacBook Pro Microphone │ │   │
│ │          │   │ │ Engine                       ● Ready · 0.33.0│ │   │
│ │          │   │ └──────────────────────────────────────────────┘ │   │
│ │          │   └──────────────────────────────────────────────────┘   │
│ │ ● Ready  │                                                          │
│ │   0.33.0 │                                                          │
│ └──────────┘                                                          │
└───────────────────────────────────────────────────────────────────────┘
```

Shape decisions, in order of importance:

1. **Settings is `MainPane.settings`**, last in the sidebar, separated by a
   divider from the content panes, with the same monochrome row style. No
   gear tint, no coloured tiles at the top level — one visual language.
2. **The inner rail is horizontal**, not a second sidebar: five items,
   System Settings' own idiom when a pane has sub-sections (Keyboard, Mouse,
   Trackpad). Two vertical rails side by side is the thing that reads as
   "two apps"; a segmented strip reads as "a section of the app".
   Keep `SettingsTab` (the enum) exactly as it is — same cases, same order,
   same icons inside the strip. It stops being a window rail and becomes a
   section picker.
3. **⌘, selects the Settings pane** in the one window (opening the window if
   needed). It does not open a second one. Deep links that used to pick a
   `SettingsTab` now pick the pane *and* the tab.
4. **Engine status stays in the sidebar**, which now exists on every screen
   including Settings. That alone removes the "settings says nothing is
   wrong" class of confusion.
5. **About stays a small window.** It is a document-style panel, macOS
   convention, and it is not a preference. It also stops being reachable
   only from Settings: the app menu gets "About Velora" (it may already).
6. **The main window keeps its size.** 1180×760 is the shell for every pane
   now. Settings content is a `Form`, which stretches; the only work is
   checking that the grouped cards do not look absurd at 1180 pt wide.
   Mitigation: inside the Settings pane, cap the form's content width at
   720 pt and centre it, the way System Settings does on a wide display.

## 3. What moves where

| Today | After |
|---|---|
| `MainPane` = home, history, stats, meetings, dictionary, modes | adds `settings` |
| `SettingsTab` = general, dictation, shortcuts, models, advanced | unchanged (rendered as the inner rail) |
| `SettingsWindowController` | **deleted** |
| `SettingsWindowSelection` | becomes `SettingsPaneSelection` (same `@Published var tab`), owned by `MainWindowSelection` |
| `AppDelegate.settingsController` | **deleted**; `showSettings(selecting:)` → `showMain(selecting: .settings, tab: tab)` |
| `MainWindowActions.openSettings` | `openSettings(tab: SettingsTab? = nil)` |
| `MainWindowActions.openMeetingSettings` (`→ .advanced`) | `openSettings(tab: .advanced)` |
| Sidebar "Settings ⌘," row | becomes a normal `MainPane` row; the ⌘, hint stays as trailing text |
| `MainWindowController` frame autosave `VeloraMain` | unchanged |
| Settings frame autosave `VeloraSettings` | removed |
| `SnapshotRenderer` `settings-<tab>.png` from a 780×640 shell | `settings-<tab>.png` from the main shell, Settings pane selected, tab selected |
| `docs/DESIGN.md` "Mac app → settings" references | updated to the one-shell description |

## 4. Migration, step by step

Each step compiles and passes `make test` on its own. Ship as one PR; the
steps exist so a failure is localised.

1. **Selection plumbing.** Add `case settings` to `MainPane` (last, with a
   divider flag). Add `@Published var settingsTab: SettingsTab?` and
   `var currentSettingsTab: SettingsTab` to `MainWindowSelection`. Add
   `requestSettings(_ tab: SettingsTab?)`. Extend `moved(_:)` so ↑/↓ from
   `modes` lands on `settings` and the ends stop as they do now.
2. **Render the pane.** Add `SettingsPane` view: `PaneHeader("Settings")`,
   the inner rail, then the existing `GeneralSettingsView` /
   `DictationSettingsView` / `ShortcutsSettingsView` / `ModelSettingsView` /
   `AdvancedSettingsView` — unchanged, including `openSetupAssistant`.
   Cap content width at 720 pt.
3. **Fold the controller.** Delete `SettingsWindowController.swift`; move
   `SettingsRootView`'s body into `SettingsPane`; keep
   `model.flushMeetingNotesPrompt()` on window close by calling it from
   `MainWindowController.windowWillClose` (it currently lives in the
   Settings controller). Delete the `SettingsWindowSelection` class or rename
   it to `SettingsPaneSelection` — whichever produces the smaller diff.
4. **Rewire actions.** `MainWindowActions`: `openSettings: (SettingsTab?) -> Void`.
   `AppDelegate.showSettings(selecting:)` becomes
   `showMain(selecting: .settings, tab: tab)`. Update the three call sites
   (`StatusItemController.openSettings`, `HomeView` cards,
   `openMeetingSettings`). `StatusItemController` keeps the ⌘, item.
5. **Keyboard.** Keep ⌘1–⌘6 for the content panes; ⌘, selects Settings
   (and, from inside Settings, focuses the inner rail). Inside Settings,
   ⌘1–⌘5 must **not** be remapped — that would silently change pane
   shortcuts depending on where you are. Tab/←/→ move the rail.
6. **Snapshots and selftest.** Update `SnapshotRenderer` (the Settings shell
   at `Sources/Velora/Selftest/SnapshotRenderer.swift:396` and the two
   `MainWindowActions` literals at :366 and :567), `WindowSnapshot.swift:299`,
   and `Selftest.swift:15379` (`MainSidebar(selection:supervisor:openSettings:)`).
   Keep the output file names `settings-general.png` … so the docs and the
   review scripts keep working; only the frame changes.
7. **Docs.** Update `docs/DESIGN.md` (shell description), `docs/TESTING.md`
   if it references the Settings window, and add one line to
   `docs/ARCHITECTURE.md` if it mentions the two windows.

## 5. What could go wrong, and the answer

| Risk | Answer |
|---|---|
| **Unsaved mode edits when leaving Modes.** Modes already guards navigation through `openModes.requestLeave`. | Settings is reached through the same `selection.request(...)`, so the guard still runs. Add a selftest: edit a mode, click Settings, expect the save prompt. |
| **Deep link lands on a pane that no longer exists.** | `MainWindowController.show(selecting:)` only calls `request`; the compile error at every call site is the migration list. Grep for `showSettings` and `SettingsTab` and there are exactly the sites above. |
| **Form cards look stretched at 1180 pt.** | 720 pt content cap, centred; snapshot at 1180×760 and at 960×620 (the minimum). |
| **Two activation holders become one.** | That is the point. `SettingsWindowController.holdsActivation` disappears; `presentShell` is the only path. Verify: open Settings from the menubar with the main window closed, then close it — Velora returns to accessory, no dock icon left behind. |
| **A user who lives in ⌘, now loses their window position.** | The main window keeps `VeloraMain`; ⌘, brings the main window forward on the Settings pane. This is Mac-standard (System Settings behaves the same in apps that embed preferences). |
| **Snapshot diffs land as one giant golden change.** | Render before/after for all five tabs and eyeball them once; the content is unchanged, so the diff is layout only. |

## 6. Tests to add (in `Selftest.swift`, `--selftest`)

1. `⌘, from Home selects .settings` — selection state assertion.
2. `openSettings(tab: .advanced)` selects `.settings` **and** `.advanced`
   (the meeting-settings deep link).
3. Sidebar ↑/↓ from `modes` reaches `settings`; ↓ at `settings` stops.
4. `request(.settings)` while Modes holds unsaved edits prompts (or is
   refused) exactly as `request(.history)` does today.
5. `windowWillClose` flushes pending meeting-note prompt edits (moved
   responsibility — this is the one behaviour that changes hands).
6. Snapshot: five tabs render at both 1180×760 and 960×620 with no clipped
   header, no horizontal scroll.

## 7. Out of scope for this change

- Reordering or renaming the content panes.
- The HUD, the meeting window, the About window.
- Any settings *content* change (that is the backlog's V-17/V-22 work; the
  pane gains rows, the shell does not move again).
- Onboarding: it is a separate window today and stays one; onboarding is a
  first-run flow, not a place you navigate back to.

## 8. Why this is worth doing before the rest of the backlog

The backlog adds rows and controls to Settings: microphone ladder and
exclusion (V-17), a playback policy (V-22), an onboarding mic page (V-30).
Doing that in a second window means designing each of those twice — once in
the narrow 780 pt Settings window, once in the 1180 pt main shell — and it
means the engine status, the thing that explains half of the failures, is
never next to the control that caused them. The shell change is a day of
mechanical work that makes the next ten items cheaper.
