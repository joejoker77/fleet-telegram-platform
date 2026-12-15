#!/usr/bin/env bash
# m9.3-hf-token-refresh.sh — keep the shared Higgsfield sign-in alive by itself.
#
# WHY THIS EXISTS. Higgsfield sells the firm no API key. Access for the admins and managers
# is one browser sign-in — Dmitrii Rudenko's, shared with his agreement on 2026-12-14 — held
# by the Higgsfield CLI as an OAuth (Clerk) token that lives 24 hours. The vault held a
# snapshot of it, so the first rotation turned every pod's call into
# `401 {"error":"Unauthorized"}` at once, and the eleven people holding the grant each
# started hunting for a missing key of their own. There was nothing to find.
#
# WHAT IT INSTALLS. A root-side rotator plus two ways to call it:
#   * hf-token-refresh.timer   — every 6 hours (the token lives 24, so it cannot expire)
#   * hf-token-refresh.path    — on request: a pod that gets 401 touches ~/work/.hf-refresh
#                                and systemd runs the rotator within a second or two
# The rotator runs `higgsfield auth token` as dmitriirudenko, which renews the token in place
# with his refresh_token, and PATCHes the value of the EXISTING vault secret. PATCH, never
# re-create: the secret id survives, so all eleven agent grants survive with it.
#
# Vitaliy decided on 2026-12-15 to drive Dmitrii's own chain rather than open a second
# sign-in: the CLI and the rotator share one credentials file, so neither can strand the
# other, and Clerk's refresh-token rotation stays single-owner. Treat that account as the
# firm account, with a token where an API key should be.
#
# NOT A METERED LLM API. The timer calls Clerk and the local vault; the firm's rule about
# unattended model calls is not in play.
#
# Run it through the broker by its path:
#   host-sudo <repo>/control-plane/install/m9.3-hf-token-refresh.sh
#   host-sudo /opt/hf-token/hf-token-refresh --check     # age of the token + a live probe
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
RT="$REPO/runtime"
DEST=/opt/hf-token
API="${ONECLI_API_HOST:-http://127.0.0.1:10254}"
SECRET_NAME=dmitriirudenko-mcp-higgsfield-mcp
CREDS=/home/dmitriirudenko/.config/higgsfield-home/.config/higgsfield/credentials.json

log(){ printf '[m9.3] %s\n' "$*"; }
die(){ printf '[m9.3] ERROR: %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" = 0 ] || die "run as root through the broker"
[ -f "$CREDS" ] || die "no Higgsfield sign-in at $CREDS — someone has to run 'higgsfield auth login' first"

log "installing the rotator in $DEST"
install -d -m 0755 "$DEST"
install -m 0750 "$HERE/hf-token/hf-token-refresh" "$DEST/hf-token-refresh"

# Who the .path unit watches = who the vault says holds the secret. Keeping the two in step
# by hand is how a new manager ends up with a sentinel nobody reads.
holders="$(curl -fsS "$API/api/secrets" | python3 -c '
import json, sys
name = sys.argv[1]
rows = json.load(sys.stdin)
rows = rows if isinstance(rows, list) else rows.get("data", [])
sid = next((s["id"] for s in rows if s.get("name") == name), "")
print(sid)' "$SECRET_NAME")"
[ -n "$holders" ] || die "the vault has no secret named $SECRET_NAME"

watchers="$(curl -fsS "$API/api/agents" | python3 -c '
import json, sys, urllib.request
api, sid = sys.argv[1], sys.argv[2]
for a in json.load(sys.stdin):
    g = json.load(urllib.request.urlopen("%s/api/agents/%s/grants" % (api, a["id"])))
    if any(s.get("secretId") == sid for s in g.get("secrets", [])):
        print(a["name"])' "$API" "$holders")"
[ -n "$watchers" ] || die "no agent holds $SECRET_NAME — grant it first with ops/hf-grant/grant-add.py"
log "grant holders: $(echo "$watchers" | tr '\n' ' ')"

{
  sed -e '/^PathModified=/d' -e '/^\[Path\]/a\PLACEHOLDER' "$RT/systemd/hf-token-refresh.path" \
    | while IFS= read -r line; do
        if [ "$line" = PLACEHOLDER ]; then
          for u in $watchers; do printf 'PathModified=/home/%s/work/.hf-refresh\n' "$u"; done
        else
          printf '%s\n' "$line"
        fi
      done
} > /etc/systemd/system/hf-token-refresh.path

install -m 0644 "$RT/systemd/hf-token-refresh.service" /etc/systemd/system/hf-token-refresh.service
install -m 0644 "$RT/systemd/hf-token-refresh.timer" /etc/systemd/system/hf-token-refresh.timer
install -m 0644 "$RT/systemd/hf-token-refresh-request.service" /etc/systemd/system/hf-token-refresh-request.service

systemctl daemon-reload
systemctl enable --now hf-token-refresh.timer >/dev/null 2>&1 || die "could not enable the timer"
systemctl enable --now hf-token-refresh.path  >/dev/null 2>&1 || die "could not enable the path unit"

# The client that asks for the refresh. Only homes that already have it are touched: this
# tool is not part of the skel, it goes with the Higgsfield grant.
for u in $watchers; do
  dst="/home/$u/work/bin/hf-mcp"
  [ -f "$dst" ] || { log "skip $u — no hf-mcp in that home"; continue; }
  install -m 0755 -o "$u" -g "$u" "$HERE/hf-token/hf-mcp" "$dst"
done
log "hf-mcp refreshed in every holder's ~/work/bin"

log "checking"
"$DEST/hf-token-refresh" --check
systemctl list-timers hf-token-refresh.timer --no-pager | sed -n 2p
log "done. A 401 in a pod now heals itself; a 401 that survives means the sign-in is gone"
log "and only 'higgsfield auth login' from Dmitrii restores it."
