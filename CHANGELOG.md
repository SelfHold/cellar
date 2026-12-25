# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).
Before 1.0.0 the on-disk format and the gRPC API between the app and the core may change
between minor versions.

## [Unreleased]

## [0.5.1] - 2026-12-25

### Fixed

- Tables: the actions column is as wide as the row with the most buttons, so a row with more
  than four no longer has its last buttons cut off.

## [0.5.0] - 2026-12-22

### Added

- **Local databases are easier to reach**: New server offers a direct connection when the
  address is this computer (localhost, 127.x, ::1), the empty explorer has a Direct connection
  button next to Add server, and a new direct connection starts with host `localhost`.

### Changed

- **Direct connections stay on this device**: a connection set to "this device (direct)" is
  kept in `device.json` and no longer synced through Shard. Existing ones move there when the
  app starts; another device still on 0.4 loses its synced copy at the next sync.
- **Header buttons in fixed groups**: New server, New direct connection and Reload, then
  Settings, then the window buttons, with a separator between the groups.

## [0.4.0] - 2026-12-08

### Added

- **macOS app.** `make build-mac` builds `Cellar.app` (Apple silicon and Intel) with the core
  inside; `make package-mac` makes a disk image.
- **Select many cells in the data grid.** Shift+click or Shift+arrows select a block, Ctrl+click
  adds cells in any row or column, a mouse drag selects a block, a click on a row number selects
  the row, Ctrl+A selects all. Ctrl+C and "Copy selection" copy them as tab-separated text; Set
  NULL and Delete rows act on the whole selection.
- **Copy as JSON, SQL INSERT and SQL UPDATE.** The grid's context menu copies the selected cells
  (or the whole row when one cell is selected) as a JSON array, as INSERT statements, or, in a
  table with a primary key, as UPDATE statements that find each row by its key. Numbers,
  booleans, NULL and json keep their types; query results use `table_name` in INSERT.
- **Paste and type into cells without a double click.** Ctrl+V puts one copied value into every
  selected cell, or a tab-separated block (from a spreadsheet or another grid) in from the
  top-left selected cell. Typing over a selected cell starts editing it.

### Changed

- **Explorer buttons moved to the header.** New server, New direct connection, Reload and
  Settings sit in the app header, as in the other SelfHold apps, also on phones.
- **Small controls match the other SelfHold apps.** Long badge text ends with "…"; segmented
  controls keep their labels on one line on narrow phones.

### Fixed

- **Less CPU while idle.** The green status dot no longer pulses: it made the app redraw the
  whole window on every frame for as long as it was on screen, which cost about half a CPU core
  and made the app sluggish. Only the red error dot still pulses.
- **Window content in a quarter of the window** after closing or opening the laptop lid while
  the app was minimized. The window now gets its right size when it is restored.
- **WHERE filter: quotes and brackets.** Typing a quote or bracket in a table's filter adds the
  closing one, as in the console; with a word selected it wraps the word instead of replacing it.
- **Desktop window frame.** The window has the same black 8 px bezel as Shard, Parley and
  Postern.
- **Android: the app starts.** It stopped at "MissingPluginException (No implementation found
  for method start on channel dev.selfhold.cellar/core)": the APK held no core. It now starts the
  core inside the app and syncs through Shard when Shard is installed.

## [0.3.1] - 2026-12-02

### Fixed

- **Linux: the window after a monitor change.** When the monitor configuration changed
  (a monitor plugged in or out, the lid closed, another resolution or scale), the window
  became huge and cut off (X11) or drew into a quarter of itself (Wayland). The window now
  follows the new scale; it may blink once while it does.

## [0.3.0] - 2026-12-02

### Added

- **Database names in completion**: after `CREATE`, `ALTER`, `DROP`, `GRANT`, `REVOKE`,
  `COMMENT ON` or `REINDEX` `DATABASE` (and after `TEMPLATE` in `CREATE DATABASE`) the
  console suggests the connection's databases, also names with a hyphen typed without
  quotes. The options of `CREATE DATABASE` are suggested too.
- More **statements** are suggested at the start of a statement, among them
  `CREATE DATABASE`, `ALTER DATABASE` and `DROP DATABASE`. After `DELETE` the console also
  suggests `DROP` for tables, schemas, views and other objects `DELETE` does not remove.

### Fixed

- **Shared servers of other protocols**: Shard's shared server list may now hold RDP desktops
  (Postern's). Cellar leaves them out and never changes them, instead of showing them as SSH
  servers.

## [0.2.0] - 2026-11-30

### Added

- **Completion in query consoles**: keywords, query templates, schemas, tables, views,
  columns (with their types), table aliases and CTEs, functions, types, and `JOIN`
  conditions from foreign keys. Suggestions appear while typing; Ctrl+Space asks for them.
  The database's catalog is read once and cached; it is read again after DDL. A slow or
  unreachable database never blocks typing: keywords are still suggested.
- **Typing as in VS Code** in consoles: quotes and brackets wrap the selection and close
  themselves, Backspace removes an empty pair, Enter keeps the indentation (and opens an
  indented line between brackets), Tab and Shift+Tab indent or outdent the selected lines,
  Ctrl+/ comments lines out and in.

### Fixed

- **Result grid headers**: a column's type no longer gets cut off below its name.

## [0.1.0] - 2026-11-27

### Added

- First version. A small database manager in the spirit of DataGrip, PostgreSQL first, with
  databases reached **over SSH**. Formerly called DB Manager.
- **Servers over SSH**: password, private key or ssh-agent authentication, jump servers,
  keepalive, one SSH connection per server shared by everything that uses it, nested
  folders. Host keys are confirmed on first connect; a changed key is refused until you
  replace it.
- **Discovery**: one read-only script on the server finds listening PostgreSQL sockets,
  clusters, processes and docker containers, and every candidate port is checked through
  the SSH connection. Passwords never leave the server.
- **Connections** through a server or directly from this device: SSL mode, read-only
  sessions, colour tag, a filter for the databases to show, connection test.
- **Explorer**: servers, connections, databases, schemas and their objects (tables, views,
  materialized views, foreign tables, sequences, routines, enums, domains, composite and
  range types), table columns, keys, checks, indexes and triggers, and the server's users
  and roles. System schemas and built-in roles are hidden unless turned on.
- **Create, modify, drop** from the context menu: users and roles, databases, schemas and
  tables, and dropping any schema object. Every dialog shows the SQL before it runs or
  opens it in a console; a new password is hashed on this device.
- **Dumps and restores** with `pg_dump`, `psql` and `pg_restore`, run on this device
  through the SSH connection or on the server itself, with progress and the tools' log.
- **Table viewer and editor**: paging, sorting, a `WHERE` filter, inline editing,
  inserting and deleting rows, submitted in one transaction that rolls back unless every
  change hits exactly one row. **Structure and DDL** of a table or other object.
- **Query consoles**: one pinned session per console, run the statement at the cursor or
  all statements, cancel, transaction state, notices, error positions, SQL highlighting.
- **Optional sync through Shard**: servers and connections on all your devices, servers
  shared with Postern, and SSH keys from Shard's password safe.
- Local files sealed under a key in the OS keychain. English and Russian UI; a phone
  layout below 768 px of width. Linux packages (deb, rpm, Arch).

[Unreleased]: https://github.com/SelfHold/cellar/compare/v0.5.1...HEAD
[0.5.1]: https://github.com/SelfHold/cellar/compare/v0.5.0...v0.5.1
[0.5.0]: https://github.com/SelfHold/cellar/compare/v0.4.0...v0.5.0
[0.4.0]: https://github.com/SelfHold/cellar/compare/v0.3.1...v0.4.0
[0.3.1]: https://github.com/SelfHold/cellar/compare/v0.3.0...v0.3.1
[0.3.0]: https://github.com/SelfHold/cellar/compare/v0.2.0...v0.3.0
[0.2.0]: https://github.com/SelfHold/cellar/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/SelfHold/cellar/releases/tag/v0.1.0
