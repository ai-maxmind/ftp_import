#!/usr/bin/env bash
set -euo pipefail

BASE="ftp_import"
CONF_JOBS="$BASE/conf/jobs.conf"
LOGDIR="$BASE/log"
LOCKDIR="$BASE/lock"
mkdir -p "$LOGDIR" "$LOCKDIR"

LOCKFILE="$LOCKDIR/run_all.lock"
exec 9>"$LOCKFILE"
if ! flock -n 9; then
  echo "Another run_all is running. Exit."
  exit 0
fi

ts="$(date +'%Y%m%d_%H%M%S')"
logfile="$LOGDIR/run_all_$ts.log"

echo "=== START run_all $ts ===" | tee -a "$logfile"

if [[ -x "$BASE/bin/generate_jobs.sh" ]]; then
  echo ">>> Generating jobs.conf + ctl from jobs_detail.conf..." | tee -a "$logfile"
  "$BASE/bin/generate_jobs.sh" 2>&1 | tee -a "$logfile"
else
  echo ">>> WARN: generate_jobs.sh not found/executable, skip generating." | tee -a "$logfile"
fi

while IFS='|' read -r JOB SERVER_KEY REMOTE_DIR PATTERN CTL AFTER_ACTION; do
  [[ -z "${JOB:-}" || "$JOB" =~ ^# ]] && continue
  echo "--- JOB=$JOB SERVER=$SERVER_KEY ---" | tee -a "$logfile"
  "$BASE/bin/fetch_and_load.sh" "$JOB" "$SERVER_KEY" "$REMOTE_DIR" "$PATTERN" "$CTL" "$AFTER_ACTION" \
    2>&1 | tee -a "$logfile"
done < "$CONF_JOBS"

echo "=== END run_all $ts ===" | tee -a "$logfile"
