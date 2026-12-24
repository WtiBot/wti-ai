# WTI Pair Location

Start or stop this local pairing bridge from Theia's command palette. While
pairing is on, the extension publishes at most once a second to a private
folder shared with Sys. The status bar shows **Pairing on**; click it to stop.
There is no network listener in the extension and no source text, clipboard
contents, or unsaved buffer is exported. A dirty flag is sent so Sys knows
that the saved text may no longer match.

The owner supplies `WTI_PAIR_DIR` (an owner-only absolute directory shared
with the local reader) and `WTI_PAIR_ROOT` (one exact filesystem workspace).
Relative file names, a 1-based cursor, 1-based UTF-16 selection coordinates,
a session ID, and a freshness timestamp appear in `current.json`.
Do not consume old snapshots after roughly three seconds without updates.
Stop removes the current snapshot. Do not share the exchange folder with
untrusted programs or expose this Theia instance beyond loopback.

To point back, Sys writes a single owner-only `reveal.json` atomically with
`version: 1`, the current `session`, a fresh unique `id`, an `expiresAt`
timestamp no more than 15 seconds away, a workspace-relative `file`, and
`anchor` and `active` points of the form `{line, column}`. When pairing
is enabled, the extension can open the file as a preview and highlight the
range. It never edits a document, runs commands from a request, or follows
symlinks outside the workspace. The current record contains the result ID.

Build with the package's TypeScript compiler. The test exercises the real
extension code against an in-process editor API double, including stop,
an expired session, and a path refusal; actual Theia UI behavior is verified
separately against the installed extension.

The Bash helper queues a reverse pointer and refuses stale sessions:

```bash
bash reveal.sh /path/to/private-exchange path/to/File.java 42 1 42 14
```

The extension defaults to off. A dedicated, loopback-only pairing launcher
may set `WTI_PAIR_AUTOSTART=1`. Opening that workspace will then begin
sharing immediately, with the same visible status and stop control.

## Local launch

On the MSI (or another Linux host with rootless Podman), build the plugin
using the pinned package dependencies and Node 24. Then run
`bash run-theia.sh` with these environment variables:

- `WTI_THEIA_IMAGE`: an existing local WTI Theia image.
- `WTI_PAIR_CHECKOUT`: the trusted existing Git checkout to display.
- `WTI_PAIR_SESSION_PARENT`: an existing private (0700) session folder on the same computer.
- `WTI_PAIR_PORT`: optional, defaults to 1772; only loopback is published.
- `WTI_PAIR_JDK21`: optional path to a local JDK 21; mounted read-only for the Java language server, separate from project build settings.
- `WTI_PAIR_MODE`: optional; defaults to `ro`. Set `rw` only when you want to edit the mounted checkout.

Open the local URL and trust only the intended workspace when prompted.
The launcher prints the private exchange and the container stop command.
The workspace can be read-only for the first test; opening and selecting
files does not require write access. No home directories or credentials
are mounted by this helper. Click **Pairing on** to stop sharing without
stopping Theia. Each launch makes a new exchange so stale requests cannot
leak into a later pairing session.
