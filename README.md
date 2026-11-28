# transporter-tui (Phase 1)

Rust TUI client for cloud-solution remote storage browsing.

## What Phase 1 Includes

- First-run setup prompts for API URL, email, and password.
- Local SQLite database creation at:
  - `~/.config/transporter-tui/transporter.db`
- Session persistence with access + refresh tokens.
- Remote browse view for folders and files in the default bucket (read-only).

## What Phase 2 Adds

- Local filesystem picker mode from within TUI (`u` key).
- Multi-select local files/folders with `Space`.
- Recursive folder expansion for upload candidates.
- Upload queue persistence in local SQLite (`upload_queue` table).
- Actual upload execution via backend presign + complete flow.

## Run

```bash
cd transporter-tui
cargo run
```

## CLI Login and Session Renewal

Log in without opening the TUI (useful for scripts and cron jobs):

```bash
TRANSPORTER_PASSWORD=secret transporter-tui --login --email=you@example.com
```

If an access token expires during an upload, the client refreshes it and retries
the request automatically. If the refresh token itself has expired, set
`TRANSPORTER_PASSWORD` (or pass `--password=...`) so CLI uploads can log in again
automatically instead of failing every backup:

```bash
TRANSPORTER_PASSWORD=secret transporter-tui -r --src=/path/to/src --dest=/path/to/dest
```

The backend now slides the refresh-token expiry forward on every successful
refresh, so regularly run backups keep their session alive.

## Build Script

Use the helper script when building from another machine:

```bash
cd transporter-tui
./scripts/build.sh
```

Optional flags:

- `--debug`: build debug binary
- `--test`: run tests after build
- `--target <triple>`: cross-compile target (for example `x86_64-unknown-linux-gnu`)

## Controls

- `q`: quit
- `up/down` or `k/j`: move selection
- `Enter`: open folder
- `Backspace`: go up one folder
- `u`: open local picker for upload into current remote folder

Local picker mode:

- `Space`: toggle select for current file/folder
- `Enter`: open folder if nothing selected, otherwise open upload confirmation dialog
- `Backspace`: go to parent local directory
- `Esc`: cancel picker and return to remote browser

Upload confirmation:

- `y`: start upload
- `n` or `Esc`: cancel and return to picker

Quit confirmation:

- Press `q` to open quit confirmation.
- Press `y` to exit, `n` or `Esc` to continue using the app.

Upload progress:

- A live progress bar is shown in the status area while uploads run.
- After upload completion, the current remote folder is refreshed automatically.
- When uploading a selected local folder, the same folder structure is recreated in the remote destination first.

Large-file strategy:

- Files >= 128 MB automatically use multipart upload.
- Smaller files use the existing single presigned upload flow.

## Notes

- This phase is read-only for remote browsing.
- Upload queue and multipart transfers are planned for Phase 2.
