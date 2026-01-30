#!/usr/bin/env bash
set -euo pipefail

BASE="ftp_import"
CONF_SERVERS="$BASE/conf/servers.conf"
SPOOL="$BASE/spool"
INCOMING="$SPOOL/incoming"
DONE="$SPOOL/done"
TMP="$SPOOL/tmp"
BAD="$SPOOL/bad"
REJ="$SPOOL/reject"
LOGDIR="$BASE/log"

mkdir -p "$INCOMING" "$DONE" "$TMP" "$BAD" "$REJ" "$LOGDIR"

JOB="${1:?JOB_NAME}"
SERVER_KEY="${2:?SERVER_KEY}"
REMOTE_DIR="${3:?REMOTE_DIR}"
PATTERN="${4:?PATTERN}"
CTL_FILE="${5:?CTL_FILE}"
AFTER_ACTION="${6:-archive}"

# Read server info
server_line="$(grep -E "^${SERVER_KEY}\|" "$CONF_SERVERS" || true)"
if [[ -z "$server_line" ]]; then
  echo "Server key not found: $SERVER_KEY"
  exit 2
fi

IFS='|' read -r _ HOST PORT USER PASS PROTO <<< "$server_line"

ts="$(date +'%Y%m%d_%H%M%S')"
joblog="$LOGDIR/${JOB}_${SERVER_KEY}_$ts.log"
echo "Fetching files from $HOST:$PORT$REMOTE_DIR pattern=$PATTERN" | tee -a "$joblog"

# List files
# -n: no auto-confirm
# set net:max-retries; set net:reconnect-interval-base; set net:timeout
LISTING="$(lftp -u "$USER","$PASS" -p "$PORT" "$PROTO://$HOST" -e "
set net:max-retries 3;
set net:timeout 20;
set net:reconnect-interval-base 5;
cd $REMOTE_DIR;
cls -1 --sort=name $PATTERN;
bye
" || true)"

if [[ -z "$LISTING" ]]; then
  echo "No files matched." | tee -a "$joblog"
  exit 0
fi

echo "$LISTING" | while IFS= read -r fname; do
  [[ -z "$fname" ]] && continue

  # Get remote file info (size + mtime) for dedupe
  # We’ll fetch using `du` and `ls` to capture metadata.
  meta="$(lftp -u "$USER","$PASS" -p "$PORT" "$PROTO://$HOST" -e "
cd $REMOTE_DIR;
ls -l $fname;
bye
" | tail -n 1 || true)"

  # Parse size & mtime roughly from ls -l (FTP server format may vary)
  # We'll store meta string as-is and use size from a safer command:
  size="$(lftp -u "$USER","$PASS" -p "$PORT" "$PROTO://$HOST" -e "
cd $REMOTE_DIR;
du -b $fname;
bye
" 2>/dev/null | awk '{print $1}' | tail -n 1 || echo 0)"

  remote_path="$REMOTE_DIR/$fname"
  local_path="$INCOMING/${JOB}__${SERVER_KEY}__${fname}"

  echo ">> File: $remote_path (size=$size)" | tee -a "$joblog"

  # Download with continue
  lftp -u "$USER","$PASS" -p "$PORT" "$PROTO://$HOST" -e "
set net:max-retries 3;
set net:timeout 30;
set xfer:clobber on;
cd $REMOTE_DIR;
pget -n 2 -c $fname -o $local_path;
bye
" 2>&1 | tee -a "$joblog"

  # Call loader
  "$BASE/bin/load_file.sh" "$JOB" "$SERVER_KEY" "$remote_path" "$local_path" "$size" "$meta" "$CTL_FILE" \
    2>&1 | tee -a "$joblog" || {
      echo "Load failed for $fname" | tee -a "$joblog"
      continue
    }

  # After action
  if [[ "$AFTER_ACTION" == "delete_remote" ]]; then
    lftp -u "$USER","$PASS" -p "$PORT" "$PROTO://$HOST" -e "
cd $REMOTE_DIR;
rm -f $fname;
bye
" 2>&1 | tee -a "$joblog"
  fi

  mv -f "$local_path" "$DONE/" || true
done
