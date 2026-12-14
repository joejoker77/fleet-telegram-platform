#!/usr/bin/env bash
# M3.0 — user runtime entrypoint. Faithful port of /usr/local/bin/claude-tg-launcher
# adapted for the container: launches `claude` with the official Telegram plugin
# channel (no plugin patch) in a supervised tmux session, seeds prior-session
# context, and runs code-server. Differences from the host launcher:
#   - model/secret egress env (HTTPS_PROXY + onecli CA) is provided by the pod
#     wrapper (claude-pod-run) for the cl-net path; we PRESERVE it so the bot's
#     .env can't clobber it with the host-loopback proxy.
#   - HOME/uid come from the container (--user + -e HOME).
set -u

USER_NAME="$(basename "$HOME")"
export TELEGRAM_STATE_DIR="${TELEGRAM_STATE_DIR:-$HOME/.claude/channels/telegram-$USER_NAME}"
export TMUX_TMPDIR="$HOME/.claude"
mkdir -p "$TMUX_TMPDIR"
SESSION="claude"

# Clear any stale bot.pid LEFT BY A PREVIOUS POD. $TELEGRAM_STATE_DIR lives on the
# mounted ~/.claude volume, so the plugin's pidfile survives a pod restart — its
# PID is meaningless in this fresh PID namespace and could even collide with an
# unrelated live process, falsely telling the liveness-watchdog (below) that the
# channel is already up. The plugin rewrites it the moment it starts polling, so
# clearing it now (BEFORE launching claude) is safe and gives the watchdog a clean
# slate. Must happen pre-launch — never delete a pidfile the new plugin just wrote.
rm -f "$TELEGRAM_STATE_DIR/bot.pid"

# best-effort audit: runtime started
AUDIT_SOCK="${AUDIT_SOCKET:-/run/audit/collector.sock}"
[ -S "$AUDIT_SOCK" ] && printf '%s\n' \
  "{\"userId\":null,\"kind\":\"runtime.start\",\"actor\":\"$USER_NAME\",\"payload\":{}}" \
  | timeout 2 socat - "UNIX-CONNECT:$AUDIT_SOCK" 2>/dev/null || true

# Source the tenant's bot env (TELEGRAM_BOT_TOKEN, etc.) WITHOUT letting it
# override the egress proxy/CA the wrapper set for the cl-net path.
_HP="${HTTPS_PROXY:-}"; _NP="${NO_PROXY:-}"; _CA="${NODE_EXTRA_CA_CERTS:-}"
if [ -f "$TELEGRAM_STATE_DIR/.env" ]; then
  set -a; . "$TELEGRAM_STATE_DIR/.env"; set +a
fi
if [ -n "$_HP" ]; then
  export HTTPS_PROXY="$_HP" HTTP_PROXY="$_HP" NO_PROXY="$_NP"
  export NODE_EXTRA_CA_CERTS="$_CA" SSL_CERT_FILE="$_CA" REQUESTS_CA_BUNDLE="$_CA" CURL_CA_BUNDLE="$_CA"
fi

# web-IDE (code-server) REMOVED for the firm build — Telegram-only, no public web
# surface. The code-server launch used to live here; it's intentionally gone so the
# pod runs no IDE. (code-server may still be present in the image; it is simply never
# started. Optional further image trim: drop it from the Containerfile.)

# Ensure a workspace dir is trusted in ~/.claude.json, else Claude Code
# stops at the per-project trust prompt ("Is this a project you trust?") and hangs
# the non-interactive pane (no session -> no plugin). Per-project, keyed by path:
# a seeded .claude.json only trusts the donor's workspace, so a tenant whose path
# differs (e.g. the m3smoke test tenant) re-prompts. Idempotent: writes only on a
# real change, so it's a no-op when the path is already trusted (the live cutover).
# M5.7: factored into a function — every session dir we launch into must be
# trusted the same way (a new project dir would otherwise hang the pane).
trust_workdir() {
  CJ="$HOME/.claude.json" WORKDIR="$1" python3 - <<'PY' 2>/dev/null || true
import json, os
p, work = os.environ["CJ"], os.environ["WORKDIR"]
try:
    d = json.load(open(p))
except Exception:
    d = {}
before = json.dumps(d, sort_keys=True)
d.setdefault("hasCompletedOnboarding", True)
d.setdefault("trustDialogAccepted", True)
proj = d.setdefault("projects", {}).setdefault(work, {})
proj["hasTrustDialogAccepted"] = True
proj["hasCompletedProjectOnboarding"] = True
if json.dumps(d, sort_keys=True) != before:
    # Write IN-PLACE. ~/.claude.json is a bind-mounted file; os.replace()/rename()
    # ONTO a mount point fails with EBUSY (the write then silently no-ops, leaving
    # the donor's trusted paths only -> Claude re-prompts -> crash loop). Truncating
    # and writing the mounted inode itself is allowed even under --read-only.
    with open(p, "w") as f:
        json.dump(d, f, indent=2)
PY
}

# M4.1 — seed shellfirm per-user state. ~/.config IS a mounted volume (claude-pod-run
# mounts it precisely for this block — the rootfs is --read-only, so any $HOME path the
# entrypoint writes must be a volume; 2026-06-10 incident: missing mount → mkdir died on
# the RO overlay and the whole pod failed to start). Seed it here (idempotent).
# The PreToolUse hook (/usr/local/bin/shellfirm-bot-wrapper) is already wired in the
# tenant's mounted ~/.claude/settings.json; this just makes the binary's config sane:
#   - agent mode (auto-deny High, no interactive prompt that would hang the pane)
#   - disable the built-in `fs` group (too aggressive for an AI agent on its own files)
#   - ensure the cwd-loaded policy exists at ~/work/.shellfirm.yaml (shellfirm reads
#     .shellfirm.yaml from the working dir; bot cwd is $HOME/work)
# Degrade, don't die: if the mount is absent the seed is skipped with a loud warning —
# shellfirm falls back to defaults; a missing nicety must not take the tenant down.
if command -v shellfirm >/dev/null 2>&1 && mkdir -p "$HOME/.config/shellfirm" 2>/dev/null; then
  if [ ! -f "$HOME/.config/shellfirm/settings.yaml" ]; then
    cat > "$HOME/.config/shellfirm/settings.yaml" <<'SFEOF'
# shellfirm settings — bot agent mode (seeded by runtime entrypoint)
agent:
  auto_deny_severity: High
audit_enabled: true
blast_radius: true
SFEOF
  fi
  shellfirm config groups --disable fs >/dev/null 2>&1 || true
  if [ -d "$HOME/work" ] && [ ! -f "$HOME/work/.shellfirm.yaml" ] && [ -f /etc/shellfirm/policy.yaml ]; then
    cp /etc/shellfirm/policy.yaml "$HOME/work/.shellfirm.yaml" 2>/dev/null || true
  fi
elif command -v shellfirm >/dev/null 2>&1; then
  echo "WARN: ~/.config not writable (volume missing?) — shellfirm seed skipped, running with defaults" >&2
fi

# Claude + official Telegram plugin channel (no patch), or remote-only if opted out.
REMOTE_CONTROL_NAME="${REMOTE_CONTROL_NAME:-$USER_NAME-main}"

# Automatic model fallback. The model is pinned (unset => Claude Code silently uses Sonnet),
# but pinning one exact version means the day it stops being usable EVERY tenant goes mute at
# once — which is exactly what happened when the pinned fable-5 started answering
# "requires usage credits". A fallback chain keeps a tenant answering on the next model in the
# list instead. Comma-separated, tried in order; set per deployment from the host, so changing
# it needs no image rebuild.
FALLBACK_ARG=""
[ -n "${CLAUDE_FALLBACK_MODEL:-}" ] && FALLBACK_ARG=" --fallback-model $CLAUDE_FALLBACK_MODEL"

if [ "${DISABLE_TELEGRAM_CHANNEL:-0}" = "1" ]; then
  CLAUDE_CMD="/usr/bin/claude --remote-control $REMOTE_CONTROL_NAME$FALLBACK_ARG"
else
  CLAUDE_CMD="/usr/bin/claude --channels plugin:telegram@claude-plugins-official --remote-control $REMOTE_CONTROL_NAME$FALLBACK_ARG"
fi

# ── M5.7 named sessions/projects (docs/M5.7-sessions-design.md) ──────────────
# A session = a project dir (~/work = "default", else ~/work/projects/<name>) +
# its per-cwd claude conversation. Exactly ONE claude runs (telegram singleton);
# switching respawns the pane in the new dir. Control files live on the mounted
# ~/.claude volume; cp-api / session-ctl write the request, WE (the supervisor)
# execute it and write the result — single writer per file, no races.
RUN_DIR="$HOME/.claude/run"
mkdir -p "$RUN_DIR"
SWITCH_REQ="$RUN_DIR/session-switch.json"
SWITCH_RES="$RUN_DIR/session-switch.result.json"
ACTIVE_FILE="$RUN_DIR/active-session"
# M5.8 checkpoint/rewind requests share the supervisor-executor pattern but use
# their OWN request/result pair so they can't race the switch contract.
TASK_REQ="$RUN_DIR/session-task.json"
TASK_RES="$RUN_DIR/session-task.result.json"
# M8.1 marketplace publish: cp-api writes a job here (it lacks the GitHub PAT —
# the token is injected by THIS pod's egress proxy), the supervisor runs the
# pod-side registry-publish helper and writes the result. Own request/result
# pair so it can't race the switch/checkpoint contracts.
REGISTRY_REQ="$RUN_DIR/registry-task.json"
REGISTRY_RES="$RUN_DIR/registry-task.result.json"
# M6.5 integration notices: cp-api leaves a single [SYSTEM] line here when the
# user comes back from signing in to an external service, so the assistant hears
# about it instead of waiting to be told again. No result file — nobody polls it.
INJECT_REQ="$RUN_DIR/session-inject.json"
INJECT_TTL=1800   # older than this and the news is no longer worth delivering
# a request that survived a pod restart is stale — never execute it blind
rm -f "$SWITCH_REQ" "$SWITCH_RES" "$TASK_REQ" "$TASK_RES" "$REGISTRY_REQ" "$REGISTRY_RES"
# INJECT_REQ is deliberately NOT cleared here: unlike the requests above it
# changes nothing, and a notice that landed while the pod was restarting is
# still worth handing over. The TTL, not the restart, decides.

session_dir() { # name → absolute dir on stdout; empty = invalid name
  case "$1" in
    default) echo "$HOME/work" ;;
    *) printf '%s' "$1" | grep -Eq '^[a-z0-9][a-z0-9-]{0,31}$' \
         && echo "$HOME/work/projects/$1" ;;
  esac
}

resume_flag() { # dir → "--continue" iff a prior conversation exists for this cwd
  # Claude Code keeps per-project state under ~/.claude/projects/<path-slug>
  # (slug = path with / and . mapped to -). `claude --continue` with NO prior
  # conversation exits immediately → dead pane → supervisor restart loop, so
  # the flag is added only when there is something to continue.
  local slug
  slug=$(printf '%s' "$1" | tr '/.' '--')
  if ls "$HOME/.claude/projects/$slug"/*.jsonl >/dev/null 2>&1; then
    echo "--continue"
  fi
}

# Seed per-project MCP approvals for a session dir. Claude discovers
# ~/work/.mcp.json from subdirs too, but the approval (enabledMcpjsonServers)
# is per-project in <dir>/.claude/settings.local.json — without it a FRESH
# session blocks forever on the interactive "New MCP server found" dialog:
# the telegram plugin never starts, the bot is mute, and the liveness watchdog
# restarts the whole pod (2026-06-11 incident; the restore-seed's Enter then
# answered the dialog by accident). The servers in ~/work/.mcp.json are
# platform-vetted (M5.5 gate), so a new session dir inherits the same approval.
seed_mcp_approvals() { # $1 = session dir
  local dir="$1" src="$HOME/work/.claude/settings.local.json"
  [ "$dir" = "$HOME/work" ] && return 0
  [ -f "$src" ] || return 0
  [ -f "$dir/.claude/settings.local.json" ] && return 0
  mkdir -p "$dir/.claude" 2>/dev/null || return 0
  SRC="$src" DST="$dir/.claude/settings.local.json" python3 - <<'PY' 2>/dev/null || true
import json, os
try: s = json.load(open(os.environ["SRC"]))
except Exception: s = {}
out = {k: s[k] for k in ("enableAllProjectMcpServers", "enabledMcpjsonServers") if k in s}
if out:
    with open(os.environ["DST"], "w") as f:
        json.dump(out, f, indent=2)
PY
}

# ── M5.8 checkpoints / rewind (docs/M5.8-checkpoints-design.md) ──────────────
# Checkpoint = shadow-git commit of the session dir + a copy of its newest
# conversation jsonl. Native Claude file-history only tracks Edit/Write tool
# edits — bash-driven changes are invisible to it — hence platform snapshots.
# The supervisor is the SOLE executor (single writer of index.json, files stay
# tenant-owned); cp-api/session-ctl only write request files.
CKPT_ROOT="$HOME/.claude/checkpoints"
CKPT_CAP="${CHECKPOINT_CAP:-20}"

conv_latest() { # $1 = session dir → newest conversation jsonl path (or empty)
  local slug
  slug=$(printf '%s' "$1" | tr '/.' '--')
  ls -t "$HOME/.claude/projects/$slug"/*.jsonl 2>/dev/null | head -1
}

ckpt_git() { # $1 = session name, rest = git args (shadow repo, session worktree)
  local name="$1"; shift
  git --git-dir="$CKPT_ROOT/$name/repo.git" --work-tree="$(session_dir "$name")" \
      -c user.name=checkpoint -c user.email=checkpoint@platform "$@"
}

checkpoint_create() { # $1=name $2=label $3=auto(0|1) → checkpoint id on stdout
  local name="$1" label="$2" auto="${3:-0}" dir base conv id commit
  dir=$(session_dir "$name")
  [ -n "$dir" ] && [ -d "$dir" ] || return 1
  base="$CKPT_ROOT/$name"
  mkdir -p "$base/conv"
  if [ ! -d "$base/repo.git" ]; then
    git init -q --bare "$base/repo.git" || return 1
    # ignored junk never enters snapshots; nested git repos become gitlinks
    # (their working files are protected by their OWN git, not the checkpoint)
    printf '%s\n' '.trash/' 'node_modules/' 'dist/' '.venv/' '.cache/' \
      '__pycache__/' '*.log' > "$base/exclude"
    ckpt_git "$name" config core.excludesFile "$base/exclude"
  fi
  ckpt_git "$name" add -A . >/dev/null 2>&1 || return 1
  ckpt_git "$name" commit -q --allow-empty -m "$label" >/dev/null 2>&1 || return 1
  commit=$(ckpt_git "$name" rev-parse HEAD) || return 1
  id="$(date -u +%Y%m%dT%H%M%SZ)-$RANDOM"
  conv=$(conv_latest "$dir")
  [ -n "$conv" ] && cp "$conv" "$base/conv/$id.jsonl" 2>/dev/null
  CKPT_BASE="$base" CKPT_ID="$id" CKPT_LABEL="$label" CKPT_COMMIT="$commit" \
    CKPT_AUTO="$auto" CKPT_CONV="${conv:+$(basename "$conv")}" CAP="$CKPT_CAP" \
    python3 - <<'PY' || return 1
import json, os, time
base = os.environ["CKPT_BASE"]; idx = os.path.join(base, "index.json")
try: arr = json.load(open(idx))
except Exception: arr = []
arr.append({
    "id": os.environ["CKPT_ID"], "label": os.environ["CKPT_LABEL"],
    "ts": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
    "commit": os.environ["CKPT_COMMIT"], "auto": os.environ["CKPT_AUTO"] == "1",
    "convSource": os.environ.get("CKPT_CONV") or None,
})
cap = int(os.environ.get("CAP") or 20)
def drop(victim):
    arr.remove(victim)
    try: os.remove(os.path.join(base, "conv", victim["id"] + ".jsonl"))
    except OSError: pass
# retention: oldest AUTO checkpoints go first; manual ones live up to 2*cap
while len(arr) > cap:
    autos = [c for c in arr if c.get("auto")]
    if not autos: break
    drop(autos[0])
while len(arr) > 2 * cap:
    drop(arr[0])
tmp = idx + ".tmp"
json.dump(arr, open(tmp, "w"), indent=1)
os.replace(tmp, idx)
PY
  ckpt_git "$name" gc --auto -q 2>/dev/null || true
  echo "$id"
}

ckpt_lookup() { # $1=name $2=ckpt-id $3=field → value on stdout (empty = not found)
  CKPT_BASE="$CKPT_ROOT/$1" CKPT_ID="$2" FIELD="$3" python3 - <<'PY' 2>/dev/null
import json, os
try: arr = json.load(open(os.path.join(os.environ["CKPT_BASE"], "index.json")))
except Exception: arr = []
for c in arr:
    if c["id"] == os.environ["CKPT_ID"]:
        v = c.get(os.environ["FIELD"])
        print(v if v is not None else "")
        break
PY
}

checkpoint_rewind() { # $1=name $2=ckpt-id → 0 ok; error message on stdout on failure
  local name="$1" cid="$2" dir base commit conv_src slug was_active=0
  dir=$(session_dir "$name")
  [ -n "$dir" ] && [ -d "$dir" ] || { echo "no such session"; return 1; }
  base="$CKPT_ROOT/$name"
  commit=$(ckpt_lookup "$name" "$cid" commit)
  [ -n "$commit" ] || { echo "no such checkpoint"; return 1; }
  # the rewind itself must always be undoable — snapshot BEFORE touching anything
  checkpoint_create "$name" "auto: before rewind" 1 >/dev/null \
    || { echo "pre-rewind checkpoint failed"; return 1; }
  [ "$(cat "$ACTIVE_FILE" 2>/dev/null || echo default)" = "$name" ] && was_active=1
  if [ "$was_active" = 1 ]; then
    # park the pane first so the dying claude can't append to the jsonl or
    # write files AFTER we restore them (respawn-window kills synchronously)
    tmux respawn-window -k -t "${SESSION}:0" "sleep 600" 2>/dev/null || true
    set_session_state "$name" starting
  fi
  ckpt_git "$name" reset -q --hard "$commit" 2>/dev/null \
    || { [ "$was_active" = 1 ] && launch_claude "$dir" switch && arm_readiness_watch "$name"; echo "git reset failed"; return 1; }
  # untracked files born after the checkpoint go too (the pre-rewind snapshot
  # keeps them); ignored junk (node_modules, .trash…) is untouched (no -x)
  ckpt_git "$name" clean -qfd 2>/dev/null || true
  # conversation: put the snapshot back over its source file and make it the
  # newest jsonl so --continue resumes exactly this fork
  conv_src=$(ckpt_lookup "$name" "$cid" convSource)
  if [ -f "$base/conv/$cid.jsonl" ] && [ -n "$conv_src" ]; then
    slug=$(printf '%s' "$dir" | tr '/.' '--')
    mkdir -p "$HOME/.claude/projects/$slug"
    cp "$base/conv/$cid.jsonl" "$HOME/.claude/projects/$slug/$conv_src" \
      && touch "$HOME/.claude/projects/$slug/$conv_src"
  fi
  if [ "$was_active" = 1 ]; then
    launch_claude "$dir" switch
    arm_readiness_watch "$name"
  fi
  return 0
}

# The supervisor executes a pending checkpoint/rewind/delete task (same
# contract as process_switch_request: validated, atomic result file).
process_task_request() {
  [ -f "$TASK_REQ" ] || return 0
  local req id action name label checkpoint cid out res
  req=$(cat "$TASK_REQ" 2>/dev/null); rm -f "$TASK_REQ"
  eval "$(printf '%s' "$req" | python3 -c 'import json,sys,shlex
try: d=json.load(sys.stdin)
except Exception: d={}
for k in ("id","action","name","label","checkpoint"):
    v=str(d.get(k,"") or "")
    print(f"{k}={shlex.quote(v)}") ' 2>/dev/null)"
  cid="$checkpoint"
  task_res() { # $1 = json payload
    printf '%s\n' "$1" > "$TASK_RES.tmp" && mv "$TASK_RES.tmp" "$TASK_RES"
  }
  fail_task() { task_res "{\"id\":\"$id\",\"ok\":false,\"error\":\"$1\"}"; }
  # id is echoed back inside the result JSON — keep it to a safe charset
  printf '%s' "$id" | grep -Eq '^[A-Za-z0-9._:-]{1,64}$' || id=""
  [ -n "$id" ] && [ -n "$action" ] || { fail_task "malformed request"; return 0; }
  [ -n "$(session_dir "$name")" ] || { fail_task "invalid session name"; return 0; }
  case "$action" in
    checkpoint)
      echo "[checkpoints] create @ $name"
      if out=$(checkpoint_create "$name" "${label:-manual}" 0); then
        task_res "{\"id\":\"$id\",\"ok\":true,\"checkpoint\":\"$out\"}"
      else
        fail_task "checkpoint failed"
      fi
      ;;
    rewind)
      echo "[checkpoints] rewind $name → $cid"
      if out=$(checkpoint_rewind "$name" "$cid"); then
        task_res "{\"id\":\"$id\",\"ok\":true,\"checkpoint\":\"$cid\"}"
      else
        fail_task "${out:-rewind failed}"
      fi
      ;;
    ckpt-delete)
      CKPT_BASE="$CKPT_ROOT/$name" CKPT_ID="$cid" python3 - <<'PY' 2>/dev/null
import json, os, sys
base = os.environ["CKPT_BASE"]; idx = os.path.join(base, "index.json")
try: arr = json.load(open(idx))
except Exception: sys.exit(1)
keep = [c for c in arr if c["id"] != os.environ["CKPT_ID"]]
if len(keep) == len(arr): sys.exit(1)
try: os.remove(os.path.join(base, "conv", os.environ["CKPT_ID"] + ".jsonl"))
except OSError: pass
tmp = idx + ".tmp"
json.dump(keep, open(tmp, "w"), indent=1)
os.replace(tmp, idx)
PY
      if [ $? -eq 0 ]; then
        task_res "{\"id\":\"$id\",\"ok\":true}"
      else
        fail_task "no such checkpoint"
      fi
      ;;
    *) fail_task "unknown action" ;;
  esac
}

# M5.7 readiness: "switched" (pane respawned) != "ready" (bot actually answers).
# Ready = the telegram plugin of the NEW claude is polling. The supervisor is
# the only place that can see pod processes, so it owns the state file; cp-api
# exposes it and the Mini App shows "starting…" until ready — no timeouts.
SESSION_STATE="$RUN_DIR/session-state.json"
set_session_state() { # $1 = name, $2 = starting|ready
  printf '{"name":"%s","status":"%s"}\n' "$1" "$2" > "$SESSION_STATE.tmp" \
    && mv "$SESSION_STATE.tmp" "$SESSION_STATE"
}
arm_readiness_watch() { # $1 = name — flips starting→ready when the plugin is up
  local name="$1"
  if [ "${DISABLE_TELEGRAM_CHANNEL:-0}" = "1" ]; then
    set_session_state "$name" ready; return 0
  fi
  (
    # respawn-window -k killed the old plugin synchronously; wait for the NEW one.
    sleep 2
    i=0
    while [ $i -lt 90 ]; do
      if pgrep -f 'bun server\.ts' >/dev/null 2>&1; then
        # only publish if this watch is still for the current session
        [ "$(cat "$ACTIVE_FILE" 2>/dev/null)" = "$name" ] && set_session_state "$name" ready
        exit 0
      fi
      sleep 2; i=$((i + 1))
    done
    # never came up — leave "starting"; the liveness watchdog handles recovery
  ) &
}

EGRESS_WAIT_MAX="${EGRESS_WAIT_MAX:-120}"
wait_for_egress() {
  # Claude decides ONCE, at startup, whether it has channels: with no way out to
  # the network it cannot resolve plugin:telegram, prints "--channels ignored /
  # Channels are not currently available", and never reconsiders. So the pod must
  # not start claude until the egress proxy is actually carrying traffic.
  #
  # This is not hypothetical. 2026-09-23: unattended-upgrades pulled in libglib2.0,
  # needrestart auto-restarted everything linking it — all 32 tenant pods AND the
  # podman stack holding the onecli proxy. The pods were up at 06:01:23, the proxy
  # only at 06:01:34, and those eleven seconds cost the firm a morning: 24 of 32
  # lawyers had a bot that received their messages and answered none.
  #
  # systemd ordering cannot express this: onecli is a podman container with no unit
  # of its own, so there is nothing to put in After=. Waiting here also covers the
  # cases ordering would miss — a proxy that restarts on its own, a slow start, a
  # human bouncing the stack.
  [ -n "${HTTPS_PROXY:-}" ] || return 0
  local i=0 code
  while [ "$i" -lt "$EGRESS_WAIT_MAX" ]; do
    # Any answer at all proves the path works; 404 is the healthy reply here and
    # costs nothing. Only a dead proxy yields the empty/000 curl gives on failure.
    code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 5 https://api.anthropic.com/ 2>/dev/null)"
    if [ -n "$code" ] && [ "$code" != "000" ]; then
      [ "$i" -gt 0 ] && echo "[egress] proxy answered after ${i}s — starting claude"
      return 0
    fi
    [ "$i" -eq 0 ] && echo "[egress] no route out yet — holding claude until the proxy answers"
    sleep 2; i=$((i + 2))
  done
  # Starting anyway beats never starting: the channel heal below is the backstop,
  # and a tenant with a terminal can at least be looked at.
  echo "[egress] proxy still silent after ${EGRESS_WAIT_MAX}s — starting claude regardless"
}

launch_claude() { # $1 = dir, $2 = boot|switch
  local dir="$1" mode="$2" cmd="$CLAUDE_CMD"
  trust_workdir "$dir"
  seed_mcp_approvals "$dir"
  # boot keeps the historical behavior (fresh instance + session-restore seed
  # below); a switch resumes the target project's own conversation instead.
  [ "$mode" = "switch" ] && cmd="$cmd $(resume_flag "$dir")"
  if tmux has-session -t "$SESSION" 2>/dev/null; then
    # ":0" is NOT decoration. The rc listener lives in its own session whose only
    # window is ALSO named "claude", so the bare target "claude" is ambiguous and
    # tmux is free to resolve it to rc:0 — which it does on roughly half the pods
    # (verified 2026-09-23: same command, same image, helen-alty resolved to
    # claude:0 and sshjulianpg to rc:0). When it lands on rc, this respawn kills
    # the remote-control listener and starts a SECOND claude beside the broken
    # first one, which still owns window 0 and still has no channel. That is why
    # the channel self-heal below "ran" three times on 24 tenants at 06:03-06:05
    # and changed nothing: it was never respawning the session it was measuring.
    # channel_attached() already reads ":0" for the same reason — this is the
    # other half of that fix.
    tmux respawn-window -k -t "${SESSION}:0" "cd '$dir' && exec $cmd"
  else
    tmux -f "$TMUX_CFG" new-session -d -s "$SESSION" -x 200 -y 60 -c "$dir" "exec $cmd"
  fi
  # Non-destructively capture the pane (claude's TUI/errors) to a log so launch
  # failures are diagnosable from the host; re-armed after every respawn.
  # Everything this launch prints lands after this offset. Taken BEFORE pipe-pane is
  # re-armed so no byte of the new session's notices falls outside the window, and
  # published to a file so relogin (a separate process) can ask the same question.
  CHAN_LAUNCH_OFFSET="$(wc -c < "$TELEGRAM_STATE_DIR/logs/claude-pane.log" 2>/dev/null || echo 0)"
  CHAN_LAUNCH_AT="$(date +%s)"
  CHAN_VERDICT=""
  printf '%s %s\n' "$CHAN_LAUNCH_OFFSET" "$CHAN_LAUNCH_AT" \
    > "$TELEGRAM_STATE_DIR/claude_launch.offset" 2>/dev/null || true
  tmux pipe-pane -t "${SESSION}:0" -o "cat >> '$TELEGRAM_STATE_DIR/logs/claude-pane.log'" 2>/dev/null || true
}

# The supervisor executes a pending switch request (validated, atomic result).
process_switch_request() {
  [ -f "$SWITCH_REQ" ] || return 0
  local req id name dir res
  req=$(cat "$SWITCH_REQ" 2>/dev/null); rm -f "$SWITCH_REQ"
  read -r id name <<EOF2
$(printf '%s' "$req" | python3 -c 'import json,sys
try: d=json.load(sys.stdin)
except Exception: d={}
print(str(d.get("id","")).replace(" ",""), str(d.get("name","")).replace(" ",""))' 2>/dev/null)
EOF2
  fail() {
    res="{\"id\":\"$id\",\"ok\":false,\"error\":\"$1\"}"
    printf '%s\n' "$res" > "$SWITCH_RES.tmp" && mv "$SWITCH_RES.tmp" "$SWITCH_RES"
  }
  [ -n "$id" ] || { fail "malformed request"; return 0; }
  dir=$(session_dir "$name")
  [ -n "$dir" ] || { fail "invalid session name"; return 0; }
  [ -d "$dir" ] || { fail "no such session dir"; return 0; }
  echo "[sessions] switch → $name ($dir)"
  # M5.8: the session we are LEAVING gets an automatic checkpoint (files +
  # conversation) so a switch is always rewindable. Best-effort: a checkpoint
  # failure must not block the switch itself.
  checkpoint_create "$(cat "$ACTIVE_FILE" 2>/dev/null || echo default)" \
    "auto: before switch → $name" 1 >/dev/null 2>&1 || true
  launch_claude "$dir" switch
  echo "$name" > "$ACTIVE_FILE"
  set_session_state "$name" starting
  arm_readiness_watch "$name"
  printf '%s\n' "{\"id\":\"$id\",\"ok\":true,\"name\":\"$name\"}" > "$SWITCH_RES.tmp" \
    && mv "$SWITCH_RES.tmp" "$SWITCH_RES"
}

# Boot into the active session (pod restart returns to the project the bot was
# in), falling back to default if the marker is missing/invalid.
ACTIVE_NAME=$(cat "$ACTIVE_FILE" 2>/dev/null || true)
ACTIVE_DIR=$(session_dir "${ACTIVE_NAME:-default}")
if [ -z "$ACTIVE_DIR" ] || [ ! -d "$ACTIVE_DIR" ]; then
  ACTIVE_NAME="default"; ACTIVE_DIR="$HOME/work"
fi
echo "${ACTIVE_NAME:-default}" > "$ACTIVE_FILE"

tmux kill-session -t "$SESSION" 2>/dev/null || true
TMUX_CFG="$(mktemp)"; trap 'rm -f "$TMUX_CFG"; for _p in "${PROGRESS_SIDECAR_PID:-}" "${SESSION_INDEXER_PID:-}" "${TRANSCRIPT_EXPORTER_PID:-}"; do [ -n "$_p" ] && kill "$_p" 2>/dev/null; done' EXIT
echo "set-option -g history-limit 100000" > "$TMUX_CFG"
mkdir -p "$TELEGRAM_STATE_DIR/logs"

# Rotate the previous session transcript on every boot — exactly as the old host
# launcher did. The telegram plugin appends to session_current.txt (reopening per
# write, so it never holds the fd open); on each bot start we rename a non-empty
# session_current.txt to session_<UTC-timestamp>.txt — the rotation moment, which
# is how the historical archives were named (e.g. session_20260610_080002.txt) —
# so the new session begins a fresh file. This restores per-session archives + a
# bounded current file (lost in the host→pod migration); the session-restore block
# below reseeds prior context from the freshly-rotated archive via ROT_LATEST.
SESS_LOG="$TELEGRAM_STATE_DIR/logs/session_current.txt"
[ -s "$SESS_LOG" ] && mv -f "$SESS_LOG" "$TELEGRAM_STATE_DIR/logs/session_$(date -u +%Y%m%d_%H%M%S).txt"

wait_for_egress
launch_claude "$ACTIVE_DIR" boot
set_session_state "${ACTIVE_NAME:-default}" starting
arm_readiness_watch "${ACTIVE_NAME:-default}"

# In-chat progress sidecar (no-patch fleet parity): a TUI-spinner watchdog that
# samples the claude tmux pane and renders Claude's own activity phrase with the
# fleet's animated Premium emoji. The baked plugin is the CLEAN official one (no
# progress feature) — this restores it without patching the plugin. Reaped by the
# EXIT trap; on any supervise-loop exit the whole entrypoint restarts it.
PROGRESS_SIDECAR_PID=""
if [ "${DISABLE_PROGRESS_SIDECAR:-0}" != "1" ] && [ "${DISABLE_TELEGRAM_CHANNEL:-0}" != "1" ] \
   && command -v node >/dev/null 2>&1; then
  node /opt/platform/bin/telegram-progress-sidecar.mjs \
    >>"$TELEGRAM_STATE_DIR/logs/progress-sidecar.log" 2>&1 &
  PROGRESS_SIDECAR_PID=$!
  echo "[progress] sidecar launched (pid $PROGRESS_SIDECAR_PID)"
fi

# Transcript exporter: Claude Code writes one .jsonl per session (Telegram,
# project sessions and sessions opened from the Claude App over remote control
# alike).  This renders them into readable per-session archives under
# logs/sessions/, which is what the indexer below actually indexes — the clean
# baked plugin never writes session_current.txt, so without this the FTS index
# has no source at all.  Pure python, NO LLM.  Reaped by the EXIT trap.
TRANSCRIPT_EXPORTER_PID=""
if [ "${DISABLE_TRANSCRIPT_EXPORTER:-0}" != "1" ] && command -v python3 >/dev/null 2>&1; then
  ( while true; do
      python3 /opt/platform/bin/transcript-exporter.py \
        >>"$TELEGRAM_STATE_DIR/logs/transcript-exporter.log" 2>&1 || true
      sleep "${TRANSCRIPT_EXPORT_INTERVAL:-120}"
    done ) &
  TRANSCRIPT_EXPORTER_PID=$!
  echo "[transcript] exporter loop launched (pid $TRANSCRIPT_EXPORTER_PID)"
fi

# Session-search indexer (C): keep the FTS5 index over this bot's own session
# logs fresh so `session-search` answers from history. Pure SQLite, NO LLM (the
# zero-recurring-LLM rule allows non-LLM ticks). A background loop — not a cron —
# keeps it pod-native; reaped by the EXIT trap.
SESSION_INDEXER_PID=""
if [ "${DISABLE_SESSION_INDEXER:-0}" != "1" ] && command -v python3 >/dev/null 2>&1; then
  ( while true; do
      python3 /opt/platform/bin/session_indexer.py >>"$TELEGRAM_STATE_DIR/logs/session-indexer.log" 2>&1 || true
      sleep "${SESSION_INDEX_INTERVAL:-300}"
    done ) &
  SESSION_INDEXER_PID=$!
  echo "[session-search] indexer loop launched (pid $SESSION_INDEXER_PID)"
fi

# Seed prior-session context (same logic as the host launcher; silent restore).
# DEFAULT session only: the tail below is ~/work's conversation — pasting it
# into a project session bleeds context across sessions, and its trailing
# Enter blindly answers whatever TUI dialog is on screen (2026-06-11: it
# "confirmed" the MCP-approval dialog in a fresh project session).
[ "${ACTIVE_NAME:-default}" = "default" ] && (
  sleep 15
  LOG_FILE="$TELEGRAM_STATE_DIR/logs/session_current.txt"
  ROT_DIR=$(dirname "$LOG_FILE")
  ROT_LATEST=$(ls -t "$ROT_DIR"/session_*.txt 2>/dev/null | grep -v "/$(basename "$LOG_FILE")$" | head -1)
  if ! [ -s "$LOG_FILE" ] && [ -z "$ROT_LATEST" ]; then exit 0; fi
  if [ -s "$LOG_FILE" ] && [ -n "$ROT_LATEST" ]; then
    TAIL=$({ tail -n 400 "$ROT_LATEST"; tail -n 400 "$LOG_FILE"; } | tail -n 400)
  elif [ -s "$LOG_FILE" ]; then
    TAIL=$(tail -n 400 "$LOG_FILE")
  else
    TAIL=$(tail -n 400 "$ROT_LATEST")
  fi
  [ -n "$TAIL" ] || exit 0
  HEADER='⟪SESSION-RESTORE — context only, do NOT reply in Telegram unless followed by an actual user message⟫'
  MSG_FILE=$(mktemp -t session_restore.XXXXXX)
  {
    echo "$HEADER"; echo
    echo "Below is the tail of the previous Claude session in this bot. Read it silently to recover continuity. If the previous session was mid-task, be ready to resume from where it left off when the user next writes."
    echo; echo '----- BEGIN PREVIOUS SESSION TAIL -----'; echo "$TAIL"; echo '----- END PREVIOUS SESSION TAIL -----'
  } > "$MSG_FILE"
  tmux load-buffer -b session_restore "$MSG_FILE"
  # ":0" — the rc listener's only window is also named "claude", so a bare target
  # can land there and paste the whole session tail into the remote-control
  # listener instead of the bot. See the note in launch_claude().
  tmux paste-buffer -t "${SESSION}:0" -b session_restore -d -p
  rm -f "$MSG_FILE"
  sleep 0.4
  tmux send-keys -t "${SESSION}:0" Enter
) &

# Supervise: exit (→ unit Restart=always) when EITHER the claude tmux session
# ends, OR the Telegram channel fails to come up / silently dies. The official
# plugin has NO self-respawn, and the OLD supervisor watched only the tmux
# session — so `claude` could be alive while the channel was dead (e.g. a lost
# bot-token handoff race on pod restart), and recovery needed a MANUAL
# `systemctl restart`. The plugin writes $TELEGRAM_STATE_DIR/bot.pid when it
# starts polling and removes it on shutdown → that file is our liveness signal.
# (vitaliy pilot; closes the M0 tg-plugin liveness-watchdog task. No new
# service/timer, no LLM — just a richer condition on the existing supervise loop;
# systemd StartLimit on the unit caps the restart rate so a permanently-broken
# channel — e.g. a bad token — can't hot-loop.)
BOT_PID_FILE="$TELEGRAM_STATE_DIR/bot.pid"
# Grace after launch for the channel to acquire the Telegram getUpdates session
# (and for a prior pod's server-side long-poll to clear — the 409 handoff window).
CHAN_START_GRACE="${CHANNEL_START_GRACE:-150}"
# Tolerate brief in-session plugin flaps (we see sub-second shutdown→polling
# pairs in the wild) before declaring the channel dead.
CHAN_FLAP_GRACE="${CHANNEL_FLAP_GRACE:-60}"

logged_in() {
  # The one fact that decides whether a missing channel is a fault or a not-yet. Claude writes
  # this file when /login completes; before that it refuses to load channels at all and says so.
  [ -s "$HOME/.claude/.credentials.json" ]
}

channel_alive() {
  # Healthy iff the plugin PROCESS is alive in THIS pid namespace. The naive
  # check (bot.pid exists + kill -0) false-positives: bot.pid lives on the
  # shared ~/.claude volume, so a plugin running OUTSIDE this container (the
  # 2026-06-11 incident: the old claude-tg@ host unit ran in parallel with the
  # pod for 16h) writes a pid that is dead/foreign in our namespace → the
  # watchdog restart-loops a healthy pod. pgrep for the plugin process is the
  # in-namespace ground truth; bot.pid stays as a secondary signal only (the
  # plugin writes it at process start, so its semantics are identical).
  pgrep -f 'bun server\.ts' >/dev/null 2>&1 && return 0
  local p
  [ -f "$BOT_PID_FILE" ] || return 1
  p="$(cat "$BOT_PID_FILE" 2>/dev/null)" || return 1
  [ -n "$p" ] && kill -0 "$p" 2>/dev/null
}

# ---- the channel the SESSION holds, which is a different fact --------------------------
# channel_alive() above answers "is the plugin process running", and that is not the same
# question. The plugin is enabled globally in settings.json, so its MCP server starts in
# EVERY session — including one that decided at startup it has no channel. On 2026-09-11
# the firm host proved how far apart the two facts can drift: unattended apt-daily-upgrade
# stopped the egress forwarder and all 32 pods at 06:01; the pods came back while the
# network was still down, claude printed "--channels ignored / Channels are not currently
# available", and then polled Telegram happily for five hours with nobody to hand the
# messages to. bot.pid was present, the process was alive, the watchdog saw a healthy pod,
# and thirty-odd lawyers saw a bot that never answered. Only a manual restart of every pod
# fixed it. claude does not revisit that startup decision on its own, so we must.
CHAN_HEAL_MAX="${CHANNEL_HEAL_MAX:-3}"
chan_heals=0
heal_tick=0
# Survives a pod restart on purpose (the ~/.claude volume is the only thing that
# does), so the one-shot escalation below cannot become a restart loop.
CHAN_ESCALATED="$HOME/.claude/.channel-escalated"

# Channel verdict, decided once per claude launch (see channel_attached below).
# `:=` not `=`: the boot launch_claude at line ~553 runs BEFORE this point and has
# already recorded the real offset. A plain assignment here would wipe it and send the
# first verdict reading from byte 0 — i.e. over the whole log, the very bug being fixed.
: "${CHAN_LAUNCH_OFFSET:=0}"   # bytes in claude-pane.log when this launch started
: "${CHAN_LAUNCH_AT:=0}"       # epoch seconds of that launch
: "${CHAN_VERDICT:=}"          # "" = not judged yet, 0 = attached, 1 = not attached
CHAN_VERDICT_DELAY="${CHAN_VERDICT_DELAY:-20}"   # seconds to let the notices appear
CHAN_BANNER_BYTES="${CHAN_BANNER_BYTES:-16384}"  # how far past launch the notices reach

channel_attached() {
  # Ground truth is what THIS claude launch printed at STARTUP, not what happens to be
  # on the screen now. claude decides about channels once, at startup, and says so in
  # its opening notices. The live pane also carries everything the session has done
  # since — so grepping the whole pane makes any turn that merely DISPLAYS that notice
  # (a grep over code that contains it, a pasted error, this very function) look like a
  # dead channel. The heal below then respawns the window and SIGKILLs the running
  # turn: the person watching Telegram sees the progress message vanish with no reply.
  # Measured on vitaliy 2026-10-06: four kills in one hour, 07:45/08:28/08:35/08:45,
  # every one of them self-inflicted by a session reading its own screen.
  #
  # So: read only the bytes this launch wrote to the pane log, judge once, and cache.
  # A launch that never wrote anything (pipe-pane failed to arm) reads as attached —
  # deliberately, because the failure mode of guessing "detached" is a respawn loop.
  [ -n "$CHAN_VERDICT" ] && return "$CHAN_VERDICT"
  # No launch observed at all (should not happen; never guess "detached" from it).
  [ "$CHAN_LAUNCH_AT" -eq 0 ] && return 0
  local now; now="$(date +%s)"
  # Too early to judge: the notices are not out yet. Not detached — just unknown.
  [ $((now - CHAN_LAUNCH_AT)) -lt "$CHAN_VERDICT_DELAY" ] && return 0
  CHAN_VERDICT=0
  launch_banner | grep -q 'Channels are not currently available' && CHAN_VERDICT=1
  return "$CHAN_VERDICT"
}

# The slice of the pane log that belongs to the current claude launch, capped to the
# startup notices. The cap is what keeps conversation out of the answer.
launch_banner() {
  tail -c "+$((CHAN_LAUNCH_OFFSET + 1))" "$TELEGRAM_STATE_DIR/logs/claude-pane.log" 2>/dev/null \
    | head -c "$CHAN_BANNER_BYTES"
}

dismiss_login_modal() {
  # A finished /login leaves the pane on "Login successful. Press Enter to continue…" and
  # the session stays parked there: no channel, no plugin. Meanwhile the loop below counts
  # down CHAN_START_GRACE, exits, systemd restarts the pod, the fresh session shows the same
  # modal, and after four attempts systemd gives up and the container is simply GONE. That
  # is what happened to alex-thorpe on 2026-09-11 — he had signed in correctly and his bot
  # stayed dead for half an hour, with nothing in the logs naming the cause.
  # rc_start already answers its own "Enable Remote Control?" prompt for the same reason;
  # this is the same trick for the login prompt. One keypress, only when that text is on
  # screen, so it cannot type into a working session.
  case "$(tmux capture-pane -p -t "${SESSION}:0" 2>/dev/null)" in
    *"Login successful"*"Press Enter"*|*"Press Enter to continue"*)
      echo "[supervise] login modal is waiting on a keypress → pressing Enter for it"
      tmux send-keys -t "${SESSION}:0" Enter 2>/dev/null
      sleep 2
      ;;
  esac
}

creds_fresh() {
  # An EXPIRED login is not something a relaunch can fix — claude refuses channels until the
  # person runs /login, so healing there would hot-loop against a human-only fix. Hence this
  # is stricter than logged_in(): the file must exist AND the access token must still be in
  # date. Four tenants were in exactly that state on 2026-09-11 (10h to 86h past expiry).
  local exp now
  [ -s "$HOME/.claude/.credentials.json" ] || return 1
  exp="$(sed -n 's/.*"expiresAt"[[:space:]]*:[[:space:]]*\([0-9]\{1,\}\).*/\1/p' \
        "$HOME/.claude/.credentials.json" | head -1)"
  [ -n "$exp" ] || return 1
  now="$(date +%s)"
  [ "$((exp / 1000))" -gt "$now" ]
}

# ---- remote control ---------------------------------------------------------------------
# The `--remote-control <name>` flag on the assistant above NAMES the machine and nothing
# else: it does not register anything with the account. Verified 2026-08-24 across the firm's
# pods — every one carried the flag, every one showed an empty Remote Control menu in its
# occupant's app. Registration only happens while a `claude rc` listener is actually running.
#
# Until now that listener was started by hand with podman exec, which means it vanishes the
# moment a container is recreated and never exists at all for a newly onboarded person.
# Supervising it here fixes both.
#
# Three things this must not do, each learned the hard way:
#   - never run bare `claude`: it loads the Telegram plugin and steals the single-consumer
#     poll lock, and that tenant's bot goes silent. `claude rc` does not.
#   - never start before /login: RC requires a signed-in account with a subscription, and a
#     logged-out pod would just churn.
#   - never inherit the auto-generated machine name. `--name` exists; pass the same
#     $REMOTE_CONTROL_NAME the assistant already uses, or an org with thirty pods gets
#     thirty names like "b238a1d992c6-cheerful-codd".
RC_SESSION="rc"
RC_RETRY_AFTER=0            # epoch seconds; throttles restarts of a listener that keeps dying
rc_alive() { tmux has-session -t "$RC_SESSION" 2>/dev/null; }

rc_start() {
  rc_alive && return 0
  logged_in || return 0
  [ "${DISABLE_REMOTE_CONTROL:-0}" = "1" ] && return 0
  # Called from a 5s supervise tick. If the listener exits immediately — expired
  # subscription, an rc-side outage — retrying every tick would spawn a tmux session
  # twenty times a minute forever. One attempt per minute is enough to self-heal.
  local now; now="$(date +%s)"
  [ "$now" -lt "$RC_RETRY_AFTER" ] && return 0
  RC_RETRY_AFTER=$((now + 60))
  echo "[rc] starting remote-control listener as $REMOTE_CONTROL_NAME"
  # The listener is started WITHOUT the Telegram env, and that is the whole fix for the
  # App-session hijack (bot silent for hours while its poller looked alive).
  #
  # The Telegram poller IS the plugin's MCP server, and the plugin is enabled globally in
  # settings.json — so its server starts in EVERY session, including the ones the Claude
  # App spawns underneath this listener. server.ts then SIGTERMs whoever holds bot.pid and
  # takes the single getUpdates slot; but an App session has no --channels, so inbound
  # messages are handed to nobody. Verified against plugin 0.0.7:
  #   * STATE_DIR falls back to $CLAUDE_CONFIG_DIR/channels/telegram — note NO -$USER
  #     suffix, a path that exists for no tenant — so unsetting TELEGRAM_STATE_DIR makes
  #     the .env load fail and TOKEN stay undefined;
  #   * the `if (!TOKEN) process.exit(1)` then fires BEFORE bot.pid is read or anyone is
  #     killed, and before mkdirSync would create that fallback dir.
  # BOTH vars must go: a real env var wins over the .env file, so leaving the token set
  # would let an App session poll the same token from a bogus state dir — 409s and stolen
  # updates, which is worse than the hijack because bot.pid still looks correct.
  # Cost, by design: App sessions get no Telegram reply tools. That is the App/Telegram
  # split we want. Do NOT "fix" that by handing the env back.
  # Prevention, not repair: a watchdog that reclaims the slot afterwards still leaves the
  # bot mute in between, and its owner-classifier cannot tell a nested claude inside the
  # bot's own shell from the boot session.
  tmux -f "$TMUX_CFG" new-session -d -s "$RC_SESSION" -x 200 -y 60 -c "$HOME/work" \
    "exec env -u TELEGRAM_BOT_TOKEN -u TELEGRAM_STATE_DIR /usr/bin/claude rc --name $REMOTE_CONTROL_NAME" 2>/dev/null || {
      echo "[rc] could not start the listener"; return 1; }
  # It asks "Enable Remote Control? (y/n)" and waits on a keypress — there is no flag for
  # this, which is why it needs a tty and why a plain podman exec dies here.
  local i pane
  for i in $(seq 1 20); do
    pane="$(tmux capture-pane -p -t "$RC_SESSION" 2>/dev/null)"
    case "$pane" in
      *"Enable Remote Control"*) tmux send-keys -t "$RC_SESSION" y Enter 2>/dev/null; break ;;
      *Connected*) break ;;
    esac
    sleep 1
  done
}

# Phase 1 — wait for the channel to come up the first time (skip if disabled).
if [ "${DISABLE_TELEGRAM_CHANNEL:-0}" != "1" ]; then
  # A tenant who has never logged in cannot have a channel: claude decides about channels at
  # startup and, unauthenticated, prints "--channels ignored / Channels are not currently
  # available". Enforcing the start grace in that state is a trap. The pod kills itself every
  # 150s precisely BECAUSE nobody has logged in, systemd gives up after four attempts, and the
  # person who arrives to do the login finds no container at all. That happened on a real
  # onboarding, twice in one evening, and it is not something to work around by hurrying.
  #
  # So while there are no credentials, wait as long as it takes and say so out loud. When they
  # appear, relaunch claude: the decision it made about channels while logged out is not one it
  # revisits on its own.
  if ! logged_in; then
    echo "[supervise] no credentials yet — waiting for the first /login, for as long as it takes"
    login_waited=0
    until logged_in; do
      tmux has-session -t "$SESSION" 2>/dev/null || {
        echo "[supervise] claude session gone while waiting for the first login → exit for restart"; exit 1; }
      sleep 5; login_waited=$((login_waited + 5))
      [ $((login_waited % 300)) -eq 0 ] && \
        echo "[supervise] still waiting for the first login (${login_waited}s so far — this is not an error)"
    done
    echo "[supervise] credentials appeared after ${login_waited}s → relaunching claude so it picks up the channel"
    launch_claude "$ACTIVE_DIR" boot
    sleep 5
  fi
  waited=0
  expired_held=0
  expired_waited=0
  until channel_alive; do
    # If claude itself died while we waited, restart now.
    tmux has-session -t "$SESSION" 2>/dev/null || { echo "[supervise] claude session gone during startup → exit for restart"; exit 1; }
    dismiss_login_modal
    # Claude Code (seen on 2.1.28x) sometimes never STARTS the telegram plugin's MCP server at
    # boot: /mcp lists it as failed, the debug log says only "1 setup issue: MCP", no error, and
    # the next boot usually works. daria-rudenko hit it again on 2026-10-02 with the config
    # already persisted. Instead of waiting out the whole grace and restarting the pod, ask the
    # running session to connect it: `/mcp reconnect <server>` is a built-in slash command. The
    # channel registers on connect. Tried at 30s and 75s; the restart below stays the backstop.
    if { [ "$waited" -eq 30 ] || [ "$waited" -eq 75 ]; } && logged_in; then
      echo "[supervise] telegram plugin not running after ${waited}s → /mcp reconnect plugin:telegram:telegram"
      tmux send-keys -t "${SESSION}:0.0" "/mcp reconnect plugin:telegram:telegram" Enter 2>/dev/null || true
    fi
    if [ "$waited" -ge "$CHAN_START_GRACE" ]; then
      # creds_fresh, NOT logged_in, for the same reason Phase 2 below gives: an EXPIRED login
      # leaves the credentials file in place, so the logged_in() gate above waved us straight
      # through and this exit then fired every ${CHAN_START_GRACE}s against a state only a
      # human can fix. Phase 2 was taught that on 2026-09-17; Phase 1 was not, and a pod whose
      # channel never comes up never reaches Phase 2 — so it restarted forever. On 2026-12-14
      # albi-cahani stood at restart 1618 with charlotte-rees-dickson and hannah-middleton
      # beside it, all three about eleven days past expiry. Hold the pod up instead: its
      # terminal is the only place the sign-in can be renewed, and killing it every two and a
      # half minutes is what kept the renewal from ever finishing.
      if ! creds_fresh; then
        if [ "$expired_held" -eq 0 ]; then
          echo "[supervise] the Claude sign-in has lapsed — holding this pod up so it can be renewed, not restarting"
          expired_held=1
        fi
        [ $((expired_waited % 300)) -eq 0 ] && \
          echo "[supervise] still waiting for the sign-in to be renewed (${expired_waited}s so far — this is not an error)"
        expired_waited=$((expired_waited + 5)); sleep 5; continue
      fi
      # A live session refreshes its access token continuously, so a hold clears by itself the
      # moment the sign-in is good again — whether that was a real re-login or only a token
      # that was briefly stale. Either way claude decided about channels while it could not
      # authenticate, and it does not revisit that on its own.
      if [ "$expired_held" -eq 1 ]; then
        echo "[supervise] sign-in is good again after ${expired_waited}s → relaunching claude so it picks up the channel"
        launch_claude "$ACTIVE_DIR" boot
        expired_held=0; expired_waited=0; waited=0; sleep 5; continue
      fi
      echo "[supervise] telegram channel did not come up within ${CHAN_START_GRACE}s → exit for restart"
      exit 1
    fi
    waited=$((waited + 5)); sleep 5
  done
fi

# M8.1 marketplace publish executor. Unlike switch/checkpoint it does NOT touch
# the pane/plugin — it just runs the GitHub publish helper (curl-bounded, the
# proxy injects the PAT) and writes the result. Single writer per file; the
# helper echoes back requestId so cp-api can correlate its dispatch.
process_registry_request() {
  local req
  req="$REGISTRY_REQ"
  [ -f "$req" ] || return 0
  # run the helper reading the request JSON; capture its single-line JSON result
  /opt/platform/bin/registry-publish --request "$req" > "$REGISTRY_RES.tmp" 2>/dev/null \
    || true
  # the helper always emits a JSON object (ok:true/false); if it produced nothing
  # (e.g. killed), synthesize a failure so cp-api's poll terminates fast.
  if [ ! -s "$REGISTRY_RES.tmp" ]; then
    printf '{"ok":false,"error":"registry-publish produced no output"}\n' > "$REGISTRY_RES.tmp"
  fi
  mv -f "$REGISTRY_RES.tmp" "$REGISTRY_RES"
  rm -f "$req"
}

# M6.5: hand cp-api's integration notice to the assistant by typing it into the
# pane, exactly as the user would. Everything about the line is bounded here as
# well as in cp-api: it must carry the [SYSTEM] marker, it is stripped to
# printable characters on a single line, and it is capped — a notice can inform
# the session, never drive it.
process_inject_request() {
  [ -f "$INJECT_REQ" ] || return 0
  local req created now age text
  req=$(cat "$INJECT_REQ" 2>/dev/null)
  created=$(printf '%s' "$req" | python3 -c 'import json,sys
try: d=json.load(sys.stdin)
except Exception: d={}
try: print(int(d.get("created",0)))
except Exception: print(0)' 2>/dev/null)
  now=$(date -u +%s)
  age=$(( now - ${created:-0} ))
  if [ "${created:-0}" -le 0 ] || [ "$age" -gt "$INJECT_TTL" ]; then
    echo "[integrations] dropping a stale session notice (age ${age}s)"
    rm -f "$INJECT_REQ"
    return 0
  fi
  # A notice is only useful to a session that exists and can read it; keep it
  # queued until then — the TTL above bounds the wait.
  logged_in || return 0
  text=$(printf '%s' "$req" | python3 -c 'import json,sys
try: d=json.load(sys.stdin)
except Exception: d={}
t="".join(c for c in str(d.get("text","")) if c.isprintable())[:600]
print(t if t.startswith("[SYSTEM] ") else "")' 2>/dev/null)
  rm -f "$INJECT_REQ"
  [ -n "$text" ] || { echo "[integrations] ignoring a malformed session notice"; return 0; }
  # ":0" — see launch_claude(): a bare target can resolve to the rc listener, and
  # this notice would then be typed at remote control instead of the assistant.
  tmux send-keys -t "${SESSION}:0" -l -- "$text" 2>/dev/null || return 0
  tmux send-keys -t "${SESSION}:0" Enter 2>/dev/null || true
  echo "[integrations] handed a connection notice to the assistant"
}

# Phase 2 — steady state. Exit (→ Restart) if claude OR the channel drops, the
# latter only after CHAN_FLAP_GRACE of continuous absence to ride out flaps.
# M5.7: each tick also executes a pending session-switch request. The respawn
# briefly kills the plugin — resetting `down` gives the new channel the full
# flap grace instead of whatever was left of it.
down=0
while tmux has-session -t "$SESSION" 2>/dev/null; do
  if [ -f "$SWITCH_REQ" ]; then
    process_switch_request
    down=0
  fi
  if [ -f "$TASK_REQ" ]; then
    # M5.8 checkpoint/rewind tasks; a rewind respawns the pane like a switch
    process_task_request
    down=0
  fi
  # M8.1: marketplace publish job (no pane respawn → no channel disruption, so
  # we do NOT reset `down`). curl in the helper is --max-time bounded.
  if [ -f "$REGISTRY_REQ" ]; then
    process_registry_request
  fi
  # M6.5: integration notice → the pane. Types into the existing session, so no
  # respawn and no reason to reset `down`.
  if [ -f "$INJECT_REQ" ]; then
    process_inject_request
  fi
  # Keep the RC listener up: starts it after the first /login, and brings it back if it dies.
  # Deliberately not a reason to exit the pod — remote control going away is an inconvenience,
  # the assistant and the chat bot are the things worth restarting for.
  rc_start
  # Every minute, check the OTHER channel fact: the session may have started without a
  # channel while the plugin process runs anyway (see channel_attached above). Relaunching
  # claude is the only way back, and it is cheap — the pane is respawned the same way a
  # session switch does it. Capped at CHAN_HEAL_MAX so a genuinely broken setup degrades to
  # one honest log line instead of a respawn loop; the counter resets once a channel appears.
  heal_tick=$((heal_tick + 5))
  if [ "$heal_tick" -ge 60 ]; then
    heal_tick=0
    if [ "${DISABLE_TELEGRAM_CHANNEL:-0}" != "1" ] && creds_fresh && ! channel_attached; then
      dismiss_login_modal
      if [ "$chan_heals" -lt "$CHAN_HEAL_MAX" ]; then
        chan_heals=$((chan_heals + 1))
        echo "[supervise] session came up without the telegram channel although the login is valid → relaunching claude (attempt ${chan_heals}/${CHAN_HEAL_MAX})"
        launch_claude "$ACTIVE_DIR" boot
        down=0
        sleep 10
      elif [ "$chan_heals" -eq "$CHAN_HEAL_MAX" ]; then
        chan_heals=$((chan_heals + 1))
        # Relaunching inside the pod has run out. The next bigger hammer is the one
        # a human reaches for and the only one that has ever worked in the field: a
        # full pod restart, which destroys the container and every process claude
        # left behind. Take it ONCE — the marker survives the restart (it lives on
        # the ~/.claude volume), so a pod that comes back still channel-less stops
        # here instead of bouncing the lawyer's terminal every five minutes. The
        # marker is cleared the moment a channel appears.
        if [ ! -f "$CHAN_ESCALATED" ]; then
          : > "$CHAN_ESCALATED"
          echo "[supervise] channel still absent after ${CHAN_HEAL_MAX} relaunches → restarting the whole pod (once)"
          exit 1
        fi
        echo "[supervise] channel still absent after ${CHAN_HEAL_MAX} relaunches and a pod restart — stopping, this one needs a human"
      fi
    elif channel_attached; then
      chan_heals=0
      rm -f "$CHAN_ESCALATED"
    fi
  fi
  # Same reasoning as Phase 1: a logged-out tenant has no channel by design, and restarting the
  # pod over it only takes away the terminal somebody needs in order to log in.
  # creds_fresh, NOT logged_in: an EXPIRED login leaves the credentials file in place, so
  # logged_in() stayed true and this exit fired every ${CHAN_FLAP_GRACE}s against a state only a
  # human can fix — the exact harm the comment above describes. Seen on sarah-o-brien 2026-09-17,
  # three pod restarts in half an hour while her 30-day session sat a day past expiry. A healthy
  # tenant refreshes the access token continuously, so this reads true for them; a token that is
  # briefly stale only delays a legitimate restart by minutes.
  if [ "${DISABLE_TELEGRAM_CHANNEL:-0}" != "1" ] && creds_fresh && ! channel_alive; then
    down=$((down + 5))
    if [ "$down" -ge "$CHAN_FLAP_GRACE" ]; then
      echo "[supervise] telegram channel down for ${down}s → exit for restart"
      exit 1
    fi
  else
    down=0
  fi
  sleep 5
done
exit 1
