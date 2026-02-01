#!/usr/bin/env bash
set -euo pipefail

BASE="ftp_import"
LOGDIR="$BASE/log"
mkdir -p "$LOGDIR"

# ===== Oracle env (SỬA ORACLE_HOME cho đúng máy bạn) =====
export ORACLE_HOME="${ORACLE_HOME:-/u01/app/oracle/product/19c/dbhome_1}"
export PATH="$ORACLE_HOME/bin:$PATH"
export LD_LIBRARY_PATH="${LD_LIBRARY_PATH:-$ORACLE_HOME/lib}"

# ===== TNS / DB =====
export TNS_ADMIN="${TNS_ADMIN:-$BASE/network}"
export DB_CONN="${DB_CONN:-/@MBF_TNI}"

# ===== filedate from filename =====
export FILEDATE_COL="${FILEDATE_COL:-FILE_DATE}"
export FILEDATE_FMT="${FILEDATE_FMT:-YYYYMMDD}"

# ===== generate ctl/jobs mỗi lần chạy (nhanh, an toàn) =====
export AUTO_OVERWRITE_CTL="${AUTO_OVERWRITE_CTL:-1}"   # 1 nếu muốn luôn refresh .ctl
"$BASE/bin/generate_jobs.sh" >> "$LOGDIR/scheduler_generate.log" 2>&1

# ===== chạy run_all (đã có cron per job trong jobs.conf) =====
"$BASE/bin/run_all.sh" >> "$LOGDIR/scheduler_run.log" 2>&1
