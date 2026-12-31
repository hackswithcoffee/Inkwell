#!/bin/bash
# Watches the Google Drive "Craig" folder for new recording zips, copies any
# new ones into ./recordings/, and runs the transcription pipeline for each.
# Invoked by the com.inkwell.craigwatcher launchd agent — see README.md in this
# same directory for install/uninstall instructions.
set -uo pipefail

# launchd gives jobs a bare PATH (/usr/bin:/bin:/usr/sbin:/sbin), so Homebrew
# tools the pipeline shells out to (ffmpeg) are not found without this.
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

PROJECT_DIR="/Users/dk/Workbench/Inkwell"
CRAIG_DIR="/Users/dk/Library/CloudStorage/GoogleDrive-drkaristai@gmail.com/My Drive/Craig"
RECORDINGS_DIR="$PROJECT_DIR/recordings"
STATE_FILE="$PROJECT_DIR/.craig_watcher_state"
FAILURES_FILE="$PROJECT_DIR/.craig_watcher_failures"
MAX_ATTEMPTS=3
LOG_FILE="$PROJECT_DIR/craig_watcher.log"
LOCK_DIR="$PROJECT_DIR/.craig_watcher.lock"

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" >> "$LOG_FILE"
}

copy_from_drive() {
    "$PROJECT_DIR/.venv/bin/python" - "$1" "$2" <<'PY'
import ctypes, os, shutil, sys
src, dst = sys.argv[1], sys.argv[2]
# IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES=3, IOPOL_SCOPE_PROCESS=0, ON=2
ctypes.CDLL(None, use_errno=True).setiopolicy_np(3, 0, 2)
part = dst + ".part"
with open(src, "rb") as s, open(part, "wb") as d:
    shutil.copyfileobj(s, d, 8 * 1024 * 1024)
if os.path.getsize(part) != os.path.getsize(src) or os.path.getsize(part) == 0:
    sys.exit("size mismatch after copy")
os.replace(part, dst)
PY
}

# macOS has no `flock`; mkdir is atomic on the local filesystem so it works
# as a portable lock. Clear a stale lock (crashed prior run) after 6 hours.
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
    lock_age=$(( $(date +%s) - $(stat -f%m "$LOCK_DIR" 2>/dev/null || echo 0) ))
    if [ "$lock_age" -gt 21600 ]; then
        log "Stale lock (>6h old) — clearing and retrying"
        rmdir "$LOCK_DIR" 2>/dev/null
        mkdir "$LOCK_DIR" 2>/dev/null || exit 0
    else
        exit 0   # another run is already in progress
    fi
fi
trap 'rmdir "$LOCK_DIR" 2>/dev/null' EXIT

if [ ! -d "$CRAIG_DIR" ]; then
    log "ERROR: Craig folder not found at $CRAIG_DIR (Drive not mounted?)"
    exit 1
fi

# macOS privacy protection (TCC) lets a launchd job see that the folder exists
# but refuses to list it, and an unlistable folder globs exactly like an empty
# one. Fail loudly instead, or new recordings are silently never picked up.
if ! ls "$CRAIG_DIR" >/dev/null 2>&1; then
    log "ERROR: cannot read $CRAIG_DIR (Operation not permitted). Grant /bin/bash Full Disk Access in System Settings > Privacy & Security."
    exit 1
fi

cd "$PROJECT_DIR" || exit 1
touch "$STATE_FILE" "$FAILURES_FILE"

shopt -s nullglob
for src in "$CRAIG_DIR"/*.zip; do
    name=$(basename "$src")

    if grep -qxF "$name" "$STATE_FILE"; then
        continue
    fi

    size1=$(stat -f%z "$src" 2>/dev/null) || { log "Skipping $name: cannot stat"; continue; }
    sleep 15
    size2=$(stat -f%z "$src" 2>/dev/null) || { log "Skipping $name: cannot stat"; continue; }

    if [ "$size1" != "$size2" ] || [ "$size1" -eq 0 ]; then
        log "Skipping $name for now: still syncing/uploading (size $size1 -> $size2 bytes)"
        continue
    fi

    # The pipeline exits immediately when Ollama is down. That is not the
    # recording's fault, so wait for Ollama instead of burning one of the
    # MAX_ATTEMPTS retries on it.
    ollama_host=$(sed -n 's/^OLLAMA_HOST=//p' "$PROJECT_DIR/.env" 2>/dev/null | tail -1)
    ollama_host=${ollama_host:-http://localhost:11434}
    if ! curl -s -o /dev/null --max-time 5 "$ollama_host/api/tags"; then
        log "Holding $name: Ollama not reachable at $ollama_host (not counted as an attempt)."
        continue
    fi

    log "New recording detected: $name ($size2 bytes). Copying to recordings/."
    # launchd jobs run with "materialize dataless files" switched off, so a
    # plain cp/cat of a cloud-only Drive placeholder fails with EDEADLK
    # ("Resource deadlock avoided") and leaves a zero-byte file behind. Turn
    # the policy on for the copying process so the read triggers the download,
    # and copy via a .part file so a failed copy never looks like a recording.
    if ! copy_from_drive "$src" "$RECORDINGS_DIR/$name"; then
        rm -f "$RECORDINGS_DIR/$name.part"
        log "ERROR: failed to copy $name"
        continue
    fi

    # How many times has this recording already failed?
    prior=$(awk -F'\t' -v n="$name" '$1==n {print $2}' "$FAILURES_FILE" | tail -1)
    prior=${prior:-0}

    log "Kicking off scribe_pipeline.py for $name (attempt $((prior + 1)) of $MAX_ATTEMPTS)"
    "$PROJECT_DIR/.venv/bin/python" -u "$PROJECT_DIR/scribe_pipeline.py" >> "$LOG_FILE" 2>&1
    status=$?

    # Mark as done only on success, so a run killed partway (OOM, reboot, a
    # SIGKILL during transcription) is retried instead of silently dropped.
    # Bounded by MAX_ATTEMPTS: a genuinely broken recording must not reprocess
    # forever, since each attempt can cost hours of transcription.
    if [ $status -eq 0 ]; then
        echo "$name" >> "$STATE_FILE"
        grep -vF "$name	" "$FAILURES_FILE" > "$FAILURES_FILE.tmp" 2>/dev/null || true
        mv "$FAILURES_FILE.tmp" "$FAILURES_FILE" 2>/dev/null || true
        log "Pipeline completed successfully for $name"
    else
        attempt=$((prior + 1))
        grep -vF "$name	" "$FAILURES_FILE" > "$FAILURES_FILE.tmp" 2>/dev/null || true
        mv "$FAILURES_FILE.tmp" "$FAILURES_FILE" 2>/dev/null || true
        printf '%s\t%s\n' "$name" "$attempt" >> "$FAILURES_FILE"
        if [ "$attempt" -ge "$MAX_ATTEMPTS" ]; then
            echo "$name" >> "$STATE_FILE"
            log "ERROR: pipeline exited with status $status for $name — failed $attempt times, giving up. Process it manually; it will not be retried."
        else
            log "ERROR: pipeline exited with status $status for $name — will retry (attempt $attempt of $MAX_ATTEMPTS)."
        fi
    fi
done
