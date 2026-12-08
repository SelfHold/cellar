# Cellar — Design Specification

How Cellar applies the SelfHold desktop design manifest (`DESIGN_MANIFEST_DESKTOP.md` in the
SelfHold workspace). The manifest holds the rules shared by every app; this file holds the
decisions that are Cellar's own. If a fact would change when copied into another app, it belongs
here, not in the manifest.

## Shell

Cellar is the **workspace** layout of the manifest (§ 4.2), not a page app:

- Header: the logo, then the explorer's actions (New server, New direct connection, Reload) and
  Settings as header icon buttons, then (desktops) a divider and the window buttons. There is no
  sign-in, so there are no nav links and no identity anchors. Phones get the same header at
  56 px. The explorer's own title row holds only its title.
- Explorer (server / database tree) on the left, a splitter, then the tab area.
- Explorer width: 200–700 px, saved as `explorerWidth` in the app settings when a drag ends.
- A 24 px status bar instead of the footer: core state (with **Retry** on failure), Shard sync
  state (opens settings), `Cellar <version>`.
- Below 768 px the explorer is the page and every tab opens as its own pushed page.

## Tabs: document tabs

Cellar uses the manifest's **document tabs** (§ 7.1). Decided: this is the right kind for Cellar,
and it differs from Postern's session tabs on purpose.

**Why.** A Cellar tab is a document: a table's data, an object's structure and DDL, a SQL
console. Users open many of them, often a dozen against one database, and switch by name. What
matters is the title, the kind and which one is active; there is no per-tab connection state to
show (the connection belongs to the server in the explorer and the status bar). The IDE-style
strip is the densest form that keeps many titles readable, and the active tab joins the content
below it.

Spec (`presentation/workspace/workspace_view.dart`, `_TabChip`):

| Property | Value |
|---|---|
| Strip | 34 px, `surface`, 1 px bottom `border`, scrolls horizontally |
| Tab | padding 12 left / 4 right, 1 px `border` on the right, square corners |
| Active | `bg` fill, 2 px `accent` line on top, icon `accent`, title `jb(12, 600)` in `text` |
| Idle | transparent, icon and title `muted`, `jb(12)`; hover: `text` at 0.03 |
| Icon | 14 px, by kind: table, console, object |
| Title | at most 220 px, ellipsis; the full name in a tooltip |
| Close | `HmIconButton(dense: true)` in a 22 px slot, shown on hover and on the active tab |
| Middle click | closes the tab |
| Content | every open tab stays alive in an `IndexedStack`: a console keeps its session, text and results |

Don't:

- Use pill / session tabs here, or put a status dot on a tab.
- Rebuild a tab's content when switching tabs.

## Local widgets

Cellar-only widgets, built from the shared tokens:

| Widget | Where | Note |
|---|---|---|
| Result grid | `presentation/grid/result_grid.dart` | Data grid of the manifest § 7.2: resizable columns (6 px handle, 40–1600 px, double click fits), cell context menu. Selection: ranges of cells (Shift / Ctrl click, drag, Shift+arrows, row numbers, Ctrl+A) tinted `accent` 0.14, the active cell framed in `accent`. Ctrl+C copies the selection as TSV; the menu also copies it (one cell: its whole row) as JSON, SQL INSERT or, with a key, SQL UPDATE (`grid/grid_export.dart`); Ctrl+V pastes one value into every selected cell or a TSV block from the top-left one; typing over a cell starts editing it |
| SQL editor | `presentation/workspace/sql_editor.dart`, `sql_highlight.dart` | Ctrl+Enter runs; the console splits editor and results with a horizontal splitter (`resizeRow`) |
| Change panel | `presentation/admin/change_panel.dart` | Pending DDL / data changes before they are applied |
