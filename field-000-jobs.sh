#!/usr/bin/env bash
# field-000-jobs.sh — run the long field jobs in detached tmux sessions so they keep
# running after you disconnect SSH, and you can re-attach to see live output.
#
# RUN THIS ON THE SLAVE (the field Mac mini with the B200 + RTK rover attached),
# not on your laptop. SSH in, run `./field-000-jobs.sh start`, then disconnect; the
# jobs keep running. Reconnect later and `./field-000-jobs.sh attach rx` (or rtk) to
# watch, or `./field-000-jobs.sh logs rx` to tail the log. Detach from a tmux view
# with Ctrl-b then d (leaves it running).
#
# Jobs:
#   rtk   — RTK_dev_for_cm-loc RELPOSNED monitor (web dashboard, headless);
#           session data → data/<UTC>/relposned_*.{csv,debug.log} (rx convention)
#   rx    — USRP_study_yishen/01-rx-to-ssd-b200-agc/run.sh (continuous RX → SSD, AGC)
#   psd   — newest-PSD web viewer (field-001-psd-web.py) at http://<mini>:8081
#   files — web file browser over the capture volume at http://<mini>:8082
#   beacon— beacon-RX verifier loop (USRP_study_yishen/02-rx-beacon-verify):
#           quick check every 5 min + full check hourly; PASS/WARN/FAIL +
#           figures land in <volume>/beacon-checks/ (see the :8082 browser)
#
# Usage:
#   ./field-000-jobs.sh start [JOB]        # start all four, or just one
#                        BEACON_DELAY_MIN=2  (min before the FIRST beacon check; 0 = immediate)
#   ./field-000-jobs.sh attach <JOB>       # attach to live output (Ctrl-b d to detach)
#   ./field-000-jobs.sh logs   <JOB>       # tail -f the PROCESS log file
#   ./field-000-jobs.sh data <rtk|rtk-debug># tail -f the newest rtk SESSION data
#                                          #   (relposned_<stamp>.csv / .debug.log)
#   ./field-000-jobs.sh status             # what's running (+ newest rtk session)
#   ./field-000-jobs.sh stop   [JOB]       # stop all, or one   (JOB = rtk|rx|psd|files|beacon)
#                        stopping a LIVE capture warns + asks first (it truncates the
#                        file being written and loses the AGC's settled gain).
#                        YES=1 ./field-000-jobs.sh stop  skips the prompt (unattended).
# Override autodetect:  REPO_BASE=/path  RTK_PORT=/dev/cu.usbmodemXXXX  RX_WEBPORT=8000
#                        RX_FREQ=2.55     (pre-answers the freq prompt; GHz, or ≥1e6 = Hz)
#                        RX_START=18:30|now  RX_START_TZ=utc  (pre-answer the start-time prompt)
#                        RX_AGC_INTERVAL=5   (sec between AGC gain changes; bigger = slower AGC)
#                        RX_AGC_MIN=30      (pre-answers the AGC-floor prompt; dB, B200 RX 0-76)
#                        BEACON_QUICK_MIN=5 BEACON_FULL_MIN=60  (beacon check cadence)
#                        UPDATE_REPOS=1|0   (repo check at start: 1 = pull without asking, 0 = skip check)
set -u

CMD="${1:-help}"; TARGET="${2:-}"
LOGDIR="$HOME/field-logs"; mkdir -p "$LOGDIR"

say()  { printf '\n\033[1;36m[field] %s\033[0m\n' "$*"; }
ok()   { printf '  \033[1;32m✓\033[0m %s\n' "$*"; }
warn() { printf '  \033[1;33m!\033[0m %s\n' "$*"; }

# [c] always show remaining space on the capture SSD(s) at every run — a full
# disk kills the rx writer AND git pulls (Yi, 2026-07-28)
for _v in /Volumes/USRP*; do
  [ -d "$_v" ] || continue
  df -h "$_v" | awk -v v="$_v" 'NR==2{printf "  \033[1;35m⛁ %s: %s free\033[0m of %s (%s used)\n", v, $4, $2, $5}'
done

# ── conda + tmux (resolved lazily; only some commands need them) ──────────────
CONDA_SH=""
for d in "$HOME/miniconda3" "$HOME/miniforge3" "$HOME/anaconda3"; do
  [ -f "$d/etc/profile.d/conda.sh" ] && CONDA_SH="$d/etc/profile.d/conda.sh" && break
done
TMUX_BIN="$(command -v tmux || true)"
[ -z "$TMUX_BIN" ] && [ -x "$HOME/miniconda3/envs/usrp/bin/tmux" ] && TMUX_BIN="$HOME/miniconda3/envs/usrp/bin/tmux"
need_tmux() { [ -n "$TMUX_BIN" ] || { warn "tmux not found. Add it: conda install -n usrp tmux  (or brew install tmux)"; exit 1; }; }
need_conda() { [ -n "$CONDA_SH" ] || { warn "conda not found — run setup-020-usrp-conda-env.sh first"; exit 1; }; }

# ── locate the repos (default: parent of this kit, then ~/Projects, then ~) ───
find_dir() {  # $1 = repo name
  for b in "${REPO_BASE:-}" "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" "$HOME/Projects" "$HOME"; do
    [ -n "$b" ] && [ -d "$b/$1" ] && { echo "$b/$1"; return 0; }
  done
  return 1
}
RTK_DIR="$(find_dir RTK_dev_for_cm-loc || true)"
RX_DIR="$(find_dir USRP_study_yishen || true)"; [ -n "$RX_DIR" ] && RX_DIR="$RX_DIR/01-rx-to-ssd-b200-agc"

# [c] RTK session-data helpers: same dir the rtk job records into; newest
# session picked by FILENAME stamp (not mtime). Sessions live in data/<UTC>/
# subdirs (rx convention); flat files from older sessions still found.
rtk_data_dir() { [ -n "$RTK_DIR" ] && echo "${RTK_LOGDIR:-$RTK_DIR/data}"; }
newest_rtk()   {  # $1 = data dir, $2 = .csv | .debug.log
  ls "$1"/relposned_*"$2" "$1"/*/relposned_*"$2" 2>/dev/null \
    | awk -F/ '{print $NF "|" $0}' | sort | tail -1 | cut -d'|' -f2
}
count_rtk()    { ls "$1"/relposned_*"$2" "$1"/*/relposned_*"$2" 2>/dev/null | wc -l | tr -d ' '; }

# inner command runner: source conda, activate usrp, cd, run, tee to a log
wrap() {  # $1=dir  $2=command  $3=logfile
  printf 'source %q; { conda activate usrp; } 2>/dev/null; cd %q || exit 1; echo "[field] $(date) starting: %s"; %s 2>&1 | tee -a %q' \
    "$CONDA_SH" "$1" "$2" "$2" "$3"
}

# Spotlight indexing on the capture SSD competes with the RX writer at 50 MS/s
# (overflows) and makes run.sh stop to ask. Disable it on every mounted capture
# volume — done at EACH rx start because macOS can re-enable it after a reboot/
# remount. Needs sudo (you're running field-000-jobs.sh interactively, so fine).
disable_spotlight_capture() {
  local found=0 vol
  for vol in /Volumes/USRP* "${CAPTURE_VOL:-}"; do
    [ -n "$vol" ] && [ -d "$vol" ] || continue
    found=1
    if mdutil -s "$vol" 2>/dev/null | tail -1 | grep -qi enabled; then
      warn "Spotlight ON for $vol — disabling (sudo)…"
      sudo mdutil -i off "$vol" >/dev/null 2>&1 && ok "Spotlight off: $vol" \
        || warn "couldn't disable; run:  sudo mdutil -i off \"$vol\""
    else
      ok "Spotlight already off: $vol"
    fi
  done
  [ "$found" = 1 ] || warn "no capture SSD mounted (/Volumes/USRP* or \$CAPTURE_VOL) — skipping Spotlight step"
}

# [c] Always ask the RX center frequency at each rx start — in GHz (Yi: type
# 2.55, not 2.55e9). Values < 1000 are GHz; larger are taken as Hz, so
# 2.44e9 / 915e6 still work. Result must land in the B200 range 70 MHz–6 GHz.
# Enter keeps the run.conf FREQ; RX_FREQ=… pre-answers (also the no-tty path).
# Result in RX_FREQ_HZ (global — the caller runs under $(), so no echo/capture).
RX_FREQ_HZ=""
ask_rx_freq() {
  local conf_freq conf_ghz in hz
  conf_freq="$(sed -n 's/^FREQ=\([^ ]*\).*/\1/p' "$RX_DIR/run.conf" 2>/dev/null | head -1)"
  conf_ghz="$(awk -v f="${conf_freq:-0}" 'BEGIN{if (f+0 > 0) printf "%.6g", f/1e9}')"
  in="${RX_FREQ:-}"
  if [ -z "$in" ] && [ ! -t 0 ]; then
    warn "no tty to ask RX center freq — using run.conf FREQ=${conf_freq:-?} (set RX_FREQ to choose)"
    RX_FREQ_HZ="$conf_freq"; return 0
  fi
  while :; do
    if [ -z "$in" ]; then
      printf '  RX center frequency in GHz [%s]: ' "${conf_ghz:-run.conf default}"
      read -r in
      [ -z "$in" ] && { RX_FREQ_HZ="$conf_freq"; return 0; }
    fi
    case "$in" in
      ''|*[!0-9.eE+-]*) warn "'$in' doesn't look like a number (e.g. 2.55 = 2.55 GHz)"; in=""; continue ;;
    esac
    hz="$(awk -v x="$in" 'BEGIN{v=x+0; if (v<1000) v*=1e9; if (v>=70e6 && v<=6e9) printf "%.10g", v}')"
    [ -z "$hz" ] && { warn "'$in' is outside the B200 range 70 MHz – 6 GHz (type GHz, e.g. 2.55)"; in=""; continue; }
    RX_FREQ_HZ="$hz"; return 0
  done
}

# [c] sync this mini's clock through the operator tunnel — off-grid there is
# no NTP and a drifted clock breaks --start scheduling. UDP NTP can't ride a
# SOCKS tunnel, so use an HTTPS Date header (±1 s, plenty). Only sets the
# clock (sudo) when drift ≥ 2 s. (Yi, 2026-07-28)
sync_time_via_tunnel() {
  local hdr remote_epoch drift before
  hdr="$(curl -sI -m 5 -x socks5h://127.0.0.1:1080 https://www.google.com 2>/dev/null | sed -n 's/^[Dd]ate: //p' | tr -d '\r')"
  [ -z "$hdr" ] && { warn "time sync skipped — tunnel not up (clock unchecked; off-grid it may drift)"; return 0; }
  remote_epoch="$(date -j -u -f '%a, %d %b %Y %H:%M:%S GMT' "$hdr" +%s 2>/dev/null)"
  [ -z "$remote_epoch" ] && { warn "time sync skipped — couldn't parse '$hdr'"; return 0; }
  drift=$((remote_epoch - $(date +%s)))
  if [ "$drift" -lt 2 ] && [ "$drift" -gt -2 ]; then
    ok "clock OK (drift ${drift}s vs internet time, via tunnel)"
  else
    before="$(date '+%H:%M:%S')"
    # [c] sudo -n first (works passwordless via the setup-040 sudoers rule /
    # cached credentials, incl. no-tty ssh); interactive sudo only with a tty
    if sudo -n date -u -f '%a, %d %b %Y %H:%M:%S GMT' "$hdr" >/dev/null 2>&1 \
       || { [ -t 0 ] && sudo date -u -f '%a, %d %b %Y %H:%M:%S GMT' "$hdr" >/dev/null 2>&1; }; then
      ok "clock was ${drift}s off — synced via tunnel: $before → $(date '+%H:%M:%S') local"
    else
      warn "clock is ${drift}s off but couldn't set it (sudo needs a tty/password) — fix manually"
    fi
  fi
}

# [c] Repo freshness gate at every `start` (Yi 2026-08-15): mac-06 ran a
# 9-day-old monitor and its dashboard silently lacked the new stats panel.
# Compare each repo's local HEAD to the GitHub tip via `git ls-remote`
# through the operator tunnel (refs only — no objects, one round-trip per
# repo), then offer to run field-010-update-repos.sh. Enter/N = start with
# what's installed. UPDATE_REPOS=1 pre-answers yes (works no-tty too);
# UPDATE_REPOS=0 skips the check. Tunnel down → skip quietly; the check must
# NEVER block a field start. After an update this very script may have been
# replaced, so re-exec the fresh copy with SKIP_REPO_CHECK=1 (the function
# body is fully parsed before it runs, so self-replacement can't corrupt it).
check_repo_updates() {
  [ "${SKIP_REPO_CHECK:-0}" = "1" ] && return 0
  [ "${UPDATE_REPOS:-}" = "0" ] && return 0
  local kit proxy stale="" name dir lh rh ans r
  kit="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  proxy="${PROXY:-socks5h://127.0.0.1:1080}"
  curl -fsS -m 5 -x "$proxy" https://github.com >/dev/null 2>&1 \
    || { warn "repo check skipped — tunnel not up ($proxy)"; return 0; }
  # shellcheck disable=SC2046  # find_dir output word-split intentionally (no spaces in repo paths)
  for dir in "$kit" $(for r in LRLocal-V2 USRP_study_yishen RTK_dev_for_cm-loc; do find_dir "$r" || true; done); do
    [ -d "$dir/.git" ] || continue
    name="$(basename "$dir")"
    lh="$(git -C "$dir" rev-parse HEAD 2>/dev/null)"
    rh="$(git -C "$dir" -c "http.proxy=$proxy" ls-remote origin HEAD 2>/dev/null | awk '{print $1; exit}')"
    [ -z "$rh" ] && { warn "$name: couldn't query origin — skipping"; continue; }
    [ "$lh" = "$rh" ] || stale="$stale$name "
  done
  [ -z "$stale" ] && { ok "repos match GitHub (checked via tunnel)"; return 0; }
  warn "repo(s) differ from GitHub: $stale"
  if [ "${UPDATE_REPOS:-}" = "1" ]; then ans=y
  elif [ -t 0 ]; then
    printf '  run field-010-update-repos.sh now (ff-only pulls)? [y/N]: '
    read -r ans
  else
    warn "no tty — starting with installed versions (pre-answer with UPDATE_REPOS=1)"
    return 0
  fi
  case "$ans" in
    [yY]*)
      PROXY="$proxy" "$kit/field-010-update-repos.sh" || warn "update reported failures — continuing"
      say "re-running start with the updated kit"
      exec env SKIP_REPO_CHECK=1 "$0" "$CMD" ${TARGET:+"$TARGET"} ;;
    *) ok "starting with installed versions" ;;
  esac
}

# [c] after the freq prompt, ask an optional deferred start (run.sh --start).
# Enter = start now. HH:MM local; a past time = tomorrow (confirmed here, and
# run.sh auto-defers non-interactively since its stdin is /dev/null in tmux).
# RX_START=HH:MM (or "now") pre-answers.
RX_START_HHMM=""
ask_rx_start() {
  local t="${RX_START:-}" ans now_m t_m
  [ "$t" = "now" ] && t=""
  if [ ! -t 0 ]; then RX_START_HHMM="$t"; return 0; fi
  while :; do
    if [ -z "$t" ]; then
      printf '  RX start time HH:MM local [Enter = start now]  (machine time now: %s): ' "$(date '+%H:%M')"
      read -r t
      [ -z "$t" ] && { RX_START_HHMM=""; return 0; }
    fi
    case "$t" in
      [0-9]:[0-5][0-9]|[0-1][0-9]:[0-5][0-9]|2[0-3]:[0-5][0-9])
        now_m=$((10#$(date +%H) * 60 + 10#$(date +%M)))
        t_m=$((10#${t%%:*} * 60 + 10#${t##*:}))
        if [ "$t_m" -le "$now_m" ]; then
          printf '  ! %s already passed today — start TOMORROW at %s? [y = tomorrow / Enter = re-enter]: ' "$t" "$t"
          read -r ans
          case "$ans" in [yY]*) RX_START_HHMM="$t"; return 0 ;; *) t=""; continue ;; esac
        fi
        RX_START_HHMM="$t"; return 0 ;;
      *) warn "'$t' doesn't look like HH:MM (e.g. 18:30)"; t="" ;;
    esac
  done
}

# [c] after the start-time prompt, ask the sw-AGC gain floor (run.sh --agc-min,
# rx run.conf AGC_MIN_DB — the gain the AGC walk-down will never go below).
# Enter keeps the run.conf floor. Value in dB inside the B200 RX range 0–76;
# RX_AGC_MIN=… pre-answers (also the no-tty path). (Yi 2026-08-27)
# [c] AGC convergence rate (run.sh --agc-interval, rx run.conf AGC_INTERVAL_SEC):
# the minimum seconds between gain changes. Bigger = slower, steadier AGC.
# Enter keeps the run.conf value. RX_AGC_INTERVAL=… pre-answers (no-tty path).
# (Yi 2026-09-02 — default moved to 5 s; it used to step every ~4 s.)
RX_AGC_INTERVAL_SEC=""
ask_rx_agc_interval() {
  local conf_iv in
  conf_iv="$(sed -n 's/^AGC_INTERVAL_SEC=\([^ #]*\).*/\1/p' "$RX_DIR/run.conf" 2>/dev/null | head -1)"
  in="${RX_AGC_INTERVAL:-}"
  if [ -z "$in" ] && [ ! -t 0 ]; then RX_AGC_INTERVAL_SEC=""; return 0; fi
  while :; do
    if [ -z "$in" ]; then
      printf '  AGC convergence: seconds between gain changes [Enter = run.conf %s]: ' "${conf_iv:-default}"
      read -r in
      [ -z "$in" ] && { RX_AGC_INTERVAL_SEC=""; return 0; }
    fi
    case "$in" in
      *[!0-9]*|'') warn "'$in' doesn't look like whole seconds (e.g. 5)"; in=""; continue ;;
    esac
    if [ "$in" -ge 1 ] && [ "$in" -le 600 ]; then RX_AGC_INTERVAL_SEC="$in"; return 0; fi
    warn "'$in' is outside 1-600 s"; in=""
  done
}

RX_AGC_MIN_DB=""
ask_rx_agc_min() {
  local conf_min in
  conf_min="$(sed -n 's/^AGC_MIN_DB=\([^ #]*\).*/\1/p' "$RX_DIR/run.conf" 2>/dev/null | head -1)"
  in="${RX_AGC_MIN:-}"
  if [ -z "$in" ] && [ ! -t 0 ]; then RX_AGC_MIN_DB=""; return 0; fi
  while :; do
    if [ -z "$in" ]; then
      printf '  RX AGC gain floor in dB [Enter = run.conf %s]: ' "${conf_min:-default}"
      read -r in
      [ -z "$in" ] && { RX_AGC_MIN_DB=""; return 0; }
    fi
    case "$in" in
      *[!0-9.]*|'') warn "'$in' doesn't look like a dB number (e.g. 30)"; in=""; continue ;;
    esac
    if awk -v x="$in" 'BEGIN{exit !(x+0 >= 0 && x+0 <= 76)}'; then RX_AGC_MIN_DB="$in"; return 0; fi
    warn "'$in' is outside the B200 RX gain range 0–76 dB"; in=""
  done
}

start_one() {
  case "$1" in
    rtk)
      [ -z "$RTK_DIR" ] && { warn "RTK_dev_for_cm-loc not found (set REPO_BASE)"; return 1; }
      "$TMUX_BIN" has-session -t rtk 2>/dev/null && { ok "rtk already running (attach: ./field-000-jobs.sh attach rtk)"; return 0; }
      # [c] guard against a monitor started OUTSIDE tmux (port+serial collide)
      pgrep -f relposned_monitor 2>/dev/null | xargs -n1 ps -o comm= -p 2>/dev/null | grep -qi python && { warn "a relposned_monitor is already running outside tmux — stop it first (pgrep -fl relposned_monitor)"; return 1; }   # [c] comm check: the tmux SERVER argv also contains the cmd string — do not false-positive on it
      local port="${RTK_PORT:-$(ls /dev/cu.usbmodem* 2>/dev/null | head -1)}"
      [ -z "$port" ] && warn "no /dev/cu.usbmodem* found — plug in the rover, or set RTK_PORT"
      local ndev; ndev=$(ls /dev/cu.usbmodem* 2>/dev/null | wc -l | tr -d ' ')
      [ "$ndev" -gt 1 ] && warn "$ndev usbmodem devices present — using $port (override: RTK_PORT=…)"
      local web="${RX_WEBPORT:-8000}"
      # [c] record every session onto the capture SSD: lean CSV (time+loc) for
      # use, unfiltered .debug.log for field debug (Yi 2026-08-03). RTK_LOGDIR overrides.
      # [c] per-session data/<UTC>/ dir, same naming convention as the rx captures
      local rtklog="${RTK_LOGDIR:-$RTK_DIR/data/$(date -u +%Y%m%d-%H%M%S)}"
      mkdir -p "$rtklog"
      # [c] --no-open-browser: headless start must not pop a browser on the mini
      # [c] python -u: unbuffered stdout — piped through tee, block buffering
      # otherwise leaves rtk.log empty (found 2026-08-03: 0-byte rtk.log)
      local cmd="python -u relposned_monitor.py --mode web --host 0.0.0.0 --no-open-browser --web-port $web --port ${port:-/dev/cu.usbmodem212301} --log-dir $rtklog"
      "$TMUX_BIN" new-session -d -s rtk "$(wrap "$RTK_DIR" "$cmd" "$LOGDIR/rtk.log")"
      ok "rtk started → web dashboard at http://<this-mac-ip>:$web  (log: $LOGDIR/rtk.log)"
      ok "rtk session data → $rtklog/relposned_<stamp>.csv (+ .debug.log)" ;;
    files)
      # [c] web file browser over the whole capture volume (Yi 2026-08-03):
      # python's built-in listing server — browse/download anything in the field
      "$TMUX_BIN" has-session -t files 2>/dev/null && { ok "files already running (http://<this-mac-ip>:${FILES_WEBPORT:-8082})"; return 0; }
      local vol="${CAPTURE_VOL:-$(ls -d /Volumes/USRP* 2>/dev/null | head -1)}"
      [ -z "$vol" ] && { warn "no capture volume (/Volumes/USRP* or \$CAPTURE_VOL)"; return 1; }
      "$TMUX_BIN" new-session -d -s files "$(wrap "$vol" "python3 -u -m http.server ${FILES_WEBPORT:-8082} -d $vol" "$LOGDIR/files.log")"
      ok "file browser started → http://<this-mac-ip>:${FILES_WEBPORT:-8082}  (browsing $vol)" ;;
    beacon)
      # [c] beacon-RX verifier repeat loop (Yi task3 2026-08-05): quick check
      # every BEACON_QUICK_MIN (default 5) min + full check every
      # BEACON_FULL_MIN (default 60) min, against the newest live capture.
      # [c] BEACON_DELAY_MIN (default 2) holds the FIRST check back that long.
      # beacon starts last, so its old i=0 tick fired before the rx had the
      # ~3.1 s of samples the checker needs — it failed "no usable capture" and
      # the first real result was 5 min out. 2 min also clears the AGC
      # walk-down (~45 s at --agc-interval 5). Set 0 for the old behaviour.
      # Results + history.csv → <capture volume>/beacon-checks/ (browse them
      # in the :8082 file browser). Needs numpy on this mini — see
      # 02-rx-beacon-verify/setup-env.sh if the start warns.
      [ -z "$RX_DIR" ] && { warn "USRP_study_yishen not found (set REPO_BASE)"; return 1; }
      local vdir="${RX_DIR%/01-rx-to-ssd-b200-agc}/02-rx-beacon-verify"
      [ -d "$vdir" ] || { warn "02-rx-beacon-verify missing — pull USRP_study_yishen first"; return 1; }
      "$TMUX_BIN" has-session -t beacon 2>/dev/null && { ok "beacon checks already running"; return 0; }
      "$TMUX_BIN" new-session -d -s beacon "$(wrap "$vdir" "./repeat-check.sh run-fg ${BEACON_QUICK_MIN:-5} ${BEACON_FULL_MIN:-60} ${BEACON_DELAY_MIN:-2}" "$LOGDIR/beacon.log")"
      ok "beacon checks started (first in ${BEACON_DELAY_MIN:-2} min, then quick ${BEACON_QUICK_MIN:-5} min / full ${BEACON_FULL_MIN:-60} min) → <volume>/beacon-checks/" ;;
    psd)
      # [c] newest-PSD browser view (Yi 2026-08-03): quick check of what the
      # rx capture is seeing, from the laptop at http://<mini-ip>:8081
      [ -z "$RX_DIR" ] && { warn "USRP 01-rx-to-ssd-b200-agc not found (set REPO_BASE)"; return 1; }
      "$TMUX_BIN" has-session -t psd 2>/dev/null && { ok "psd already running (http://<this-mac-ip>:${PSD_WEBPORT:-8081})"; return 0; }
      local dataroot
      dataroot="$(sed -n 's/^OUT=\([^ #]*\).*/\1/p' "$RX_DIR/run.conf" 2>/dev/null | head -1)"
      [ -z "$dataroot" ] && dataroot="$(cd "$RX_DIR/.." && pwd)/data"
      [ -d "$dataroot" ] || { warn "capture data root not found: $dataroot"; return 1; }
      local kit; kit="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
      "$TMUX_BIN" new-session -d -s psd "$(wrap "$RX_DIR" "python3 -u $kit/field-001-psd-web.py --root $dataroot --port ${PSD_WEBPORT:-8081}" "$LOGDIR/psd.log")"
      ok "psd viewer started → http://<this-mac-ip>:${PSD_WEBPORT:-8081}  (newest PSD, auto-refresh)" ;;
    rx)
      [ -z "$RX_DIR" ] && { warn "USRP 01-rx-to-ssd-b200-agc not found (set REPO_BASE)"; return 1; }
      "$TMUX_BIN" has-session -t rx 2>/dev/null && { ok "rx already running (attach: ./field-000-jobs.sh attach rx)"; return 0; }
      # [c] guard against a capture started OUTSIDE tmux (device collision)
      pgrep -f rx_to_ssd >/dev/null 2>&1 && { warn "an rx_to_ssd capture is already running outside tmux — stop it first (pgrep -fl rx_to_ssd)"; return 1; }
      disable_spotlight_capture   # so run.sh doesn't block on the Spotlight prompt / overflow
      ask_rx_freq                 # [c] confirm center freq every start; --freq overrides run.conf
      ask_rx_start                # [c] optional deferred start (run.sh --start)
      ask_rx_agc_min              # [c] optional AGC-floor override (run.sh --agc-min)
      ask_rx_agc_interval         # [c] optional AGC convergence rate (run.sh --agc-interval)
      local freq_args=""
      [ -n "$RX_FREQ_HZ" ] && freq_args=" --freq $RX_FREQ_HZ"
      [ -n "$RX_START_HHMM" ] && freq_args="$freq_args --start $RX_START_HHMM${RX_START_TZ:+ --start-tz $RX_START_TZ}"
      [ -n "$RX_AGC_MIN_DB" ] && freq_args="$freq_args --agc-min $RX_AGC_MIN_DB"
      [ -n "$RX_AGC_INTERVAL_SEC" ] && freq_args="$freq_args --agc-interval $RX_AGC_INTERVAL_SEC"
      # run.sh respects the active conda env; FORCE_RUN=1 is a non-tty fallback.
      # stdin </dev/null so no run.sh prompt can ever hang the detached pane.
      "$TMUX_BIN" new-session -d -s rx "$(wrap "$RX_DIR" "FORCE_RUN=1 ./run.sh$freq_args </dev/null" "$LOGDIR/rx.log")"
      ok "rx started (freq ${RX_FREQ_HZ:-run.conf default} Hz${RX_AGC_MIN_DB:+, agc floor $RX_AGC_MIN_DB dB}${RX_AGC_INTERVAL_SEC:+, agc interval ${RX_AGC_INTERVAL_SEC}s}${RX_START_HHMM:+, deferred to $RX_START_HHMM}) → 01-rx-to-ssd-b200-agc/run.sh  (log: $LOGDIR/rx.log)" ;;
    *) warn "unknown job '$1' (use rtk, rx, psd or files)"; return 1 ;;
  esac
}

# [c] `tmux kill-session` SIGHUPs the pane, so a live capture dies mid-write:
# the .sc12 being written is truncated, run.log never gets its [done], and a
# restart re-walks the AGC from its 73 dB ceiling (~25 s of hot data). On
# 2026-08-28 a stop+start mid-run cost RX04 ~15.5 s and RX05 ~19.7 s of MISSING
# samples plus ~25 s each of AGC walk-down, and changed nothing in the config —
# so make the cost visible before it happens. (Gap figures verified server-side
# two ways: coarse-RTK t0 + last-file byte length, and host-timestamp analysis.)
# YES=1 skips the prompt (unattended fleet use).
_capture_pid() {
  local p
  for p in $(pgrep -f rx_to_ssd_b200 2>/dev/null); do
    # comm check: the tmux SERVER argv can also carry the string — don't false-positive
    case "$(ps -o comm= -p "$p" 2>/dev/null)" in *rx_to_ssd_b200) echo "$p"; return 0 ;; esac
  done
  return 1
}
confirm_stop_capture() {
  local pid; pid="$(_capture_pid)" || return 0      # nothing capturing → nothing to warn about
  local el sess n last
  el="$(ps -o etime= -p "$pid" 2>/dev/null | tr -d ' ')"
  sess="$(grep '^\[out\]' "$LOGDIR/rx.log" 2>/dev/null | tail -1 | sed -E 's/.*"([^"]+)".*/\1/')"
  warn "an rx CAPTURE IS ACTIVE — pid $pid, running ${el:-?}"
  if [ -n "$sess" ] && [ -d "$sess" ]; then
    n=$(ls -1 "$sess"/*.sc12 2>/dev/null | wc -l | tr -d ' ')
    last=$(ls -1t "$sess"/*.sc12 2>/dev/null | head -1)
    warn "  session $(basename "$sess") — $n file(s) written so far"
    [ -n "$last" ] && warn "  in-progress file $(basename "$last") WILL BE TRUNCATED"
  fi
  warn "  the AGC's settled gain is lost; on restart it re-walks from the ceiling"
  if [ "${YES:-}" = 1 ]; then warn "  YES=1 — stopping anyway"; return 0; fi
  [ -t 0 ] || { warn "  not a terminal — refusing. Re-run with YES=1 to stop anyway."; return 1; }
  printf '  \033[1;33m!\033[0m really stop the capture? [y/N]: '
  read -r _a
  case "${_a:-}" in [yY]*) return 0 ;; *) ok "capture left running — nothing stopped"; return 1 ;; esac
}

case "$CMD" in
  start)
    need_tmux; need_conda
    say "Starting field jobs in tmux (survive SSH disconnect)"
    # [c] GPS-first one-shot clock sync (rtk-010): step BEFORE any job starts so
    # host<->GPS keeps one fixed relationship all session (link: rtk-011).
    # No receiver / no fix -> HTTPS-Date tunnel fallback. RTK_SYNC=skip bypasses.
    if [ "${RTK_SYNC:-}" != skip ]; then
      bash "$(cd "$(dirname "$0")" && pwd)/rtk-010-gps-sync-once.sh" || sync_time_via_tunnel
    fi
    check_repo_updates          # [c] repo freshness gate — offers field-010 (Yi 2026-08-15)
    if [ -n "$TARGET" ]; then start_one "$TARGET"; else start_one rtk; start_one rx; start_one psd; start_one files; start_one beacon; fi
    # [c] print the concrete dashboard URLs (Yi 2026-08-03) — AP address first
    # [c] prefer the AP bridge; a 169.254.* self-assigned addr is useless to the
    # laptop (seen on mac-02) → fall back to the fleet AP address
    _ip="$(ipconfig getifaddr bridge100 2>/dev/null || ipconfig getifaddr en0 2>/dev/null || true)"
    case "${_ip:-}" in ''|169.254.*) _ip=192.168.2.1 ;; esac
    say "Dashboards — open on the laptop (joined to this mini's Wi-Fi):"
    ok "RTK position:   http://$_ip:${RX_WEBPORT:-8000}"
    ok "RX PSD viewer:  http://$_ip:${PSD_WEBPORT:-8081}   (newest PSD, auto-refresh)"
    ok "File browser:   http://$_ip:${FILES_WEBPORT:-8082}   (whole capture volume)"
    ok "Beacon checks:  http://$_ip:${FILES_WEBPORT:-8082}/beacon-checks/   (PASS/WARN/FAIL history + figs)"
    say "Reconnect later, then:  ./field-000-jobs.sh attach rx   (or rtk) ·  ./field-000-jobs.sh logs rx" ;;
  attach)
    need_tmux; [ -z "$TARGET" ] && { warn "which? ./field-000-jobs.sh attach rx|rtk"; exit 1; }
    exec "$TMUX_BIN" attach -t "$TARGET" ;;
  logs)
    [ -z "$TARGET" ] && { warn "which? ./field-000-jobs.sh logs rx|rtk"; exit 1; }
    exec tail -f "$LOGDIR/$TARGET.log" ;;
  data)
    # [c] view the rtk SESSION data files (CSV epochs / debug log) — distinct
    # from the process log (`logs rtk`). Newest session by filename stamp.
    _rd="$(rtk_data_dir)"
    [ -z "$_rd" ] && { warn "RTK_dev_for_cm-loc not found (set REPO_BASE)"; exit 1; }
    case "$TARGET" in
      rtk)       _suf=.csv ;;
      rtk-debug) _suf=.debug.log ;;
      *) warn "which? ./field-000-jobs.sh data rtk|rtk-debug"; exit 1 ;;
    esac
    _f="$(newest_rtk "$_rd" "$_suf")"
    [ -z "$_f" ] && { warn "no session data in $_rd — was rtk started with recording? look for 'Session recording:' in $LOGDIR/rtk.log"; exit 1; }
    ok "watching: $_f"
    ok "$(count_rtk "$_rd" "$_suf") session file(s) under $_rd · this one: $(du -h "$_f" | cut -f1)  (Ctrl-C to stop)"
    exec tail -f "$_f" ;;
  status)
    need_tmux; say "tmux sessions"; "$TMUX_BIN" ls 2>/dev/null || echo "  (none)"
    # [c] a deferred rx shows as 'running' in tmux — say it's actually WAITING
    # (only the capture binary waits; rtk/psd/files/beacon run from start)
    if "$TMUX_BIN" has-session -t rx 2>/dev/null; then
      _s="$(grep -E 'scheduled start at|woke at' "$LOGDIR/rx.log" 2>/dev/null | tail -1)"
      case "$_s" in *'scheduled start at'*) warn "rx is ARMED but NOT capturing yet — ${_s#*\] }" ;; esac
    fi
    say "logs in $LOGDIR"; ls -la "$LOGDIR" 2>/dev/null
    # [c] newest rtk session data pair + CSV row count
    _rd="$(rtk_data_dir)"; _csv=""; [ -n "$_rd" ] && _csv="$(newest_rtk "$_rd" .csv)"
    if [ -n "$_csv" ]; then
      say "newest rtk session data (in $_rd)"
      _rows=$(wc -l < "$_csv" | tr -d ' '); [ "$_rows" -gt 0 ] && _rows=$((_rows-1))
      ok "$(basename "$_csv")  ($_rows data rows)"
      _dbg="${_csv%.csv}.debug.log"
      [ -f "$_dbg" ] && ok "$(basename "$_dbg")  ($(du -h "$_dbg" | cut -f1))"
    fi ;;
  stop)
    need_tmux
    if [ -n "$TARGET" ]; then
      # [c] only the rx session owns the capture binary
      [ "$TARGET" = rx ] && { confirm_stop_capture || exit 1; }
      "$TMUX_BIN" kill-session -t "$TARGET" 2>/dev/null && ok "stopped $TARGET" || warn "no session $TARGET";
    else
      confirm_stop_capture || exit 1     # [c] declining aborts the whole stop — nothing is killed
      for s in rtk rx psd files beacon; do "$TMUX_BIN" kill-session -t "$s" 2>/dev/null && ok "stopped $s"; done; fi ;;
  *)
    # [c] print the whole header comment block (stops at the first non-# line,
    # so it survives header growth — the old fixed 2,30p range leaked code)
    awk 'NR==1{next} !/^#/{exit} {sub(/^# ?/,""); print}' "${BASH_SOURCE[0]}" ;;
esac
