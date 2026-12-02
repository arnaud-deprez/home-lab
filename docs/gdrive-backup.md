# Google Drive backup to an external disk

A copy of one or more Google Drives (one per account) as **plain files** on a personal external disk, made by hand every few months, with
`scripts/gdrive-disk-backup.sh`. It is the sibling of [`disk-backup.md`](disk-backup.md) (same layout idea, same
safety rails), but simpler: Drive is read directly by rclone, so no SOPS, no age key, no Storage Box.

It protects against losing the Google account (suspension, lockout) and against deleting or overwriting files
without noticing. It is not a sync: the disk is a mirror, and what disappears from Drive moves to `archive/`.

## What lands on the disk

```
<disk>/google-drive-backup/<remote>/       one folder per rclone remote, i.e. per Google account
  files/              the Drive, as plain files (open them in Finder)
  archive/<date>/…    files removed or replaced since the previous run (last 8 runs)
  .backup-state/      date of the last run + SHA-256 manifest of every file
```

Each account is backed up on its own (own guard, manifest, archive and `MAX_DELETE`), so one broken token or a mass
deletion in one Drive never touches the other's copy.

Things to know about how Drive maps to files:

- **Google Docs, Sheets, Slides and Drawings** are not files on Drive. They are exported to the first format that fits
  in `DOC_FORMATS` (default `docx,xlsx,pptx,pdf`), so a Doc becomes `.docx`, a Sheet `.xlsx`, a Slide deck `.pptx`,
  a Drawing `.pdf`. Formatting is close but not identical, and comments and version history are not exported.
- **Shortcuts** are followed (the target is copied).
- **"Shared with me"** and other people's files are _not_ included, only "My Drive". Add a shortcut to a shared folder in My Drive if you want it copied.
- **The trash** is not copied. Google deletes it after 30 days.
- Files over Google's size or rate limits can fail with `userRateLimitExceeded` or `downloadQuotaExceeded`: rclone retries, and the next run picks up what is missing.

## Before the first run

1. `brew install rclone`, and format the disk APFS (Encrypted if it can be stolen: the files are **not** encrypted).
2. Create **one rclone remote per Google account**, once each, with a name that says whose it is (it is also the folder
   name on the disk). It opens a browser for the Google sign-in, so sign in with the right account each time (a
   private window helps; your wife can do the sign-in on your Mac, you never need her password):
   ```sh
   rclone config          # n) New remote, name: gdrive-arnaud, Storage: drive, scope: 2 (read only)
   rclone config          # n) New remote, name: gdrive-<partner>, same settings, other account
   ```
   Choose the **read-only** scope (`drive.readonly`): a backup must never be able to change the Drive. Press Enter on
   the client id and secret to use rclone's defaults, or create your own Google Cloud OAuth client (rclone's shared
   one is throttled more aggressively; see <https://rclone.org/drive/#making-your-own-client-id>). The token is kept
   in `~/.config/rclone/rclone.conf`.
3. Check each: `rclone lsd gdrive-arnaud:`. Both remotes live in `~/.config/rclone/rclone.conf`; to keep one in a separate
   file, create it with `RCLONE_CONFIG=~/other.conf rclone config` and set the same variable when running the script.

## Running it

Pass the disk itself (not the `google-drive-backup` folder), then the remote name. Run it once per account:

```sh
scripts/gdrive-disk-backup.sh /Volumes/Backup gdrive-arnaud            # the backup
scripts/gdrive-disk-backup.sh /Volumes/Backup gdrive-<partner>
DRY_RUN=1 scripts/gdrive-disk-backup.sh /Volumes/Backup gdrive-arnaud  # list what would change, write nothing
scripts/gdrive-disk-backup.sh /Volumes/Backup gdrive-arnaud --verify   # + compare every file with Drive's MD5 (slow)
scripts/gdrive-disk-backup.sh /Volumes/Backup gdrive-arnaud --status   # when did it last succeed?
```

Without a remote name it uses `gdrive`. `GDRIVE_PATH` and `DOC_FORMATS` apply to the run they are set on.

The first run downloads everything and can take hours (`caffeinate -s scripts/…`); later runs transfer only new or
changed files. Google-native documents have no size or checksum on Drive, so they are downloaded again on every run.

What it does, in order:

1. **Guard:** stops if the Drive looks empty or unreachable (for example an expired token), so a broken source can
   never wipe the disk.
2. **Bit-rot check:** compares every file on the disk with the SHA-256 manifest written by the previous run.
3. **`rclone sync`** into `files/`. Removed or replaced files are moved to `archive/<date>/` instead of deleted. A run
   stops if it would remove more than `MAX_DELETE` files (default 500): raise it on purpose, after checking why.
4. With `--verify`, `rclone check` compares each file with the MD5 Drive reports. Google-native documents have none and
   show up as "can't compare"; that is expected.
5. Prunes archive folders beyond the last `KEEP_RUNS` runs (default 8), writes the new manifest and the `last-run`
   date. A run that stopped earlier never updates `last-run`.

Settings (environment variables): `RCLONE_CONFIG`, `GDRIVE_PATH` (back up only one folder), `DOC_FORMATS`,
`KEEP_RUNS`, `MAX_DELETE`, `SKIP_DISK_CHECK=1` (skip step 2) and `HC_PING_URL` (a
[healthchecks.io](https://healthchecks.io) ping on success, period 120 days and grace 60 days, see
[`monitoring.md`](monitoring.md)).

## Schedule

Every **3 months** is a good target, **6 months** the limit. `--status <remote>` tells you how old the disk is. Back up both Drives
in the same session as the EuroNodes disk copy, so the disk is plugged in only once.

## Restoring

- **A file:** open `<remote>/files/…` in Finder, or `<remote>/archive/<date>/…` for something removed or replaced (use the run **after**
  the removal).
- **Everything, into a new Drive:** `rclone copy /Volumes/Backup/google-drive-backup/<remote>/files newgdrive: --progress`
  (this needs a remote with a **read-write** scope). Exported `.docx`/`.xlsx`/`.pptx` files become ordinary uploaded
  files; add `--drive-import-formats docx,xlsx,pptx` to convert them back into Google Docs, Sheets and Slides.

## The disk check fails

`files on the disk differ from the last run` means a file was changed, damaged or removed after the previous run, and the
output names it. A single file: delete it on the disk and rerun, the sync downloads it again. Several bad files in one
run means the disk is failing: copy everything off and replace it. If you edited files on the disk on purpose, rerun once
with `SKIP_DISK_CHECK=1`.

## Pitfalls

| Symptom                                          | Cause and fix                                                                                                                                                                          |
| ------------------------------------------------ | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `no rclone remote named '…'`                     | Run `rclone config` (above) or check the name with `rclone listremotes`                                                                                                                |
| `… is empty or unreachable (expired token?)`     | `rclone config reconnect <remote>:` (signed in as that account). An app in Google's "testing" mode loses its token after 7 days: publish your own OAuth client, or use the default one |
| `userRateLimitExceeded`, `downloadQuotaExceeded` | Google throttling. Wait and rerun; use your own OAuth client id to get your own quota                                                                                                  |
| `--max-delete` stops the sync                    | More files vanished from Drive than `MAX_DELETE` allows. Look at the Drive (and its trash) before raising it                                                                           |
| `Can't compare` in `--verify`                    | Google-native documents have no checksum: expected                                                                                                                                     |

## What has been tested

Nothing yet: the script has not been run, not even with `DRY_RUN=1`. Run `DRY_RUN=1` first, then a real run on a small
`GDRIVE_PATH`, and record the result here.
