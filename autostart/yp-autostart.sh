#!/usr/bin/env bash
# yp-autostart.sh — coordinated restart of yellowpeony (TP2 pair gb10-right head + gb10-left worker)
# after a watchdog/panic reboot. Run by yp-autostart.timer on gb10-right (the head). 2026-09-17.
#
#   ~/yp-autostart/intended   dsv41 | qwen38fn | off   (what should be serving)
#   ~/yp-autostart/lane       v035 (default) | default   qwen38fn launcher for fallback/GID relaunch:
#                             v035 -> ./start-v035.sh, default -> ./start.sh (.env IMAGE)
#   ~/yp-autostart/HOLD       present = do nothing (manual maintenance)
#   ~/yp-autostart/state      last decision, attempt counter, boot signature
#   ~/yp-autostart/yp-autostart.log
#
# DRYRUN=1 decides and logs, never acts, never writes state.
# Test fakes (refused unless DRYRUN=1):
#   YP_DIR, YP_FAKE_HEAD_STATE, YP_FAKE_WORKER_STATE (dsv41 containers),
#   YP_FAKE_FN_HEAD_STATE, YP_FAKE_FN_WORKER_STATE (vllm-fn),
#   YP_FAKE_PEER_BTIME (worker boot epoch), YP_FAKE_PEER_UNREACHABLE=1
#   YP_FAKE_FN_START_FAILS=1 (qwen38fn: simulate `docker start vllm-fn` not sticking,
#     to dry-run the ./start.sh --launch fallback added 2026-09-19)
#   state values: running | exited | missing
set -euo pipefail

DRYRUN="${DRYRUN:-0}"
for v in YP_DIR YP_FAKE_HEAD_STATE YP_FAKE_WORKER_STATE YP_FAKE_FN_HEAD_STATE YP_FAKE_FN_WORKER_STATE \
         YP_FAKE_PEER_BTIME YP_FAKE_PEER_UNREACHABLE YP_FAKE_FN_START_FAILS; do
    if [ -n "${!v:-}" ] && [ "$DRYRUN" != "1" ]; then
        echo "yp-autostart: refusing $v without DRYRUN=1" >&2
        exit 2
    fi
done

DIR="${YP_DIR:-$HOME/yp-autostart}"
LOG="$DIR/yp-autostart.log"
STATE="$DIR/state"
KIT="$HOME/dsv41-kit"
QWEN_KIT="$HOME/Qwen3.8-Flash-Next-Dual-DGX-Sparks"
WORKER=10.99.99.2
URL=http://127.0.0.1:8888/v1/models
MAX_ATTEMPTS=3
POLL_SECONDS=1500   # 25 min
FN_START_SETTLE=8   # qwen38fn: seconds to confirm `docker start vllm-fn` actually stuck
# qwen38fn lane switch (2026-12-13): the active lane is vLLM 0.35. `echo default > $DIR/lane`
# (or YP_QWEN_LANE=default) restores the old .env-IMAGE path via ./start.sh.
QWEN_LANE="${YP_QWEN_LANE:-$( { tr -d "[:space:]" <"$DIR/lane"; } 2>/dev/null || true)}"
case "${QWEN_LANE:-v035}" in
    v035) QWEN_LAUNCH=./start-v035.sh ;;
    default) QWEN_LAUNCH=./start.sh ;;
    *) echo "yp-autostart: unknown lane '$QWEN_LANE' (v035|default)" >&2; exit 2 ;;
esac
SECRET_RE='TOKEN|KEY|SECRET|PASS|CRED|AUTH'
tag=""; [ "$DRYRUN" = "1" ] && tag="DRYRUN "

log() { echo "$(date '+%F %T%z') ${tag}$*" >>"$LOG"; }
wssh() { ssh -T -o BatchMode=yes -o ConnectTimeout=5 "$WORKER" "$@"; }

state_get() { # key default
    local v
    v=$(grep -m1 "^$1=" "$STATE" 2>/dev/null | cut -d= -f2- || true)
    echo "${v:-$2}"
}
state_put() { # key=value ...
    [ "$DRYRUN" = "1" ] && return 0
    local tmp="$STATE.tmp" kv
    cp "$STATE" "$tmp" 2>/dev/null || : >"$tmp"
    for kv in "$@"; do
        grep -v "^${kv%%=*}=" "$tmp" >"$tmp.2" || true
        echo "$kv" >>"$tmp.2"
        mv "$tmp.2" "$tmp"
    done
    grep -v '^updated=' "$tmp" >"$tmp.2" || true
    echo "updated=$(date '+%F %T%z')" >>"$tmp.2"
    mv "$tmp.2" "$STATE"; rm -f "$tmp"
}

exec 9>"$DIR/.lock"
flock -n 9 || exit 0   # a previous run (possibly a 25-min recovery) is still going

# ---- 1. mode ---------------------------------------------------------------
if [ -e "$DIR/HOLD" ]; then log "HOLD present, no action"; exit 0; fi
intended=$(tr -d '[:space:]' <"$DIR/intended" 2>/dev/null || true)
case "$intended" in
    off) log "intended=off, no action"; exit 0 ;;
    dsv41|qwen38fn) ;;
    *) log "intended='${intended}' invalid or missing (want dsv41|qwen38fn|off), no action"; exit 0 ;;
esac

# ---- 2. both nodes up ------------------------------------------------------
if ! docker info >/dev/null 2>&1; then log "local docker not up, waiting"; exit 0; fi
if [ "${YP_FAKE_PEER_UNREACHABLE:-0}" = "1" ] || ! wssh true >/dev/null 2>&1; then
    log "waiting for peer ($WORKER unreachable)"; exit 0
fi
# ponytail: a start.sh/stop.sh already running = a human (or the kit) is mid-operation; stay out.
if pgrep -f '(^|[ /])(start|start-fp8|start-v030|start-v035|start-tp1|stop)\.sh( |$)' >/dev/null 2>&1; then
    log "a start.sh/stop.sh is running on the head, no action"; exit 0
fi

# ---- 3. evidence -------------------------------------------------------------
# prints "<running|exited|missing> <StartedAt epoch or 0>"
cstate_local() {
    local out
    if ! out=$(docker inspect -f '{{.State.Running}} {{.State.StartedAt}}' "$1" 2>/dev/null); then
        echo "missing 0"; return
    fi
    local r=${out%% *} s=${out#* }
    [ "$r" = true ] && r=running || r=exited
    echo "$r $(date -d "$s" +%s 2>/dev/null || echo 0)"
}
head_btime=$(awk '/^btime/{print $2}' /proc/stat)

# One ssh call for everything on the worker; the OK sentinel separates "container missing" from "ssh failed".
remote=$(wssh "echo OK; awk '/^btime/{print \$2}' /proc/stat;
  for c in dsv41-exl3-worker vllm-fn; do
    docker inspect -f '{{.State.Running}} {{.State.StartedAt}}' \$c 2>/dev/null | grep . || echo 'missing 0'  # docker 29 prints a blank line for a missing object
  done" 2>/dev/null || true)
if [ "$(sed -n 1p <<<"$remote")" != OK ]; then log "worker query failed mid-run, waiting"; exit 0; fi
worker_btime=$(sed -n 2p <<<"$remote")
norm_remote() { # "true 2026-..." -> "running <epoch>"
    local r=${1%% *} s=${1#* }
    case "$r" in true) r=running ;; missing) echo "missing 0"; return ;; *) r=exited ;; esac
    echo "$r $(date -d "$s" +%s 2>/dev/null || echo 0)"
}
w_dsv=$(norm_remote "$(sed -n 3p <<<"$remote")")
w_fn=$(norm_remote "$(sed -n 4p <<<"$remote")")
h_dsv=$(cstate_local dsv41-exl3-head)
h_fn=$(cstate_local vllm-fn)

fake() { # current "state epoch", fake state -> keep epoch unless missing
    [ -z "$2" ] && { echo "$1"; return; }
    [ "$2" = missing ] && { echo "missing 0"; return; }
    echo "$2 ${1#* }"
}
h_dsv=$(fake "$h_dsv" "${YP_FAKE_HEAD_STATE:-}")
w_dsv=$(fake "$w_dsv" "${YP_FAKE_WORKER_STATE:-}")
h_fn=$(fake "$h_fn" "${YP_FAKE_FN_HEAD_STATE:-}")
w_fn=$(fake "$w_fn" "${YP_FAKE_FN_WORKER_STATE:-}")
worker_btime="${YP_FAKE_PEER_BTIME:-$worker_btime}"

# attempts are per boot signature: either node rebooting starts a fresh budget
bootsig="$head_btime/$worker_btime"
if [ "$(state_get bootsig '')" != "$bootsig" ]; then
    [ "$DRYRUN" = "1" ] || log "new boot signature $bootsig (was $(state_get bootsig none)), attempts reset"
    state_put "bootsig=$bootsig" "attempts=0"
fi
attempts=$(state_get attempts 0)
[ "$(state_get bootsig '')" = "$bootsig" ] || attempts=0

case "$intended" in
    dsv41)    H="$h_dsv"; W="$w_dsv"; hn=dsv41-exl3-head; wn=dsv41-exl3-worker ;;
    qwen38fn) H="$h_fn";  W="$w_fn";  hn=vllm-fn;         wn=vllm-fn ;;
esac
hs=${H%% *}; ht=${H#* }; ws=${W%% *}; wt=${W#* }
log "check intended=$intended head:$hn=$hs(start $ht) worker:$wn=$ws(start $wt) btime head=$head_btime worker=$worker_btime attempts=$attempts"

reason=""
[ "$hs" != running ] && reason="head $hn $hs"
[ "$ws" != running ] && reason="${reason:+$reason; }worker $wn $ws"
if [ -z "$reason" ] && { [ "$ht" -le 0 ] || [ "$wt" -le 0 ] || [ -z "$worker_btime" ]; }; then
    log "cannot parse StartedAt/btime (head start=$ht worker start=$wt worker btime=$worker_btime), no action"
    exit 0
fi
if [ -z "$reason" ]; then
    # both running: a node that booted after the other side's container started means that
    # container is running against a dead peer (hung on NCCL)
    [ "$worker_btime" -gt "$ht" ] && reason="worker rebooted ($worker_btime) after head $hn started ($ht)"
    [ "$head_btime" -gt "$wt" ] && reason="${reason:+$reason; }head rebooted ($head_btime) after worker $wn started ($wt)"
    [ "$head_btime" -gt "$ht" ] && reason="${reason:+$reason; }head $hn start predates head boot"
    [ "$worker_btime" -gt "$wt" ] && reason="${reason:+$reason; }worker $wn start predates worker boot"
fi

if [ -z "$reason" ]; then
    # ponytail: hung-but-running is logged only (v1). Acting on it = a restart on a slow 400k prefill.
    if curl -fsS -m 10 "$URL" >/dev/null 2>&1; then
        state_put "models_fail=0" "last=healthy"
        log "healthy, no action"
    else
        n=$(( $(state_get models_fail 0) + 1 ))
        state_put "models_fail=$n" "last=healthy-containers-models-unreachable"
        if [ "$n" -ge 3 ]; then
            log "WARN containers running but $URL unreachable for $n consecutive runs (v1: log only, no action)"
        else
            log "containers running, $URL unreachable ($n consecutive), no action"
        fi
    fi
    exit 0
fi

log "NEEDS_RECOVERY: $reason"
if [ "$attempts" -ge "$MAX_ATTEMPTS" ]; then
    state_put "last=GAVE_UP ($reason)"
    log "GAVE_UP: $attempts/$MAX_ATTEMPTS attempts used for boot $bootsig; set HOLD, fix by hand, then rm HOLD (or reboot resets)"
    exit 0
fi

# ---- 4. recovery ---------------------------------------------------------------
filt() { grep -avE "$SECRET_RE" >>"$LOG" || true; }

if [ "$intended" = dsv41 ]; then
    if [ "${h_fn%% *}" = running ] || [ "${w_fn%% *}" = running ]; then
        state_put "last=CONFLICT vllm-fn running while intended=dsv41"
        log "CONFLICT: vllm-fn running (head=${h_fn%% *} worker=${w_fn%% *}) but intended=dsv41; not touching vllm-fn, no action. Fix intended or stop vllm-fn by hand."
        exit 0
    fi
    if [ "$DRYRUN" = "1" ]; then
        log "would run: cd $KIT && ./start.sh stop; then the ctx400 launch (attempt $((attempts + 1))/$MAX_ATTEMPTS)"
        exit 0
    fi
    state_put "attempts=$((attempts + 1))" "last=RECOVERING dsv41 attempt $((attempts + 1)) ($reason)"
    cd "$KIT"
    # the kit's stop kills the PID in logs/memguard-head.pid; after a head reboot that PID is stale
    # and may belong to an unrelated process — set it aside (kept, not deleted).
    pf="$KIT/logs/memguard-head.pid"
    if [ -f "$pf" ] && [ "$(stat -c %Y "$pf")" -lt "$head_btime" ]; then
        mv "$pf" "$pf.stale-$(date +%Y%m%d-%H%M%S)"
        log "moved stale memguard-head.pid (predates head boot) aside"
    fi
    log "ACTION kit stop (removes dsv41-exl3-head/-worker only)"
    ./start.sh stop 2>&1 | filt || true
    log "ACTION kit launch (ctx400 command, attempt $((attempts + 1))/$MAX_ATTEMPTS)"
    set +e
    env EXL3_OVERLAY_HOST=/home/motochan/dsv41-hook-build/exl3.py ABLIT=1 ABLIT_ALPHA=3.5 ABLIT_PARAMS=/opt/dsv41/wob_hook_params.npz IMAGE=dsv41-flash-exl3:rank1-hook SKIP_PULL=1 SKIP_BUILD=1 SKIP_SHIP=1 SKIP_SYNC=1 TAIL=0 ./start.sh 2>&1 | filt
    rc=${PIPESTATUS[0]}
    set -e
    log "kit launch exit $rc"
else
    if [ "$DRYRUN" = "1" ]; then
        if [ "${YP_FAKE_FN_START_FAILS:-0}" = "1" ]; then
            log "would run: docker start vllm-fn on worker/head; simulated non-stick after ${FN_START_SETTLE}s -> would fall back to (cd $QWEN_KIT && $QWEN_LAUNCH --launch), re-checking HOLD/intended first (attempt $((attempts + 1))/$MAX_ATTEMPTS)"
        else
            log "would run: kit stop (dsv41 only) if any dsv41 container exists; docker start vllm-fn on worker, then head (attempt $((attempts + 1))/$MAX_ATTEMPTS)"
        fi
        exit 0
    fi
    state_put "attempts=$((attempts + 1))" "last=RECOVERING qwen38fn attempt $((attempts + 1)) ($reason)"
    if [ "${h_dsv%% *}" != missing ] || [ "${w_dsv%% *}" != missing ]; then
        log "ACTION kit stop (dsv41 containers present: head=${h_dsv%% *} worker=${w_dsv%% *})"
        (cd "$KIT" && ./start.sh stop 2>&1 | filt) || true
    fi
    # vllm-fn is a fixed container (RestartPolicy no, AutoRemove false): start = docker start.
    # Order per Qwen README/start.sh: worker (rank 1) first, then head (rank 0).
    [ "${w_fn%% *}" = running ] && { log "ACTION docker stop vllm-fn on worker (stale rank vs rebooted peer)"; wssh "docker stop vllm-fn" 2>&1 | filt || true; }
    [ "${h_fn%% *}" = running ] && { log "ACTION docker stop vllm-fn on head (stale rank vs rebooted peer)"; docker stop vllm-fn 2>&1 | filt || true; }
    # ---- GID guard (2026-12-13): containers bake NCCL_IB_GID_INDEX; a RoCE flap can move the
    # RoCEv2 IPv4 GID (5 -> 6). Wait for the fabric peer, then make each box's GID match the
    # baked index (reseat IP, containers are stopped now); if that fails, relaunch with the
    # detected index instead of `docker start`.
    gid_force_launch=false; gid_new=""
    for _ in $(seq 1 24); do ping -c1 -W2 "$WORKER" >/dev/null 2>&1 && break; sleep 5; done
    ping -c1 -W2 "$WORKER" >/dev/null 2>&1 || log "WARN fabric peer $WORKER not pingable after 120s, continuing"
    w_want=$(wssh "docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' vllm-fn 2>/dev/null | sed -n 's/^NCCL_IB_GID_INDEX=//p'" 2>/dev/null || true)
    h_want=$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' vllm-fn 2>/dev/null | sed -n 's/^NCCL_IB_GID_INDEX=//p' || true)
    w_gid=$(wssh "~/bin/gb10-gid.sh ensure ${w_want:-5}" 2>/dev/null) || gid_force_launch=true
    h_gid=$("$HOME/bin/gb10-gid.sh" ensure "${h_want:-5}" 2>/dev/null) || gid_force_launch=true
    log "GID guard: worker baked=${w_want:-?} now=${w_gid:-?}; head baked=${h_want:-?} now=${h_gid:-?}; force_launch=$gid_force_launch"
    if $gid_force_launch && [ -n "$w_gid" ] && [ "$w_gid" = "$h_gid" ] && [ "$w_gid" != none ]; then
        gid_new=$w_gid
    elif $gid_force_launch; then
        log "GID guard: worker/head indices differ or missing ($w_gid/$h_gid); trying docker start anyway"
        gid_force_launch=false
    fi
    if $gid_force_launch; then
        log "ACTION GID relaunch: (cd $QWEN_KIT && IB_GID_INDEX_OVERRIDE=$gid_new $QWEN_LAUNCH --launch)"
        set +e
        (cd "$QWEN_KIT" && IB_GID_INDEX_OVERRIDE=$gid_new $QWEN_LAUNCH --launch 2>&1 | filt)
        rc=${PIPESTATUS[0]}
        set -e
        log "GID relaunch exit $rc"
    else
    log "ACTION docker start vllm-fn on worker"
    wssh "docker start vllm-fn" 2>&1 | filt || true
    sleep "$FN_START_SETTLE"
    fn_stuck=true
    if [ "${YP_FAKE_FN_START_FAILS:-0}" = "1" ] || [ "$(wssh "docker inspect -f '{{.State.Running}}' vllm-fn" 2>/dev/null || echo false)" != true ]; then
        fn_stuck=false
    fi
    if $fn_stuck; then
        log "ACTION docker start vllm-fn on head"
        docker start vllm-fn 2>&1 | filt || true
        sleep "$FN_START_SETTLE"
        [ "$(docker inspect -f '{{.State.Running}}' vllm-fn 2>/dev/null || echo false)" = true ] || fn_stuck=false
    fi
    if ! $fn_stuck; then
        # `docker start` failed or exited within FN_START_SETTLE seconds (most likely the
        # container predates a fix and still points at wiped /tmp files). Re-check HOLD and
        # intended right before the fallback launch, since a human may have intervened while
        # this run was sleeping/stopping containers above.
        # Cooldown against looping: this fallback only runs inside a recovery attempt already
        # gated by MAX_ATTEMPTS/bootsig (line ~173) and the flock above serialises runs, so a
        # stuck fallback can retry at most MAX_ATTEMPTS times per boot before GAVE_UP+HOLD.
        if [ -e "$DIR/HOLD" ]; then
            log "docker start did not stick; HOLD appeared mid-recovery, aborting fallback launch"
        elif [ "$(tr -d '[:space:]' <"$DIR/intended" 2>/dev/null || true)" != qwen38fn ]; then
            log "docker start did not stick; intended changed mid-recovery, aborting fallback launch"
        else
            log "ACTION fallback: docker start vllm-fn did not stick, running (cd $QWEN_KIT && $QWEN_LAUNCH --launch)"
            # start.sh itself does `docker rm -f vllm-fn` on both nodes before launching, no need to duplicate here.
            set +e
            (cd "$QWEN_KIT" && IB_GID_INDEX_OVERRIDE=$("$HOME/bin/gb10-gid.sh" detect 2>/dev/null) $QWEN_LAUNCH --launch 2>&1 | filt)
            rc=${PIPESTATUS[0]}
            set -e
            log "fallback launch exit $rc"
        fi
    fi
    fi
fi

# ---- 5. wait for the API -----------------------------------------------------------
deadline=$(( $(date +%s) + POLL_SECONDS ))
while [ "$(date +%s)" -lt "$deadline" ]; do
    if out=$(curl -fsS -m 10 "$URL" 2>/dev/null); then
        served=$(jq -r '[.data[] | "\(.id) \(.max_model_len)"] | join(", ")' <<<"$out" 2>/dev/null || echo "?")
        state_put "last=OK $intended recovered: $served" "models_fail=0"
        log "OK: serving $served"
        exit 0
    fi
    if [ "$(docker inspect -f '{{.State.Running}}' vllm-fn 2>/dev/null || echo false)" != true ] &&
       docker logs --tail 200 vllm-fn 2>&1 | grep -qE 'ibv_modify_qp|NCCL error|ncclInternalError|ncclSystemError'; then
        state_put "last=FAILED $intended attempt $((attempts + 1)): NCCL init error, next timer run re-checks GID"
        log "FAILED: head vllm-fn exited with NCCL error (attempt $((attempts + 1))/$MAX_ATTEMPTS); next run re-runs the GID guard"
        exit 1
    fi
    sleep 20
done
state_put "last=FAILED $intended attempt $((attempts + 1)): $URL not up after ${POLL_SECONDS}s"
log "FAILED: $URL not up after ${POLL_SECONDS}s (attempt $((attempts + 1))/$MAX_ATTEMPTS)"
exit 1
