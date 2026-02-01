#!/usr/bin/env bash
set -euo pipefail

BASE="ftp_import"
SPOOL="$BASE/spool"
TMP="$SPOOL/tmp"
BAD="$SPOOL/bad"
REJ="$SPOOL/reject"
LOGDIR="$BASE/log"
CTL_DIR="$BASE/ctl"

mkdir -p "$TMP" "$BAD" "$REJ" "$LOGDIR"

JOB="${1:?JOB}"
SERVER="${2:?SERVER}"
REMOTE_PATH="${3:?REMOTE_PATH}"
LOCAL_PATH="${4:?LOCAL_PATH}"
FILE_SIZE="${5:-0}"
FILE_MTIME_RAW="${6:-}"
CTL_FILE="${7:?CTL_FILE}"

CTL_PATH="$CTL_DIR/$CTL_FILE"
if [[ ! -f "$CTL_PATH" ]]; then
  echo "CTL not found: $CTL_PATH"
  exit 3
fi

# DB connect (khuyến nghị SEPS):
DB_CONN="${DB_CONN:-/@MBF_TNI}"

echo "DB_CONN=$DB_CONN"
sqlplus -s "$DB_CONN" <<'SQL' 2>&1
set pages 0 feedback off heading off
select 'WHO='||user||' DB='||sys_context('USERENV','DB_NAME')||' SERVICE='||sys_context('USERENV','SERVICE_NAME') from dual;
exit
SQL

fname="$(basename "$LOCAL_PATH")"
FILEDATE_COL="${FILEDATE_COL:-FILE_DATE}"   # phải khớp với generate_jobs.sh
FILEDATE_VAL="$(echo "$fname" | grep -oE '_[0-9]{8}' | tail -n 1 | tr -d '_' || true)"
ts="$(date +'%Y%m%d_%H%M%S')"
sqlldr_log="$LOGDIR/sqlldr_${JOB}_${SERVER}_${ts}.log"
badfile="$BAD/${fname}.bad"
dscfile="$REJ/${fname}.dsc"


# --- Dedup check in DB
dedup_sql=$(cat <<SQL
SET HEADING OFF FEEDBACK OFF PAGES 0 VERIFY OFF ECHO OFF
SELECT COUNT(1)
  FROM IMPORT_FILE_LOG
 WHERE JOB_NAME='${JOB}'
   AND SERVER_NAME='${SERVER}'
   AND FILE_NAME='${fname}'
   AND NVL(FILE_SIZE,0)=${FILE_SIZE}
   AND NVL(FILE_MTIME,'-')='${FILE_MTIME_RAW//\'/''}'
   AND STATUS='SUCCESS';
EXIT
SQL
)

already="$(echo "$dedup_sql" | sqlplus -s "$DB_CONN" | tr -d '[:space:]' || echo 0)"
dedup_out="$(echo "$dedup_sql" | sqlplus -s "$DB_CONN" 2>&1 || true)"

# Nếu bảng log chưa tồn tại (ORA-00942) => coi như chưa import => KHÔNG SKIP
if echo "$dedup_out" | grep -q "ORA-00942"; then
  echo "WARN: IMPORT_FILE_LOG not found (ORA-00942) -> NO DEDUPE, will import: $fname"
  already=0
else
  # lấy số count (dòng nào chỉ có số)
  already="$(echo "$dedup_out" | tr -d '[:space:]' | grep -E '^[0-9]+$' | tail -n 1)"
  already="${already:-0}"
fi

if [[ "$already" != "0" ]]; then
  echo "SKIP (already SUCCESS): $fname"
  exit 0
fi


# Insert log row -> STATUS=LOADING
ins_sql=$(cat <<SQL
INSERT INTO IMPORT_FILE_LOG (JOB_NAME, SERVER_NAME, REMOTE_PATH, FILE_NAME, FILE_SIZE, FILE_MTIME, LOCAL_PATH, STATUS, START_TS)
VALUES ('${JOB}','${SERVER}','${REMOTE_PATH}','${fname}',${FILE_SIZE},'${FILE_MTIME_RAW//\'/''}','${LOCAL_PATH}','LOADING',SYSTIMESTAMP);
COMMIT;
EXIT
SQL
)
echo "$ins_sql" | sqlplus -s "$DB_CONN" >/dev/null || true

data_path="$LOCAL_PATH"

# If gz -> decompress to tmp (không phá file gốc)
if [[ "$LOCAL_PATH" =~ \.gz(\.txt)?$ ]]; then
  out="$TMP/${fname%.gz}"
  echo "Decompress gz -> $out"
  gunzip -c "$LOCAL_PATH" > "$out"
  data_path="$out"
fi

if [[ -n "$FILEDATE_VAL" && -n "$FILEDATE_COL" ]] && grep -qiE "^[[:space:]]*${FILEDATE_COL}\b" "$CTL_PATH"; then
  # lấy delimiter từ ctl: FIELDS TERMINATED BY ...
  ctl_line="$(grep -i "FIELDS[[:space:]]\+TERMINATED[[:space:]]\+BY" "$CTL_PATH" | head -n 1 || true)"
  delim=""
  if echo "$ctl_line" | grep -q "X'09'"; then
    delim=$'\t'
  else
    # lấy ký tự trong '...'
    delim="$(echo "$ctl_line" | sed -n "s/.*TERMINATED BY '\(.*\)'.*/\1/p")"
  fi
  [[ -z "$delim" ]] && delim=','

  data_with_date="$TMP/${fname}.with_filedate"
  echo "Append FILEDATE=$FILEDATE_VAL to data -> $data_with_date"
  awk -v d="$delim" -v v="$FILEDATE_VAL" '{print $0 d v}' "$data_path" > "$data_with_date"
  data_path="$data_with_date"
fi

# Run SQL*Loader
echo "Run sqlldr data=$data_path control=$CTL_PATH"
sqlldr "$DB_CONN" control="$CTL_PATH" data="$data_path" log="$sqlldr_log" bad="$badfile" discard="$dscfile" direct=true errors=999999

rc=$?
# cleanup tmp
if [[ "$data_path" != "$LOCAL_PATH" ]]; then
  rm -f "$data_path" || true
fi

if [[ $rc -eq 0 ]]; then
  upd_sql=$(cat <<SQL
UPDATE IMPORT_FILE_LOG
   SET STATUS='SUCCESS',
       END_TS=SYSTIMESTAMP,
       SQLLDR_LOG='${sqlldr_log//\'/''}',
       SQLLDR_BAD='${badfile//\'/''}',
       SQLLDR_DSC='${dscfile//\'/''}',
       ERR_MSG=NULL
 WHERE JOB_NAME='${JOB}'
   AND SERVER_NAME='${SERVER}'
   AND FILE_NAME='${fname}'
   AND STATUS='LOADING'
   AND START_TS = (SELECT MAX(START_TS) FROM IMPORT_FILE_LOG
                    WHERE JOB_NAME='${JOB}' AND SERVER_NAME='${SERVER}' AND FILE_NAME='${fname}');
COMMIT;
EXIT
SQL
)
  echo "$upd_sql" | sqlplus -s "$DB_CONN" >/dev/null || true
else
  upd_sql=$(cat <<SQL
UPDATE IMPORT_FILE_LOG
   SET STATUS='FAILED',
       END_TS=SYSTIMESTAMP,
       SQLLDR_LOG='${sqlldr_log//\'/''}',
       SQLLDR_BAD='${badfile//\'/''}',
       SQLLDR_DSC='${dscfile//\'/''}',
       ERR_MSG='sqlldr rc=${rc}'
 WHERE JOB_NAME='${JOB}'
   AND SERVER_NAME='${SERVER}'
   AND FILE_NAME='${fname}'
   AND STATUS='LOADING'
   AND START_TS = (SELECT MAX(START_TS) FROM IMPORT_FILE_LOG
                    WHERE JOB_NAME='${JOB}' AND SERVER_NAME='${SERVER}' AND FILE_NAME='${fname}');
COMMIT;
EXIT
SQL
)
  echo "$upd_sql" | sqlplus -s "$DB_CONN" >/dev/null || true
fi

exit $rc
