#!/usr/bin/env bash
# M2.6 — provision one tenant end-to-end (consolidates M2.1–M2.5). Idempotent.
# Run as root. Does NOT touch the live claude-tg@* bots.
#
#   provision-tenant.sh <os_user> <telegram_id> [--admin]
#
# Steps: OS account + .claude/work scaffold -> control-plane DB rows
# (users, containers) -> OneCLI agent <user>-bot (selective) + scoped token ->
# install wrapper+unit -> enable claude-pod@<user> (joins cl-net, egress locked,
# OneCLI CA trusted, metering Stop hook). Network lockdown (cl-net/nftables/UFW)
# is global and assumed already provisioned by m2.3-egress.sh.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/../.." && pwd)"

USER_NAME="${1:?usage: provision-tenant.sh <os_user> <telegram_id> [--role <admin|manager|finance|basic|starter>] [--admin]}"
TG_ID="${2:?telegram_id required}"
AGENT_IDENT="${USER_NAME}-bot"
# Role drives BOTH the per-role RBAC access block in CLAUDE.md and control-plane
# is_admin. Back-compat: bare `--admin` == `--role admin`. Default role = basic.
ROLE=basic
shift 2
while [ $# -gt 0 ]; do
  case "$1" in
    --role)  ROLE="${2:?--role needs a value}"; shift 2 ;;
    --admin) ROLE=admin; shift ;;
    *) echo "ERROR: unknown arg: $1" >&2; exit 1 ;;
  esac
done
case "$ROLE" in admin|manager|finance|basic|starter) ;; *) echo "ERROR: invalid role: $ROLE (admin|manager|finance|basic|starter)" >&2; exit 1 ;; esac
ADMIN=false; [ "$ROLE" = admin ] && ADMIN=true
RT="$ROOT/runtime"
TOKDIR=/etc/cl-egress
TOKFILE="$TOKDIR/$USER_NAME.token"

log() { printf '\n== %s ==\n' "$*"; }
die() { echo "ERROR: $*" >&2; exit 1; }
psql_cp() { podman exec -i cp-postgres psql -U cplane -d control_plane -v ON_ERROR_STOP=1 "$@"; }

[ "$(id -u)" -eq 0 ] || die "run as root"
podman image exists localhost/claude-user:latest || die "image missing (M2.1)"
podman network exists cl-net || die "cl-net missing (run m2.3-egress.sh first)"
podman container exists cp-postgres || die "cp-postgres missing (M1.2)"
export HOME=/root
command -v onecli >/dev/null 2>&1 && onecli auth status >/dev/null 2>&1 || die "onecli not authenticated"

# 1) OS account + scaffold
log "OS account + .claude/work scaffold for $USER_NAME"
id "$USER_NAME" >/dev/null 2>&1 || useradd --create-home --shell /usr/sbin/nologin "$USER_NAME"
install -d -o "$USER_NAME" -g "$USER_NAME" "/home/$USER_NAME/.claude" "/home/$USER_NAME/work"

# Seed ~/.claude.json (onboarding + trust state). Without it Claude Code treats
# the pod run as first-run and stops at the trust/onboarding prompt → the
# non-interactive pane hangs/exits → no session → supervisor restart-loop. The
# entrypoint's trust_workdir also patches this, but seeding here means the very
# first pod start is clean. Tenant-owned; trusts the tenant's ~/work.
CJSON="/home/$USER_NAME/.claude.json"
if [ ! -f "$CJSON" ]; then
  cat > "$CJSON" <<JSON
{
  "hasCompletedOnboarding": true,
  "trustDialogAccepted": true,
  "projects": {
    "/home/$USER_NAME/work": {
      "hasTrustDialogAccepted": true,
      "hasCompletedProjectOnboarding": true,
      "allowedTools": [],
      "mcpServers": {},
      "mcpContextUris": []
    }
  }
}
JSON
  chown "$USER_NAME:$USER_NAME" "$CJSON"; chmod 600 "$CJSON"
fi

# 1b) dormant iCloud scaffold (docs/12) — every tenant gets the mount point so the
# capability is "available to all" by default. It stays empty/inert until the USER
# authenticates via their own bot skill (creds -> host auth-helper -> OneCLI -> mount);
# claude-pod-run :rslave-propagates ~/icloud into the pod once it's actually mounted.
# 0700 tenant-owned matches the rclone mount unit's ExecStartPre expectations.
install -d -o "$USER_NAME" -g "$USER_NAME" -m 0700 "/home/$USER_NAME/icloud"

# 1c) seed the tenant ~/.claude BASELINE so the pod boots a working, SECURED
# fleet bot on first start: settings.json (model pin + permission perimeter +
# security hooks + enabledPlugins) + the two telegram hooks + the official
# Telegram channel plugin (baked clean in the image skel). Without this the pod's
# claude reaches its TUI but has no model pin, no security hooks and no channel
# plugin → "plugin not installed" → it can never poll Telegram. Idempotent:
# settings.json + hooks are (re)written from the templates every run; the plugin
# tree (baked in the image, deps vendored) is copied only once.
log "seeding ~/.claude baseline (settings + telegram hooks + plugin) for $USER_NAME"
CLAUDE_DIR="/home/$USER_NAME/.claude"
SKEL="$RT/install/tenant-skel"
[ -f "$SKEL/settings.json.tmpl" ] || die "tenant skel missing at $SKEL (settings.json.tmpl)"
install -d -o "$USER_NAME" -g "$USER_NAME" -m 0755 "$CLAUDE_DIR/hooks" "$CLAUDE_DIR/plugins"
sed "s#__TENANT_HOME__#/home/$USER_NAME#g" "$SKEL/settings.json.tmpl" > "$CLAUDE_DIR/settings.json"
install -m 0755 "$SKEL/hooks/telegram-track-chat.sh"    "$CLAUDE_DIR/hooks/telegram-track-chat.sh"
install -m 0755 "$SKEL/hooks/telegram-block-askuser.sh" "$CLAUDE_DIR/hooks/telegram-block-askuser.sh"

# writing-lint.py — lints the bot's outgoing Telegram messages. Was rolled out by
# hand to the first wave (deploy-writing-rules.py) and therefore missing from every
# tenant provisioned afterwards; its settings.json entry now ships in
# settings.json.tmpl, so the guard's golden copy matches from the first run.
if [ -f "$SKEL/hooks/writing-lint.py" ]; then
  install -m 0755 "$SKEL/hooks/writing-lint.py" "$CLAUDE_DIR/hooks/writing-lint.py"
fi

# The firm's matter tools + their guide. Nothing installed these before, so a new
# hire arrived with an empty ~/work and a bot that could not answer "my matters"
# or "my deadlines". Copied only when absent: ~/work is the tenant's own space and
# anything they wrote there must survive re-provisioning.
if [ -d "$SKEL/work" ]; then
  # esign: pd-tag, which bin/sa-sign runs from ~/work/esign/bin. It was rolled out by
  # hand on 2026-09-07 and never reached the skeleton, so tenants created later had a
  # sa-sign that could not tag an agreement (found onboarding tolulope-adefeso).
  for _p in bin CLAUDE.md .claude esign; do
    if [ -e "$SKEL/work/$_p" ] && [ ! -e "/home/$USER_NAME/work/$_p" ]; then
      cp -a "$SKEL/work/$_p" "/home/$USER_NAME/work/$_p"
      chown -R "$USER_NAME:$USER_NAME" "/home/$USER_NAME/work/$_p"
    fi
  done
  unset _p
fi

# agentshield settings guard: watches ~/.claude/settings.json against a root-owned
# golden copy and reverts unsanctioned edits. Found active on only 18 of 28 tenants
# (2026-08-25) because nothing enabled it at provisioning time.
if systemctl list-unit-files 'agentshield-settings-guard@*' >/dev/null 2>&1; then
  systemctl enable --now "agentshield-settings-guard@$USER_NAME.path" >/dev/null 2>&1 \
    && echo "  agentshield settings guard enabled" \
    || echo "  WARN: could not enable agentshield settings guard"
fi

# The firm's Sonnet subagent types (doc-transcriber, research-assistant, data-worker).
# They pin their own model in frontmatter, so they do not depend on the fleet-policy
# subagent_model rollout — and they are plain files, re-applied on every run like the
# hooks. Rolled out by hand to five tenants on 2026-10-02 and to nobody since; without
# this a new hire's assistant forks the whole conversation for a transcription.
if [ -x "$RT/install/install-sonnet-agents.sh" ]; then
  "$RT/install/install-sonnet-agents.sh" "$USER_NAME" >/dev/null \
    && echo "  sonnet subagents installed" \
    || echo "  WARN: could not install sonnet subagents"
fi

# The design pack — MANAGERS ONLY (Dmitrii Rudenko, 2026-11-18): a headless browser
# (Playwright + Chromium) so the assistant can screenshot and test pages, the Impeccable
# engine, four design skills and Monaco's DESIGN.md. The installer applies the role gate
# itself (reading /etc/claude-role) and is stamped, so this is a no-op on every run after
# the first and costs nothing for the other roles. Payload: /opt/design-kit, ~430 MB,
# deliberately not in git.
if [ -x "$RT/install/install-design-pack.sh" ]; then
  if "$RT/install/install-design-pack.sh" "$USER_NAME" >/dev/null; then
    if [ "$ROLE" = manager ]; then echo "  design pack installed (manager)"; fi
  else
    echo "  WARN: design pack failed — run: $RT/install/install-design-pack.sh $USER_NAME"
  fi
fi

# Managed firm CLAUDE.md = static base (English; Telegram + infra/security behavior,
# tenant name substituted) + the per-ROLE access block (which firm systems this role may
# use and exactly how to call each — from render-access-block.sh, role/scope driven by
# role-matrix.json) + a Host-admin section for admins only. The whole thing is wrapped in
# BEGIN/END MANAGED markers and regenerated on every provision run (so a role change or base
# update always takes effect) — but ONLY the marked block is replaced, so anything the tenant
# added to their CLAUDE.md outside the markers is preserved.
CMD_OUT="$CLAUDE_DIR/CLAUDE.md"
MANAGED_TMP="$(mktemp)"
{
  echo "<!-- BEGIN MANAGED (provision-tenant) — regenerated each run; do NOT edit between these markers. Put your own notes OUTSIDE them. -->"
  sed "s#__TENANT_USER__#$USER_NAME#g; s#__TENANT_HOME__#/home/$USER_NAME#g" "$SKEL/CLAUDE.md.baseline"
  echo; bash "$RT/install/render-access-block.sh" "$ROLE"
  if [ "$ROLE" = admin ]; then echo; cat "$SKEL/host-admin.md.snippet"; fi
  # Managers get the design pack (headless browser + 4 design skills + DESIGN.md), so the
  # guide has to say it exists — a capability a newborn session does not know about is a
  # capability nobody uses.
  if [ "$ROLE" = manager ] && [ -f "$SKEL/design-pack.md.snippet" ]; then echo; cat "$SKEL/design-pack.md.snippet"; fi
  echo "<!-- END MANAGED (provision-tenant) -->"
} > "$MANAGED_TMP"
if [ -f "$CMD_OUT" ] && grep -q 'BEGIN MANAGED (provision-tenant)' "$CMD_OUT"; then
  # replace ONLY the managed block; keep tenant content before/after the markers
  MANAGED_TMP="$MANAGED_TMP" python3 - "$CMD_OUT" <<'PY'
import os, re, sys
target = sys.argv[1]
new = open(os.environ["MANAGED_TMP"]).read().strip()
cur = open(target).read()
pat = re.compile(r"<!-- BEGIN MANAGED \(provision-tenant\).*?<!-- END MANAGED \(provision-tenant\) -->", re.S)
open(target, "w").write(pat.sub(lambda _m: new, cur, count=1))
PY
else
  cp "$MANAGED_TMP" "$CMD_OUT"   # fresh tenant (or legacy file w/o markers): write managed block
fi
rm -f "$MANAGED_TMP"
chown "$USER_NAME:$USER_NAME" "$CMD_OUT"; chmod 0644 "$CMD_OUT"
# Persist the role so integrations onboarding (ROLE_MATRIX) and any later CLAUDE.md
# regeneration know it.
install -d -m 0755 /etc/claude-role
printf '%s\n' "$ROLE" > "/etc/claude-role/$USER_NAME"
# In-chat progress is NOT a tool hook (the simple PreToolUse hook showed a static
# icon + raw tool args — wrong format). It's the telegram-progress-sidecar.mjs
# baked at /opt/platform/bin, launched by the entrypoint: a TUI-spinner watchdog
# that mirrors Claude's own activity phrase with the fleet's animated emoji.
# Official telegram plugin tree from the image skel (clean, node_modules vendored);
# copy once, then rewrite the placeholder home embedded in the index files.
if [ ! -d "$CLAUDE_DIR/plugins/cache/claude-plugins-official" ]; then
  cid="$(podman create localhost/claude-user:latest)"
  podman cp "$cid:/opt/claude-skel/.claude/plugins/." "$CLAUDE_DIR/plugins/"
  podman rm "$cid" >/dev/null
  grep -rlF __TENANT_HOME__ "$CLAUDE_DIR/plugins" 2>/dev/null \
    | xargs -r sed -i "s#__TENANT_HOME__#/home/$USER_NAME#g"
fi
# telegram channel access: seed the allowlist with the tenant's OWN telegram id so
# the bot answers its registered owner out of the box (dmPolicy=pairing → anyone
# else still has to pair). Without this a fresh tenant has no access.json and only
# emits pairing prompts — it never actually chats. Idempotent: don't clobber an
# existing access.json (the operator may have paired more chats via /telegram:access).
CHAN_DIR="$CLAUDE_DIR/channels/telegram-$USER_NAME"
install -d -o "$USER_NAME" -g "$USER_NAME" "$CHAN_DIR"
if [ ! -f "$CHAN_DIR/access.json" ]; then
  cat > "$CHAN_DIR/access.json" <<JSON
{
    "dmPolicy": "pairing",
    "allowFrom": [
        "${TG_ID}"
    ],
    "groups": {},
    "pending": {}
}
JSON
fi
chown -R "$USER_NAME:$USER_NAME" "$CLAUDE_DIR"

# 2) control-plane DB: users + containers
log "registering tenant in control-plane DB"
psql_cp <<SQL
insert into users (telegram_user_id, os_username, status, is_admin)
values (${TG_ID}, '${USER_NAME}', 'active', ${ADMIN})
on conflict (telegram_user_id) do update set os_username = excluded.os_username, status = 'active';
SQL
UID_CP="$(psql_cp -tAc "select id from users where os_username='${USER_NAME}';")"
[ -n "$UID_CP" ] || die "failed to resolve control-plane user id"
psql_cp <<SQL
insert into containers (user_id, state) values ('${UID_CP}', 'provisioned')
on conflict (user_id) do update set state = 'provisioned';
SQL
echo "control-plane user_id=$UID_CP"

# 3) OneCLI agent (selective) + scoped token
log "OneCLI agent $AGENT_IDENT (selective)"
mkdir -p "$TOKDIR"; chmod 0700 "$TOKDIR"
AID="$(onecli agents list 2>/dev/null | python3 -c "
import json,sys
d=json.load(sys.stdin); rows=d.get('data',d) if isinstance(d,dict) else d
print(next((a['id'] for a in rows if a.get('identifier')=='${AGENT_IDENT}'),''))" 2>/dev/null || true)"
[ -z "$AID" ] && { onecli agents create --name "$USER_NAME" --identifier "$AGENT_IDENT" >/dev/null; AID="$(onecli agents list | python3 -c "
import json,sys
d=json.load(sys.stdin); rows=d.get('data',d) if isinstance(d,dict) else d
print(next((a['id'] for a in rows if a.get('identifier')=='${AGENT_IDENT}'),''))")"; }
[ -n "$AID" ] || die "could not create/find agent $AGENT_IDENT"
onecli agents set-secret-mode --id "$AID" --mode selective >/dev/null
TOKEN="$(onecli agents regenerate-token --id "$AID" | python3 -c "import json,sys;d=json.load(sys.stdin);a=d.get('data',d) if isinstance(d,dict) else d;print(a.get('accessToken',''))")"
[ -n "$TOKEN" ] || die "no token for $AID"
umask 077; printf '%s' "$TOKEN" > "$TOKFILE"; chmod 0600 "$TOKFILE"

# 3b) shared firm secrets by role + the MCP stanza the gate points at.
# Without this, a tenant provisioned AFTER the shared keys were onboarded gets an
# agent with zero grants. jenny-monaco (created 2026-08-06) had 2 of the 11 her
# role entitles, so her bot could not offer Drive, search or voice at all.
# rebind-shared-secrets.sh is additive, idempotent and derives entitlement from
# role-matrix.json — the same single source the CLAUDE.md access block uses, so
# this grants exactly what the matrix already promises and nothing more.
# Per-user credentials (Pipedrive, OpenRouter) are NOT bound here by design:
# key_type=per_user in the matrix, each tenant supplies their own.
log "binding shared firm secrets entitled to role '$ROLE'"
if [ -x "$RT/install/rebind-shared-secrets.sh" ]; then
  "$RT/install/rebind-shared-secrets.sh" --user "$USER_NAME" \
    || echo "  WARNING: rebind-shared-secrets.sh failed — run it manually for $USER_NAME"
else
  echo "  WARNING: rebind-shared-secrets.sh missing — $USER_NAME gets no shared keys"
fi

# settings.json already gates Exa through enabledMcpjsonServers, but that gate
# points at nothing until ~/work/.mcp.json exists. The ${ONECLI:...} value is a
# marker, never a key — the egress proxy injects the real one by host pattern.
MCPJSON="/home/$USER_NAME/work/.mcp.json"
if [ ! -f "$MCPJSON" ]; then
  log "seeding $MCPJSON (exa)"
  cat > "$MCPJSON" <<'MCPEOF'
{
  "mcpServers": {
    "exa": {
      "type": "http",
      "url": "https://mcp.exa.ai/mcp?tools=web_search_exa,web_search_advanced_exa,get_code_context_exa,crawling_exa,company_research_exa,people_search_exa,deep_researcher_start,deep_researcher_check",
      "headers": {
        "x-api-key": "${ONECLI:ms-exa-api}"
      }
    }
  }
}
MCPEOF
  chown "$USER_NAME:$USER_NAME" "$MCPJSON"; chmod 0644 "$MCPJSON"
fi

# 4) install latest wrapper + unit, enable the pod
log "installing runtime unit + wrapper, enabling claude-pod@$USER_NAME"
install -m 0755 "$RT/systemd/claude-pod-run" /usr/local/sbin/claude-pod-run
install -m 0644 "$RT/systemd/claude-pod@.service" /etc/systemd/system/claude-pod@.service
systemctl daemon-reload
systemctl enable --now "claude-pod@$USER_NAME" >/dev/null 2>&1 || true
for _ in $(seq 1 30); do [ "$(podman inspect -f '{{.State.Running}}' claude-$USER_NAME 2>/dev/null)" = "true" ] && break; sleep 1; done

# 5) summary
log "provisioned tenant '$USER_NAME'"
echo "  control-plane user_id : $UID_CP   (tg=$TG_ID admin=$ADMIN)"
echo "  onecli agent          : $AGENT_IDENT ($AID, selective)"
echo "  container             : $(podman inspect -f '{{.State.Status}}' claude-$USER_NAME 2>/dev/null)"
echo "  egress                : cl-net (default-deny; only OneCLI proxy)"
podman ps --filter "name=claude-$USER_NAME" --format '  {{.Names}}  {{.Status}}'
echo "provision-tenant OK"
