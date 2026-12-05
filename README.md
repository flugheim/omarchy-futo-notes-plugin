# Futo Notes for Omarchy

An Omarchy bar plugin that reads your **end-to-end encrypted** [FUTO Notes](https://notes.futo.tech/)
from a self-hosted sync server and shows them in a panel.

Click the 󰠮 icon in the bar to open the notes panel. The first time you open it,
enter your sync server URL and sync password; the plugin stores the password in
your system keyring and decrypts the notes locally.

## How it works

FUTO Notes encrypts every note with a 256-bit vault key, and stores only
ciphertext on the server. Quickshell (the shell Omarchy is built on) has no HTTP
or crypto API, so the heavy lifting lives in a small Python helper:

```
Panel.qml  ──runs──▶  futo-notes-sync.py  ──HTTPS──▶  your sync server
   ▲                        │
   └──── decrypted JSON ◀───┘   (PBKDF2 + AES-256-GCM, in Python)
```

- `futo-notes-sync.py` — logs in, unwraps the vault key, downloads and decrypts
  every note, and prints JSON. It also reads/writes the password in the keyring
  and caches the session token.
- `futo-notes-paste.py` — reads clipboard text for the editor with a 64 KiB cap
  and a two-second deadline.
- `Panel.qml` — the panel UI: setup form, notes list, note detail, editor.
- `NoteContent.qml` — renders note text and checklists, shared by the detail
  view and the editor preview.
- `BarWidget.qml` — the bar icon and note counter.
- `NoteRow.qml` — one row in the notes list.

The crypto follows the official
[FUTO Notes encryption spec](https://notes.futo.tech/docs/encryption/):
PBKDF2-HMAC-SHA256 (100,000 iterations) to derive a password key, AES-256-GCM to
unwrap the vault key, then AES-256-GCM to decrypt each blob, whose plaintext is
a frame of `[version][path length][path][content]`.

## Requirements

- A self-hosted FUTO Notes sync server (see the
  [self-hosting docs](https://notes.futo.tech/docs/self-hosting/)).
- FUTO Notes set up on at least one device, with the vault created and notes
  synced. A vault with no key yet cannot be read.
- `python3` with the `cryptography` package:
  ```bash
  sudo pacman -S python-cryptography
  ```
- `secret-tool` (libsecret) for the keyring:
  ```bash
  sudo pacman -S libsecret
  ```
- `wl-paste` (from `wl-clipboard`) for size- and time-limited editor pasting.

## Install

```bash
omarchy plugin add https://github.com/flugheim/omarchy-futo-notes-plugin.git --enable
```

Or from a local checkout:

```bash
omarchy plugin add /path/to/omarchy-futo-notes-plugin --enable
```

Then make sure the widget is in your bar (`~/.config/omarchy/shell.json`) and
restart the shell:

```bash
omarchy-restart-shell
```

## Use

1. Click the 󰠮 icon in the bar.
2. Enter your **sync server URL** (e.g. `https://notes.example.com`) and your
   **sync password**. Use the 󰖟 (test connection) button to check them first.
3. Click **Connect & sync** (󰓦). The password is saved to the keyring and your
   notes appear.
4. Click any note to read it.

Actions are icon buttons in the panel header, in the note detail view and in the
editor. Hover an icon to see what it does:

| Icon | Action |
| --- | --- |
| 󰑐 | Refresh — re-sync from the server |
| 󰐕 | New note |
| 󰒓 | Settings (󰅖 closes them) |
| 󰁍 | Back to the notes list |
| 󰏫 | Edit the open note |
| 󰆴 | Delete the open note |
| 󰄬 | Save the note |
| 󰅖 | Cancel editing |
| 󰓦 | Connect & sync |
| 󰖟 | Test connection |
| 󰍃 | Log out — clears the saved password and settings |
| ☐ | Insert a checklist item (`- [ ]`) |
| • | Insert a bullet list |
| 1. | Insert a numbered list |
| # | Insert a heading |
| B / I | Bold / italic |
| ☰ / ✎ | Preview the formatting / go back to editing |

Bar interactions:

- **Left click** — open/close the panel
- **Middle click** — re-sync
- **Right click** — open/close the panel

## Writing notes

The editor writes Markdown, so notes stay readable in FUTO Notes and in any
other editor.

- **Checklists** — click ☐ (or type `- [ ]`) to start a task. Pressing Enter
  continues the list, and Enter on an empty task ends it.
- **Lists and headings** — the toolbar inserts `- `, `1. ` and `## ` at the
  start of the line. Clicking the same button again removes the prefix.
- **Bold and italic** — select text and press **B** or **I**.
- **Preview** — ☰ renders the note the way the detail view shows it, including
  working checkboxes. ✎ returns to the source.
- **Ctrl+S** saves, **Esc** leaves the editor.
- **Size limits** — a note larger than the render bound (2,000 lines,
  256 KiB, 4 KiB per line) is only partially loaded into the editor, and
  saving it is disabled until the note is smaller.

In the note detail view, click a checkbox to toggle it; the change is saved
automatically after a short pause.

## Security notes

- The password is stored in the system keyring via `secret-tool`, never in a
  plain file. The server URL and cached note count live in
  `~/.local/state/omarchy/settings/futo-notes.json`.
- The session token (not the password) is cached in
  `~/.local/state/omarchy/settings/futo-notes-session.json` with mode `0600`,
  so toggling checkboxes does not sign in again on every save.
- The sync server URL must use `https://`. Plain `http://` is refused except on
  loopback (`localhost`, `127.0.0.1`, `::1`), because the sync password also
  unlocks the vault. Requests ignore the environment's HTTP proxy, so the
  password is never sent to a proxy.
- Redirects are followed only within the same origin, and response bodies are
  capped, so a server cannot redirect the session token elsewhere or exhaust
  memory.
- The vault-key KDF iteration count from the server is capped, and the panel
  stops a sync helper that runs longer than 30 seconds.
- Logging out invalidates any in-flight or queued work and bumps a persisted
  generation under an interprocess lock, so late replies are discarded and an
  in-flight login cannot publish a session token afterwards. A session file
  that survives a failed deletion is still rejected, because its stored
  generation no longer matches. Logout waits for the helper to confirm both
  the keyring and the session are cleared and surfaces a failure instead of
  pretending to log out. The session lock is waited on for at most 10 seconds,
  after which logout reports a retryable failure. The connection test never
  persists a session.
- Note text is rendered as plain text, never as markup, so a synced note cannot
  load remote images or otherwise act as rich content.
- Decryption happens locally. The server only ever sees ciphertext.
- As the FUTO Notes docs explain, the sync password is also the login password,
  so whoever runs the server can read requests to it. Self-host it somewhere you
  trust.

## Troubleshooting

| Message | Meaning |
| --- | --- |
| `Cannot reach server` | Wrong URL, or the server is down/unreachable. |
| `That URL does not look like a Futo Notes server` | The `/` endpoint did not return `{"name":"futo-notes",…}`. |
| `Wrong sync password` | The vault key could not be decrypted — check the password. |
| `This vault has no key yet` | Connect the FUTO Notes app on a device first so it creates the vault key. |
| `No password saved` | Open settings and enter the password. |
| `HTTP 429` | The server rate limited sign-ins. The plugin caches the session; if it persists, wait a minute and retry. |
| `version conflict` | The note changed on another device. Hit refresh; the edit was not applied. |

If the helper reports a missing package, install `python-cryptography`.

## Development

Validate a checkout before installing:

```bash
omarchy plugin validate ./omarchy-futo-notes-plugin
```

After editing, copy the files into `~/.config/omarchy/plugins/flugheim.futo-notes/` and
run `omarchy-restart-shell`, then check the log:

```bash
journalctl --user -n 100 --no-pager | grep futo-notes
```

The sync helper can be tested on its own; it reads one JSON line on stdin:

```bash
echo '{"serverUrl":"https://notes.example.com","password":"…"}' | \
  python3 futo-notes-sync.py
```

## License

MIT.
