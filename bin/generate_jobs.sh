#!/usr/bin/env bash
set -euo pipefail

# ===== AUTO BASE: lấy theo vị trí script =====
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
BASE="$(cd -- "$SCRIPT_DIR/.." && pwd)"          # /opt/ftp_import
DETAIL="$BASE/conf/jobs_detail.conf"
OUT_JOBS="$BASE/conf/jobs.conf"
CTL_DIR="$BASE/ctl"
AUTO_CTL_DIR="$CTL_DIR/auto"
LOGDIR="$BASE/log"

mkdir -p "$AUTO_CTL_DIR" "$LOGDIR"

DB_CONN="${DB_CONN:-/@MBF_TNI}"
JOBS_DETAIL_SEP="${JOBS_DETAIL_SEP:-auto}"
AUTO_OVERWRITE_CTL="${AUTO_OVERWRITE_CTL:-0}"
FILEDATE_COL="${FILEDATE_COL:-FILE_DATE}"   
FILEDATE_FMT="${FILEDATE_FMT:-YYYYMMDD}"    

if [[ ! -f "$DETAIL" ]]; then
  echo "Missing: $DETAIL"
  exit 1
fi

detect_sep() {
  local first sc
  first="$(grep -vE '^\s*(#|$)' "$DETAIL" | head -n 1 || true)"
  [[ -z "$first" ]] && echo ";" && return 0
  sc="$(awk -v s="$first" 'BEGIN{c=gsub(/;/,"",s); print c}' </dev/null)"
  if [[ "$sc" -ge 3 ]]; then
    echo ";"
  else
    echo $'\t'
  fi
}

SEP="$JOBS_DETAIL_SEP"
if [[ "$SEP" == "auto" ]]; then
  SEP="$(detect_sep)"
fi

ts="$(date +'%Y%m%d_%H%M%S')"
genlog="$LOGDIR/generate_jobs_$ts.log"
echo "Generate from $DETAIL sep=[${SEP//$'\t'/TAB}] -> $OUT_JOBS" | tee -a "$genlog"

trim() { sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'; }

# ===== AUTO-RESOLVE OWNER nếu TABLE_TARGET không có schema =====
resolve_owner() {
  local table="$1"
  sqlplus -s "$DB_CONN" <<SQL
SET HEADING OFF FEEDBACK OFF PAGES 0 TRIMSPOOL ON VERIFY OFF ECHO OFF
WHENEVER SQLERROR EXIT SQL.SQLCODE;
SELECT owner
FROM all_tables
WHERE table_name = UPPER('$table')
  AND owner NOT IN ('SYS','SYSTEM')
ORDER BY owner;
EXIT
SQL
}

fetch_columns() {
  local tgt="$1"
  local owner table

  if [[ "$tgt" == *.* ]]; then
    owner="${tgt%%.*}"
    table="${tgt##*.}"
  else
    owner=""
    table="$tgt"
  fi

  # Nếu chưa có owner => tự dò
  if [[ -z "$owner" ]]; then
    owner="$(resolve_owner "$table" 2>>"$genlog" | head -n 1 | tr -d '[:space:]' || true)"
  fi

  [[ -z "$owner" ]] && return 0

  sqlplus -s "$DB_CONN" <<SQL
SET HEADING OFF FEEDBACK OFF PAGES 0 LINES 4000 TRIMSPOOL ON VERIFY OFF ECHO OFF
WHENEVER SQLERROR EXIT SQL.SQLCODE;
SELECT
  column_name || '|' ||
  data_type || '|' ||
  data_length || '|' ||
  NVL(TO_CHAR(data_precision),'-') || '|' ||
  NVL(TO_CHAR(data_scale),'-') || '|' ||
  NVL(data_type_mod,'-')
FROM all_tab_columns
WHERE table_name = UPPER('$table')
  AND owner = UPPER('$owner')
ORDER BY column_id;
EXIT
SQL
}

ctl_delim() {
  local d="$1"
  if [[ "$d" == $'\t' || "$d" == "\\t" || "$d" == "TAB" ]]; then
    echo "X'09'"
    return 0
  fi
  d="${d//\'/\'\'}"
  echo "'$d'"
}

ctl_col_line() {
  local col="$1" dtype="$2" dlen="$3" prec="$4" scale="$5" datefmt="$6"
  case "$dtype" in
    DATE)        echo "  $col DATE \"$datefmt\"" ;;
    TIMESTAMP*)  echo "  $col TIMESTAMP \"$datefmt\"" ;;
    NUMBER|FLOAT) echo "  $col DECIMAL EXTERNAL" ;;
    CHAR|NCHAR|VARCHAR2|NVARCHAR2) echo "  $col CHAR(${dlen})" ;;
    CLOB|NCLOB)  echo "  $col CHAR(4000)" ;;
    *)           echo "  $col CHAR(4000)" ;;
  esac
}

: > "$OUT_JOBS"

while IFS= read -r rawline; do
  [[ "$rawline" =~ ^[[:space:]]*$ ]] && continue
  [[ "$rawline" =~ ^[[:space:]]*# ]] && continue

  mapfile -t f < <(awk -v FS="$SEP" -v line="$rawline" 'BEGIN{
      n=split(line,a,FS);
      for(i=1;i<=10;i++){
        if(i<=n) print a[i]; else print ""
      }
    }' </dev/null)

  JOB="$(echo "${f[0]}" | trim)"
  SERVER="$(echo "${f[1]}" | trim)"
  REMOTE_DIR="$(echo "${f[2]}" | trim)"
  PATTERN="$(echo "${f[3]}" | trim)"
  DELIMITER="$(echo "${f[4]}" | trim)"
  TABLE_TARGET="$(echo "${f[5]}" | trim)"
  SKIP_HEADER="$(echo "${f[6]}" | trim)"
  DATE_FORMAT="$(echo "${f[7]}" | trim)"
  ENCLOSED_BY="$(echo "${f[8]}" | trim)"
  NOTES="$(echo "${f[9]}" | trim)"

  [[ -z "$JOB" ]] && continue
  [[ -z "$SKIP_HEADER" ]] && SKIP_HEADER="0"
  [[ -z "$DATE_FORMAT" ]] && DATE_FORMAT="YYYYMMDD"
  if [[ -z "$ENCLOSED_BY" && "$DELIMITER" == "," ]]; then
    ENCLOSED_BY="\""
  fi

  CTL_NAME="${JOB,,}.ctl"
  CTL_PATH="$AUTO_CTL_DIR/$CTL_NAME"

  echo "${JOB}|${SERVER}|${REMOTE_DIR}|${PATTERN}|auto/${CTL_NAME}|archive" >> "$OUT_JOBS"

  if [[ -f "$CTL_PATH" && "$AUTO_OVERWRITE_CTL" != "1" ]]; then
    echo "Keep existing ctl: $CTL_PATH" | tee -a "$genlog"
    continue
  fi

  echo "Generate ctl: $CTL_PATH (table=$TABLE_TARGET delim=$DELIMITER skip=$SKIP_HEADER datefmt=$DATE_FORMAT enclosed=$ENCLOSED_BY)" | tee -a "$genlog"

  cols="$(fetch_columns "$TABLE_TARGET" 2>>"$genlog" | sed '/^[[:space:]]*$/d' || true)"
  if [[ -z "$cols" ]]; then
    echo "WARN: cannot fetch columns for $TABLE_TARGET. Likely: wrong service/PDB, or missing privileges (GRANT SELECT on table), or table not exists." | tee -a "$genlog"
    cat > "$CTL_PATH" <<EOF
OPTIONS (SKIP=${SKIP_HEADER}, ERRORS=999999, DIRECT=TRUE)
LOAD DATA
APPEND
INTO TABLE ${TABLE_TARGET}
FIELDS TERMINATED BY $(ctl_delim "$DELIMITER") $( [[ -n "$ENCLOSED_BY" ]] && echo "OPTIONALLY ENCLOSED BY '$ENCLOSED_BY'" )
TRAILING NULLCOLS
(
  -- STILL EMPTY: check owner auto-resolve + GRANT SELECT on table to DB user
)
EOF
    continue
  fi

  col_lines=()
  filedate_line=""

  while IFS='|' read -r col dtype dlen prec scale dtmod; do
    col="$(echo "$col" | trim)"
    dtype="$(echo "$dtype" | trim)"
    dlen="$(echo "$dlen" | trim)"
    prec="$(echo "$prec" | trim)"
    scale="$(echo "$scale" | trim)"
    [[ -z "$col" ]] && continue

    # Nếu gặp cột FILEDATE_COL -> để cuối mapping
    if [[ -n "$FILEDATE_COL" && "${col^^}" == "${FILEDATE_COL^^}" ]]; then
      if [[ "$dtype" == "DATE" ]]; then
        filedate_line="  $col DATE \"$FILEDATE_FMT\""
      else
        # nếu cột là VARCHAR2(8) thì cũng ok
        filedate_line="  $col CHAR(8)"
      fi
      continue
    fi

    col_lines+=("$(ctl_col_line "$col" "$dtype" "$dlen" "$prec" "$scale" "$DATE_FORMAT")")
  done <<< "$cols"

  # append FILEDATE_COL xuống cuối
  if [[ -n "$filedate_line" ]]; then
    col_lines+=("$filedate_line")
  fi


  {
    echo "-- AUTO-GENERATED: $ts"
    echo "-- JOB=$JOB  NOTES=$NOTES"
    echo "OPTIONS (SKIP=${SKIP_HEADER}, ERRORS=999999, DIRECT=TRUE)"
    echo "LOAD DATA"
    echo "APPEND"
    echo "INTO TABLE ${TABLE_TARGET}"
    if [[ -n "$ENCLOSED_BY" ]]; then
      echo "FIELDS TERMINATED BY $(ctl_delim "$DELIMITER") OPTIONALLY ENCLOSED BY '$ENCLOSED_BY'"
    else
      echo "FIELDS TERMINATED BY $(ctl_delim "$DELIMITER")"
    fi
    echo "TRAILING NULLCOLS"
    echo "("
    for i in "${!col_lines[@]}"; do
      if [[ $i -lt $((${#col_lines[@]}-1)) ]]; then
        echo "${col_lines[$i]},"
      else
        echo "${col_lines[$i]}"
      fi
    done
    echo ")"
  } > "$CTL_PATH"

done < "$DETAIL"

echo "DONE: generated $OUT_JOBS and ctl under $AUTO_CTL_DIR" | tee -a "$genlog"
