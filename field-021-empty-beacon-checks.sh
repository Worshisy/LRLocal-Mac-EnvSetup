#!/usr/bin/env bash
# field-021-empty-beacon-checks.sh — DELETE beacon-verifier results on this Mac
# (mini). Sibling of field-020-empty-rx-data.sh, same flow: list the checks with
# sizes, ask which to KEEP (Enter = the newest only; numbers like 1,3; 0 = keep
# none), then one y/N confirmation. Nothing is removed before the confirm.
#
# Target: the beacon-checks dir that 02-rx-beacon-verify writes into, resolved as
#   1. BEACON_DIR=/path                explicit override
#   2. <capture volume>/beacon-checks  i.e. the PARENT of USRP_study_yishen —
#                                      the same place check_beacon.py picks, so
#                                      it stays browsable at :8082/beacon-checks/
# Deletes the CONTENTS (the <UTC>-quick / <UTC>-full record dirs), never the dir
# itself — the checker expects to write into it. Refuses while a check is running.
#
# history.csv (the rolling one-line-per-check log) is KEPT by default: it is a few
# KB and it is the only long-term trend record. Pass --history to clear it too.
#
#   ./field-021-empty-beacon-checks.sh              # interactive
#   ./field-021-empty-beacon-checks.sh --history    # also clear history.csv
#   ./field-021-empty-beacon-checks.sh --yes        # no prompts (delete ALL) —
#                                                   # for `ssh mini …` / fleet runs
# Fleet-wide from the operator: join each mini's AP in turn (they all share
# 192.168.2.1) and run it over ssh, e.g.
#   for m in 02 03 04 05 06; do
#     networksetup -setairportnetwork en1 ddh-macmini4-$m eecs2435; sleep 12
#     ssh -n ddh-mac-$m 'cd $(ls -d /Volumes/USRP*/LRLocal-Mac-EnvSetup|head -1) \
#         && ./field-021-empty-beacon-checks.sh --yes --history'
#   done
# (mac-03's SSID is ddh-mac-03, not ddh-macmini4-03.)
set -u

say()  { printf '\n\033[1;36m[empty-beacon] %s\033[0m\n' "$*"; }
ok()   { printf '  \033[1;32m✓\033[0m %s\n' "$*"; }
warn() { printf '  \033[1;33m!\033[0m %s\n' "$*"; }
abort(){ warn "$*"; warn "Nothing was deleted."; exit 1; }

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

ASSUME_YES=0; DROP_HISTORY=0
for a in "$@"; do
  case "$a" in
    --yes|-y)   ASSUME_YES=1 ;;
    --history)  DROP_HISTORY=1 ;;
    -h|--help)  sed -n '2,30p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *)          abort "unknown option: $a  (try --help)" ;;
  esac
done

# ── resolve the beacon-checks dir ────────────────────────────────────────────
# [c] same lookup as field-010/020: kit parent, then the capture SSDs, then ~
find_repo() {
  for b in "${REPO_BASE:-}" "$(cd "$HERE/.." && pwd)" /Volumes/USRP* "$HOME/Projects" "$HOME"; do
    [ -n "$b" ] && [ -d "$b/USRP_study_yishen" ] && { echo "$b/USRP_study_yishen"; return 0; }
  done
  return 1
}
BC="${BEACON_DIR:-}"
if [ -z "$BC" ]; then
  REPO="$(find_repo)" || abort "USRP_study_yishen not found (set REPO_BASE or BEACON_DIR)."
  BC="$(dirname "$REPO")/beacon-checks"
fi
[ -d "$BC" ] || { ok "no beacon-checks dir here ($BC) — nothing to do."; exit 0; }

# ── refuse while a check is running (it would write into what we delete) ─────
# [c] pgrep, not a tmux-session check: on mac-02 the field jobs were seen running
# OUTSIDE tmux (2026-08-26), so a session-only test reports "stopped" wrongly.
pgrep -f "check_beacon.py" >/dev/null 2>&1 \
  && abort "a beacon check is RUNNING (pgrep -fl check_beacon.py) — stop it first:  $HERE/field-000-jobs.sh stop beacon"
pgrep -f "repeat-check.sh" >/dev/null 2>&1 \
  && abort "the beacon repeat loop is RUNNING — stop it first:  $HERE/field-000-jobs.sh stop beacon"

# ── show exactly what would be deleted ───────────────────────────────────────
say "Beacon checks in: $BC"
N=0; REC_NAMES=""
for e in $(ls -A "$BC" 2>/dev/null | grep -v '^history\.csv$' | sort); do
  N=$((N+1)); REC_NAMES="$REC_NAMES $e"
done
HIST="$BC/history.csv"
if [ -f "$HIST" ]; then
  ROWS=$(( $(wc -l < "$HIST" 2>/dev/null || echo 1) - 1 ))
  VERD="$(awk -F, 'NR>1{c[$3]++} END{for(v in c) printf "%s=%d ", v, c[v]}' "$HIST" 2>/dev/null)"
  printf '  history.csv: %s row(s)  %s\n' "$ROWS" "${VERD:-}"
fi
if [ "$N" = 0 ]; then
  if [ -f "$HIST" ] && [ "$DROP_HISTORY" = 1 ]; then
    warn "no check records — only history.csv left, and --history was given"
  else
    ok "already empty — nothing to delete."; exit 0
  fi
fi
i=1
for e in $REC_NAMES; do
  sz="$(du -sh "$BC/$e" 2>/dev/null | cut -f1)"
  # the verdict is the first line of summary.txt: "... — PASS" / WARN / FAIL
  v="$(sed -n '1s/.*— //p' "$BC/$e/summary.txt" 2>/dev/null)"
  mark=""; [ "$i" = "$N" ] && mark="   ← newest"
  printf '  %2d) %-26s %6s  %-4s%s\n' "$i" "$e" "$sz" "${v:-?}" "$mark"
  i=$((i+1))
done
[ "$N" -gt 0 ] && echo "      total: $(du -sh "$BC" 2>/dev/null | cut -f1) in $N record(s)"

# ── choose what to keep ──────────────────────────────────────────────────────
if [ "$ASSUME_YES" = 1 ]; then
  KEEP=" "                       # --yes means delete everything
  warn "--yes: deleting ALL $N record(s) without prompting"
else
  [ -t 0 ] || abort "interactive terminal required (or pass --yes for scripted runs)."
  printf '\n  Records to KEEP  [Enter = newest only · numbers e.g. 1,3 · 0 = keep none]: '
  read -r keep_in
  KEEP=" "
  if [ -z "$keep_in" ]; then KEEP=" $N "
  elif [ "$keep_in" != "0" ]; then
    for k in $(echo "$keep_in" | tr ',' ' '); do
      case "$k" in ''|*[!0-9]*) abort "'$k' is not a record number" ;; esac
      { [ "$k" -ge 1 ] && [ "$k" -le "$N" ]; } || abort "no record $k (valid: 1–$N)"
      KEEP="$KEEP$k "
    done
  fi
fi

DEL_NAMES=""; KEEP_NAMES=""; NDEL=0
i=1
for e in $REC_NAMES; do
  case "$KEEP" in
    *" $i "*) KEEP_NAMES="$KEEP_NAMES $e" ;;
    *)        DEL_NAMES="$DEL_NAMES $e"; NDEL=$((NDEL+1)) ;;
  esac
  i=$((i+1))
done
if [ "$NDEL" = 0 ] && { [ "$DROP_HISTORY" = 0 ] || [ ! -f "$HIST" ]; }; then
  ok "nothing selected for deletion."; exit 0
fi

DELSZ="n/a"
[ "$NDEL" -gt 0 ] && DELSZ="$(cd "$BC" && du -sch $DEL_NAMES 2>/dev/null | tail -1 | cut -f1)"
EXTRA=""; [ "$DROP_HISTORY" = 1 ] && [ -f "$HIST" ] && EXTRA=" + history.csv"
warn "will PERMANENTLY delete $NDEL record(s), $DELSZ$EXTRA — keeping:${KEEP_NAMES:- nothing}"
[ "$DROP_HISTORY" = 0 ] && [ -f "$HIST" ] && \
  ok "history.csv kept (pass --history to clear the trend log too)"

if [ "$ASSUME_YES" != 1 ]; then
  printf '  confirm? [y/N]: '
  read -r a; case "$a" in [yY]*) ;; *) abort "not confirmed." ;; esac
fi

say "Deleting…"
BEFORE="$(df -h "$BC" | awk 'NR==2{print $4}')"
# [c] guard the expansion: an empty $BC here would make this `rm -rf /*`
[ -n "$BC" ] && [ -d "$BC" ] || abort "beacon dir vanished — refusing to delete."
for e in $DEL_NAMES; do rm -rf "${BC:?}/$e"; done
[ "$DROP_HISTORY" = 1 ] && rm -f "${BC:?}/history.csv"
AFTER="$(df -h "$BC" | awk 'NR==2{print $4}')"
LEFT="$(ls -A "$BC" 2>/dev/null | wc -l | tr -d ' ')"
ok "deleted $NDEL record(s)$EXTRA  (free space: $BEFORE → $AFTER)"
ok "$BC now holds $LEFT entr$( [ "$LEFT" = 1 ] && echo y || echo ies) — dir kept for the next check"
say "Done."
