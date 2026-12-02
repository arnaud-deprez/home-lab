#!/usr/bin/env bash
# Copy a Google Drive to an external disk as plain files. Meant to be run by hand every few months.
# What it does and how to restore: docs/gdrive-backup.md
# Everything is written to <disk>/google-drive-backup/<remote>, so the disk can hold other files too.
# One rclone remote per Google account: run the script once per remote.
#
#   scripts/gdrive-disk-backup.sh /Volumes/Backup gdrive-arnaud            # back up that account
#   scripts/gdrive-disk-backup.sh /Volumes/Backup gdrive-arnaud --verify   # also compare every file with Drive's MD5 (slow)
#   scripts/gdrive-disk-backup.sh /Volumes/Backup gdrive-arnaud --status   # age of the last run, nothing else
#   DRY_RUN=1 scripts/gdrive-disk-backup.sh /Volumes/Backup gdrive-arnaud  # show what would change
#
# The remote name is optional (default "gdrive"); the flag can come before or after it.
# Needs: rclone, and an rclone remote per Google Drive (see docs/gdrive-backup.md).
# RCLONE_CONFIG=<file> points rclone at another config file if the remotes are not in the default one.
# No secret is read or written by this script: the OAuth token stays in rclone's own config.
set -euo pipefail

DISK=${1:?usage: $0 /Volumes/<disk> [remote] [--verify|--status]}
shift
MODE=
REMOTE=gdrive                        # name of the rclone remote (without the colon)
for arg in "$@"; do
  case $arg in
    --verify|--status) MODE=$arg ;;
    -*) echo "ERROR: unknown option $arg" >&2; exit 1 ;;
    *) REMOTE=${arg%:} ;;
  esac
done
SUBDIR=${GDRIVE_PATH:-}              # optional: back up only this folder of the Drive
KEEP_RUNS=${KEEP_RUNS:-8}            # runs kept in the archive of removed or replaced files
MAX_DELETE=${MAX_DELETE:-500}        # stop if one run would remove more files than this (raise it on purpose)
DOC_FORMATS=${DOC_FORMATS:-docx,xlsx,pptx,pdf}   # Google Docs/Sheets/Slides/Drawings are exported to the first format that fits

SRC="$REMOTE:$SUBDIR"
DEST=${DISK%/}/google-drive-backup/$REMOTE   # the only folder the script writes to on the disk
STAMP=$(date +%F)
FILES=$DEST/files
STATE=$DEST/.backup-state
# Drive throttles chatty clients (userRateLimitExceeded): stay modest and let rclone's pacer retry.
RC_FLAGS=(--transfers 4 --checkers 8 --tpslimit 8 --drive-export-formats "$DOC_FORMATS" --stats 30s --stats-one-line --log-level NOTICE)
[ -n "${DRY_RUN:-}" ] && RC_FLAGS+=(--dry-run)
# macOS litters the disk (exFAT/NTFS) with AppleDouble files (._name) and .DS_Store that exist only on the disk.
DISK_JUNK=(--exclude '._*' --exclude .DS_Store)

die() { echo "ERROR: $*" >&2; exit 1; }
step() { printf '\n==> %s\n' "$*"; }

[ -d "$DISK" ] || die "$DISK does not exist: is the disk plugged in?"

if [ "$MODE" = "--status" ]; then
  if [ -f "$STATE/last-run" ]; then
    last=$(cat "$STATE/last-run")
    days=$(( ( $(date +%s) - $(date -j -f %Y-%m-%d "$last" +%s) ) / 86400 ))
    echo "last successful run: $last ($days days ago)"
  else
    echo "no run recorded on $DEST"
  fi
  exit 0
fi

command -v rclone >/dev/null || die "rclone not found (brew install rclone)"
[ -w "$DISK" ] || die "$DISK is not writable"
rclone listremotes | grep -qx "$REMOTE:" || die "no rclone remote named '$REMOTE': see docs/gdrive-backup.md 'Before the first run'"
mkdir -p "$FILES" "$STATE"

# ---- 1. Guard: an empty or unreachable Drive must never turn into "delete everything on the disk" --------
step "Checking that $SRC is reachable and not empty"
rclone lsf "$SRC" --max-depth 1 | head -n 1 | grep -q . || die "$SRC is empty or unreachable (expired token?): not touching the disk"

# ---- 2. Bit-rot check against the manifest of the previous run ------------------------------------------
if [ -z "${SKIP_DISK_CHECK:-}" ] && [ -f "$STATE/files.sha256" ]; then
  step "Checking the files already on the disk against the last manifest (bit rot)"
  rclone checksum sha256 "$STATE/files.sha256" "$FILES" "${DISK_JUNK[@]}" --log-level NOTICE \
    || die "files on the disk differ from the last run: see docs/gdrive-backup.md 'The disk check fails'"
fi

# ---- 3. Sync --------------------------------------------------------------------------------------------
step "Syncing $SRC (removed or replaced files go to archive/$STAMP)"
rclone sync "$SRC" "$FILES" "${RC_FLAGS[@]}" "${DISK_JUNK[@]}" \
  --backup-dir "$DEST/archive/$STAMP" --max-delete "$MAX_DELETE"

if [ "$MODE" = "--verify" ]; then
  step "Comparing every file with the MD5 reported by Drive (slow)"
  # Google-native documents have no checksum: rclone reports them as 'can't compare', which is expected.
  rclone check "$SRC" "$FILES" "${DISK_JUNK[@]}" --one-way --drive-export-formats "$DOC_FORMATS" --log-level NOTICE
fi

# ---- 4. Bookkeeping -------------------------------------------------------------------------------------
if [ -z "${DRY_RUN:-}" ]; then
  step "Pruning old archive folders (keeping the last $KEEP_RUNS runs) and writing the manifest"
  if [ -d "$DEST/archive" ]; then
    ls -1d "$DEST"/archive/????-??-?? 2>/dev/null | sort -r | tail -n +"$((KEEP_RUNS + 1))" | while IFS= read -r old; do rm -rf "$old"; done
  fi
  rclone hashsum sha256 "$FILES" "${DISK_JUNK[@]}" > "$STATE/files.sha256.new"
  mv "$STATE/files.sha256.new" "$STATE/files.sha256"
  echo "$STAMP" > "$STATE/last-run"
  [ -n "${HC_PING_URL:-}" ] && curl -fsS -m 10 --retry 3 "$HC_PING_URL" >/dev/null || true
fi

step "Done: $(du -sh "$DEST" 2>/dev/null | cut -f1) on $DEST"
