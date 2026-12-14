#!/bin/sh
#------------------------------------------------------------------------------
# rac_service_failback_v2.sh
# Detect Oracle RAC services running on a NON-preferred instance and (optionally)
# relocate them back. Admin-managed databases only (preferred/available).
#
# ONE script for Linux and Solaris 10/11 (POSIX sh; re-execs itself under
# /usr/xpg4/bin/sh when present).
#
# SAFE BY DEFAULT: with no execute switch the script only REPORTS drift and
# prints the srvctl command that would fix it. Nothing is changed.
#
# Usage:
#   rac_service_failback_v2.sh -d <db_unique_name> [-s <service>] [-x [-y] [-f]]
#
#   -d  db_unique_name (required)
#   -s  check only this service
#   -x  EXECUTE relocations (asks "y/N" before each one)
#   -y  with -x: do not ask (non-interactive). Use only in an approved window.
#   -f  with -x: add "-force" to srvctl (disconnects sessions IMMEDIATELY)
#
# Hold file: if $HOLD_FILE exists (default /tmp/rac_failback.hold) execution is
# refused and the script stays report-only. Create it during patching or any
# deliberate service move, remove it afterwards.
#
# Exit codes: 0 = no drift | 1 = usage/error | 2 = drift remains (report-only
#             or declined) | 3 = at least one relocation failed
#
# Note: "srvctl relocate service" moves the RUNNING service only. It does not
# modify the configuration (preferred/available instances).
# Syntax: 12c/19c (-oldinst/-newinst). For 11g use "-i <old> -t <new>".
#------------------------------------------------------------------------------

# ---- re-exec under a POSIX shell on Solaris (Bourne-safe lines only) ---------
if [ -x /usr/xpg4/bin/sh ]; then
  if [ -z "$RAC_FB_REEXEC" ]; then
    RAC_FB_REEXEC=1; export RAC_FB_REEXEC
    exec /usr/xpg4/bin/sh "$0" "$@"
  fi
fi

PATH=/usr/xpg4/bin:/usr/bin:/bin:/usr/sbin:$PATH
if [ -z "$ORACLE_HOME" ]; then
  ORACLE_HOME=/u01/app/oracle/product/19.0.0/dbhome_1      # adjust
fi
PATH=$ORACLE_HOME/bin:$PATH
export PATH ORACLE_HOME

DB=""; ONLY_SVC=""; EXECUTE=0; ASSUME_YES=0; FORCE=""
LOG_DIR="${LOG_DIR:-/tmp}"
HOLD_FILE="${HOLD_FILE:-/tmp/rac_failback.hold}"
HAVE_LOCK=0; TMP=""
INTERACTIVE=0; [ -t 0 ] && INTERACTIVE=1

usage() {
  echo "Usage: $0 -d <db_unique_name> [-s <service>] [-x [-y] [-f]]"
  echo "  (default = report only; -x executes with confirmation)"
  exit 1
}

while getopts "d:s:xyf" opt; do
  case $opt in
    d) DB="$OPTARG" ;;
    s) ONLY_SVC="$OPTARG" ;;
    x) EXECUTE=1 ;;
    y) ASSUME_YES=1 ;;
    f) FORCE="-force" ;;
    *) usage ;;
  esac
done
[ -z "$DB" ] && usage
if [ "$EXECUTE" -eq 0 ]; then
  if [ "$ASSUME_YES" -eq 1 ] || [ -n "$FORCE" ]; then
    echo "-y and -f are only valid together with -x"; exit 1
  fi
fi
type srvctl >/dev/null 2>&1 || { echo "srvctl not found in PATH"; exit 1; }

LOG="$LOG_DIR/rac_service_failback_${DB}.log"
LOCK_DIR="/tmp/rac_service_failback_${DB}.lock"
TMP="/tmp/rac_service_failback_${DB}.$$.tmp"
WHO=$(id -un 2>/dev/null)

log() {
  _lvl=$1; shift
  echo "$(date '+%Y-%m-%d %H:%M:%S') [$_lvl] $*" | tee -a "$LOG"
}

cleanup() {
  [ -n "$TMP" ] && rm -f "$TMP"
  [ "$HAVE_LOCK" -eq 1 ] && rm -rf "$LOCK_DIR"
}
trap cleanup EXIT
trap 'cleanup; exit 1' INT TERM HUP

# ---- execution guards --------------------------------------------------------
if [ "$EXECUTE" -eq 1 ]; then
  if [ -f "$HOLD_FILE" ]; then
    log WARN "hold file $HOLD_FILE exists - execution refused, report-only mode"
    EXECUTE=0; ASSUME_YES=0
  elif [ "$ASSUME_YES" -eq 0 ] && [ "$INTERACTIVE" -eq 0 ]; then
    echo "Refusing to relocate without confirmation: not running on a terminal."
    echo "Use -y explicitly if this is an approved, unattended run."
    exit 1
  fi
fi

# ---- lock (only when executing; mkdir is atomic; stale lock detected by PID) --
if [ "$EXECUTE" -eq 1 ]; then
  if ! mkdir "$LOCK_DIR" 2>/dev/null; then
    OLDPID=$(cat "$LOCK_DIR/pid" 2>/dev/null)
    if [ -n "$OLDPID" ] && kill -0 "$OLDPID" 2>/dev/null; then
      log WARN "another instance is already running (pid $OLDPID)"
      exit 0
    fi
    rm -rf "$LOCK_DIR"
    mkdir "$LOCK_DIR" 2>/dev/null || { log ERROR "cannot create lock"; exit 1; }
  fi
  HAVE_LOCK=1
  echo $$ > "$LOCK_DIR/pid"
fi

# ---- helpers -----------------------------------------------------------------
in_list() {   # in_list <item> <comma-separated list>
  case ",$2," in
    *",$1,"*) return 0 ;;
  esac
  return 1
}

running_on() {   # prints comma-separated instances where service runs
  srvctl status service -d "$DB" -s "$1" </dev/null 2>&1 \
    | sed -n 's/.*running on instance(s) \(.*\)$/\1/p' | tr -d ' '
}

instance_is_up() {
  srvctl status instance -d "$DB" -i "$1" </dev/null 2>/dev/null \
    | grep -i "is running" >/dev/null
}

# Output: service|preferred_instances|enabled(Y/N)
get_services() {
  srvctl config service -d "$DB" </dev/null 2>/dev/null | awk -F': *' '
    /^Service name:/        { if (svc != "") print svc "|" pref "|" en;
                              svc=$2; pref=""; en="Y" }
    /^Preferred instances:/ { pref=$2 }
    /^Service is disabled/  { en="N" }
    END                     { if (svc != "") print svc "|" pref "|" en }
  ' | tr -d ' '
}

# ---- main --------------------------------------------------------------------
if [ "$EXECUTE" -eq 1 ]; then MODE="EXECUTE"; else MODE="REPORT-ONLY"; fi
log INFO "===== check started: DB=$DB mode=$MODE user=$WHO force=${FORCE:-no} ====="

get_services > "$TMP"
if [ ! -s "$TMP" ]; then
  log ERROR "no services returned by 'srvctl config service -d $DB' (wrong DB name or srvctl failure)"
  exit 1
fi

DRIFT_CNT=0; FIXED_CNT=0; FAIL_CNT=0; SKIP_CNT=0

while IFS='|' read -r SVC PREF ENABLED; do
  [ -z "$SVC" ] && continue
  if [ -n "$ONLY_SVC" ] && [ "$SVC" != "$ONLY_SVC" ]; then continue; fi

  if [ -z "$PREF" ]; then
    log INFO "$SVC: no preferred instances (policy-managed?) - skipped"; continue
  fi
  if [ "$ENABLED" = "N" ]; then
    log INFO "$SVC: disabled - skipped"; continue
  fi

  RUNNING=$(running_on "$SVC")
  if [ -z "$RUNNING" ]; then
    # stopped on purpose (or down) - never started by this script
    log INFO "$SVC: not running - skipped"; continue
  fi

  for CUR in $(echo "$RUNNING" | tr ',' ' '); do
    in_list "$CUR" "$PREF" && continue      # already on a preferred instance

    DRIFT_CNT=$(expr $DRIFT_CNT + 1)

    TARGET=""
    for P in $(echo "$PREF" | tr ',' ' '); do
      in_list "$P" "$RUNNING" && continue   # service already running there
      instance_is_up "$P" || continue       # preferred instance must be up
      TARGET="$P"; break
    done

    if [ -z "$TARGET" ]; then
      log WAIT "$SVC: on $CUR (preferred: $PREF) - no preferred instance is available yet"
      continue
    fi

    CMD="srvctl relocate service -d $DB -s $SVC -oldinst $CUR -newinst $TARGET $FORCE"
    log DRIFT "$SVC: on $CUR (preferred: $PREF) -> target $TARGET"

    if [ "$EXECUTE" -eq 0 ]; then
      log CMD "$CMD"
      continue
    fi

    if [ "$ASSUME_YES" -eq 0 ]; then
      echo "  $CMD"
      if [ -n "$FORCE" ]; then
        echo "  WARNING: -force disconnects all sessions of $SVC on $CUR immediately."
      fi
      printf "  Relocate now? [y/N] "
      read _ans </dev/tty
      case "$_ans" in
        y|Y|yes|YES) ;;
        *) log SKIP "$SVC: declined by $WHO"; SKIP_CNT=$(expr $SKIP_CNT + 1); continue ;;
      esac
    fi

    log INFO "executing: $CMD"
    if OUT=$($CMD </dev/null 2>&1); then
      if in_list "$TARGET" "$(running_on "$SVC")"; then
        log INFO "$SVC: relocated and verified on $TARGET"
        FIXED_CNT=$(expr $FIXED_CNT + 1)
      else
        log ERROR "$SVC: relocate returned OK but service not found on $TARGET"
        FAIL_CNT=$(expr $FAIL_CNT + 1)
      fi
    else
      log ERROR "$SVC: relocation failed: $OUT"
      FAIL_CNT=$(expr $FAIL_CNT + 1)
    fi
  done
done < "$TMP"

REMAIN=$(expr $DRIFT_CNT - $FIXED_CNT)
log INFO "===== summary: drift=$DRIFT_CNT relocated=$FIXED_CNT remaining=$REMAIN declined=$SKIP_CNT failed=$FAIL_CNT ====="

if [ "$FAIL_CNT" -gt 0 ]; then exit 3; fi
if [ "$REMAIN" -gt 0 ]; then exit 2; fi
exit 0
