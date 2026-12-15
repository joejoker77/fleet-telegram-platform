#!/usr/bin/env bash
# render-access-block.sh <role> — print the per-role "Your access" block appended to a
# tenant's ~/.claude/CLAUDE.md. Marker-delimited so it can be idempotently replaced.
#
# DERIVED from role-matrix.json (the single source of truth). This script holds only the
# PRESENTATION prose per service; WHICH services a role gets and each service's SCOPE come
# entirely from the matrix — so the CLAUDE.md doc can never drift from the vault bindings
# (onboard-integrations.sh reads the SAME matrix). Edit entitlements in role-matrix.json,
# not here.
set -eu
ROLE="${1:?usage: render-access-block.sh <admin|manager|finance|basic|starter>}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
MATRIX="${ROLE_MATRIX_JSON:-$HERE/role-matrix.json}"

# Address tenants use for the read-only DB gateway (read tier of Supabase). Taken from the
# live cl-net gateway so the rendered doc carries the real address; podman assigns that subnet,
# so it must not be hardcoded. Falls back to the usual value when rendering off-host (e.g. to
# preview a role), since this is documentation text, not a runtime lookup.
DBREAD_PORT_DEFAULT=10256
if [ -f /etc/cl-egress.env ]; then
  # shellcheck disable=SC1091
  . /etc/cl-egress.env
fi
DBREAD_ENDPOINT="${GW:-10.89.2.1}:${DBREAD_PORT_DEFAULT}"
# Same idea for Grapple's read-only replica, one port along (m9.2 gateway).
GRAPPLE_PORT_DEFAULT=10258
GRAPPLE_ENDPOINT="${GW:-10.89.2.1}:${GRAPPLE_PORT_DEFAULT}"

if [ ! -f "$MATRIX" ]; then
  echo '<!-- BEGIN ROLE-ACCESS -->'
  echo "## Your access (role: $ROLE) — matrix file missing; ask an administrator."
  echo '<!-- END ROLE-ACCESS -->'
  exit 0
fi

# Ordered "service<TAB>scope<TAB>key_type<TAB>label" for this role, straight from the matrix.
svc_rows() {
  python3 - "$MATRIX" "$ROLE" <<'PY'
import json, sys
m = json.load(open(sys.argv[1])); role = sys.argv[2]
svcs = m["services"]
for s in m["service_order"]:
    spec = svcs.get(s, {})
    r = spec.get("roles", {})
    if role in r:
        print("\t".join([s, r[role], spec.get("key_type", "ms_shared"), spec.get("label", s)]))
PY
}

# ── presentation prose (keyed by service) ─────────────────────────────────────
whatis() { case "$1" in
  supabase)   echo "the firm's database — all MS projects, incl. the chatbot's DB";;
  grapple_replica) echo "Grapple's read-only copy of their database — the redacted ai_analytics views";;
  payload)    echo "the chatbot's CMS — client & lawyer chatbot sessions";;
  rota)       echo "emails lawyers the client's info after the CDF form; buttons to action Pipedrive deals";;
  strapi)     echo "CMS for terms pages, the letter-builder tool, internal settings";;
  pipedrive)  echo "CRM — client details, lawyers' work, automated emails";;
  n8n)        echo "AI workflow automation (cloud + self-hosted)";;
  openrouter) echo "unified API gateway to many LLMs (used by the chatbot)";;
  exa)        echo "AI web search";;
  composio)   echo "connect your own external apps (Gmail, Slack, Calendar, …)";;
  elevenlabs) echo "transcribing the user's voice messages";;
  msgraph)    echo "the firm's Microsoft 365 — mailboxes, calendars, files, users";;
  xero)       echo "billing & invoicing";;
  dialpad)    echo "the firm's phone system — calls, SMS, contacts";;
  higgsfield) echo "AI video generation for marketing content — and the helpers that feed it";;
  *)          echo "-";;
esac; }

howreach() { # $1=service $2=key_type $3=scope
  case "$1" in
    exa)      echo '`mcp__exa__*` tools';;
    composio) echo "one-click connect (your own account)";;
    # Supabase read tier goes through the host SQL gateway, not the REST API — a Supabase
    # secret key bypasses RLS and so cannot be made read-only.
    msgraph)  echo '`graph-call` helper';;
    # Xero is a two-step OAuth service like Graph: the credential is injected on the TOKEN host,
    # not on the API host. Calling api.xero.com "directly" fails, and an agent told otherwise
    # will invent a reason — one did, and told its user our firewall was blocking the address.
    xero)     echo '`xero-call` helper';;
    grapple_replica) echo "SQL via the Grapple replica gateway";;
    higgsfield) echo '`hf-upload` / `hf-mcp` helpers';;
    supabase) if [ "${3:-}" = read ]; then echo "SQL via the read-only DB gateway"
              else echo "direct REST, key auto-injected"; fi;;
    *) if [ "$2" = per_user ]; then echo "direct REST, your own key (auto-injected)"; else echo "direct REST, key auto-injected"; fi;;
  esac; }

# credential-model reminder (printed once, above the per-service detail)
# $1 = comma-separated labels of this role's per_user services (may be empty). Derived from
# the matrix by the caller, never hardcoded — a service flipped between shared and per-user
# must not leave stale prose behind claiming the wrong credential model.
cred_note() {
  local own="${1:-}"
  cat <<'MD'
### How to actually call each system

**You never supply an API key or auth header yourself.** For every firm system below your
credential lives in the encrypted vault and the egress proxy **injects the right header
automatically** on that service's host. So you just `curl` (or fetch) the real endpoint and
the request comes back authenticated — the key never touches your process, files, or shell
history. (Exa and Composio are used through their own tools, not raw `curl`.)
MD
  echo
  echo "**If a call returns 401/403 or \"unauthorized\":** that credential isn't in the vault yet. Do"
  echo "NOT fall back to Composio for a firm system. **If you have the value, store it yourself** —"
  echo "\`printf %s \"\$KEY\" | vault-put <your-user>-mcp-<service> <host> <header>\` works for firm"
  echo "systems too; there is no restriction on which service the key is for. If you do not have the"
  echo "value, ask the user for it. An administrator is needed ONLY when a shared \`ms-*\` entry itself"
  echo "must change — never as a reason to leave a credential sitting in a file. Then retry the exact"
  echo "same call."
  echo "You can't list the vault; just try the call, and a 401 means \"not set yet\"."
  echo
}

# per-service concrete how-to (presentation; emitted only for entitled services)
detail() { local scope="${2:-rw}"
  case "$1" in
    grapple_replica)
      # A direct libpq connection, so the same shape as the Supabase read tier: the password
      # stays host-side in a podman secret and the tenant gets an HTTP endpoint. A pod has no
      # DNS of its own, so it could not reach db.<ref>.supabase.co directly even if it held
      # the password.
      cat <<MD
#### Grapple replica — a read-only copy of Grapple's database
- Grapple's own dev built this: a **read-only replica**, and a role that may only SELECT the
  redacted views in the \`ai_analytics\` schema. Nothing you send can change anything.
- **Endpoint:** \`POST http://${GRAPPLE_ENDPOINT}/query\`
- **Auth:** \`Authorization: Bearer \$(cat ~/.claude/grapple.token)\` — your own token.
- **Body:** \`{"sql": "...", "params": [...]}\` — one statement, \`\$1\`/\`\$2\` placeholders for
  values rather than pasting them into the SQL.
- **Example:**
  \`\`\`
  curl -s -X POST http://${GRAPPLE_ENDPOINT}/query \\
    -H "Authorization: Bearer \$(cat ~/.claude/grapple.token)" \\
    -H 'Content-Type: application/json' \\
    -d '{"sql":"select * from ai_analytics.<view> limit 20"}'
  \`\`\`
- Start with \`select table_name from information_schema.tables where table_schema = 'ai_analytics'\`
  to see what you may read; there is no other schema you can reach.
- Results are capped, so filter and use \`limit\`; \`truncated: true\` means there was more.
- This is **Grapple's** data, under the same confidentiality rule as everything else here: it
  does not go into a web search, a personal app, or any outside model.
MD
    ;;
    supabase)
      if [ "$scope" = read ]; then
        # Read tier = the read-only PostgreSQL role behind the host gateway, NOT the REST
        # API: a Supabase secret key bypasses RLS and so cannot be made read-only. The
        # gateway address is baked in from the live bridge gateway at provision time.
        cat <<MD
#### Supabase — the firm's database (read-only SQL)
- You reach it by **sending SQL to the firm's read-only database gateway**, not through the
  REST API. The credential behind it is a PostgreSQL login that physically cannot write.
- **Endpoint:** \`POST http://${DBREAD_ENDPOINT}/query\`
- **Auth:** \`Authorization: Bearer \$(cat ~/.claude/dbread.token)\` — your own token.
- **Body:** \`{"sql": "...", "params": [...]}\` — one statement, use \`\$1\`/\`\$2\` placeholders
  for values rather than pasting them into the SQL.
- **Example:**
  \`\`\`
  curl -s -X POST http://${DBREAD_ENDPOINT}/query \\
    -H "Authorization: Bearer \$(cat ~/.claude/dbread.token)" \\
    -H 'Content-Type: application/json' \\
    -d '{"sql":"select id, created_at from conversations where user_id = \$1 limit 20","params":["123"]}'
  \`\`\`
- Returns \`{"rows":[…],"rowCount":N,"truncated":bool}\`. Results are capped, so add
  \`limit\`/filters; \`truncated: true\` means there was more.
- ⚠️ **Read-only, and enforced** — only SELECT / WITH / EXPLAIN / SHOW / TABLE / VALUES are
  accepted, and the database itself refuses writes. Don't try to insert or update: report to
  the user that your access is read-only instead.
- ⚠️ Shared with **Grapple** — only ever read **Monaco Solutions** data.
MD
      else
        cat <<MD
#### Supabase — the firm's database (PostgREST + Auth)
- **Base URL:** \`https://jdjxlczkggckdnpeluuw.supabase.co/rest/v1/\` (prod).
- **Auto-injected auth:** \`apikey\` **and** \`Authorization: Bearer\` (both, on this host).
- **Example (read rows):** \`curl "https://jdjxlczkggckdnpeluuw.supabase.co/rest/v1/<table>?select=*&limit=5"\`
- PostgREST — filter with \`?col=eq.value\`; write with \`-X POST/PATCH\` + JSON body.
- ⚠️ Shared with **Grapple** — only ever read/write **Monaco Solutions** data.
- **There is a second Supabase project** at
  \`onfqcdtgmamjrihytnzi.supabase.co\`. Reach it exactly like production: same two headers,
  injected for you, same PostgREST syntax. If it answers \`access_restricted\`, that means the
  firm has not vaulted a key for it — it does **not** mean you have lost Supabase, the
  production host above is unaffected, and it is **not** something to fix in the Supabase UI.
  Say which host refused rather than reporting "no Supabase access".
MD
      fi
    ;;
    pipedrive) cat <<'MD'
#### Pipedrive — CRM (client details, lawyers' work, automated emails)
- **Base URL:** `https://monacosolicitors2.pipedrive.com/api/v2/` (v1 at `/api/v1/` where needed).
- **Auth:** your OWN Pipedrive API token (you add it once via onboarding; injected as
  `x-api-token` — NOT `Authorization: Bearer`).
- **Example (list deals):** `curl "https://monacosolicitors2.pipedrive.com/api/v2/deals?limit=5"`
- Common: `/persons`, `/deals`, `/organizations`, `/activities`.

**Files and email attachments — use `pd-attachments`, and do not improvise.**
- `pd-attachments list <deal-id>` — every attachment on that deal's emails, with ids and sizes
- `pd-attachments get <attachment-id> [dir]` — downloads it (saved under `~/work/downloads`)
- `pd-attachments send <attachment-id> [chat-id]` — downloads it and sends it to the person in
  Telegram, which is usually what they actually want

Two endpoints will lie to you here, and both answer with success, so you cannot tell from the
response that you have been misled:
- `GET /api/v1/deals/{id}/files` returns **0 items with `success: true`** on a deal whose email
  carries attachments. Files and mail attachments are separate stores.
- `GET /api/v1/files?deal_id={id}` **ignores the filter** and returns the whole account's file
  list. A deal id that does not exist returns the same list, so a hit proves nothing.

**Never tell anyone "there is no copy" on the strength of those two.** Check with
`pd-attachments list` first; if it reports nothing, say that the deal's emails carry no
attachments, which is a different statement from "the file does not exist".

If you ever call the download endpoint by hand, follow redirects (`curl -L`): it answers 302 to
presigned storage and without `-L` you get about 500 bytes of nothing that looks like an empty
file. The Files API is **v1 only** — `/api/v2/files` and `/api/v2/deals/{id}/files` are 404.
MD
    ;;
    n8n) cat <<'MD'
#### n8n — AI workflow automation (two instances)
- **Cloud:** `https://monacosolicitors.app.n8n.cloud/api/v1/` · **Self-hosted:** `https://n8n.monacosolicitors.co.uk/api/v1/`
- **Auto-injected auth:** `X-N8N-API-KEY` header (on each host).
- **Example:** `curl "https://n8n.monacosolicitors.co.uk/api/v1/workflows?limit=5"`
- Common: `/workflows`, `/executions`, `/credentials`. Pick the instance the task refers to.
MD
    ;;
    openrouter) cat <<'MD'
#### OpenRouter — unified gateway to many LLMs (used by the chatbot)
- **Base URL:** `https://openrouter.ai/api/v1/`
- **Auth:** your OWN OpenRouter key (add via onboarding; injected as `Authorization: Bearer`).
- **Check key/quota:** `curl https://openrouter.ai/api/v1/key`
- **Chat:** `POST /api/v1/chat/completions` (JSON `model`,`messages`). For the chatbot's model
  calls, not your own reasoning.
MD
    ;;
    rota) cat <<'MD'
#### Rota (WordPress) — lawyer notifications + Pipedrive deal actions
- **Base URL:** `https://cms.monacosolicitors.co.uk/wp-json/wp/v2/`
- **Auto-injected auth:** `Authorization: Basic` (a WP Application Password, injected).
- **Example (who am I):** `curl https://cms.monacosolicitors.co.uk/wp-json/wp/v2/users/me`
- Emails lawyers the client's info after the CDF contact form; buttons let lawyers action deals.
MD
    ;;
    payload) cat <<'MD'
#### Payload CMS — the chatbot's CMS (client & lawyer chatbot sessions)
- **Base URL:** `https://chatbot.monacosolicitors.co.uk/api/`
- **Auto-injected auth:** `Authorization: users API-Key <key>` (whole scheme injected).
- **Example:** `curl "https://chatbot.monacosolicitors.co.uk/api/<collection>?limit=5"`
- `/api/access` shows what the key can do.
MD
    ;;
    strapi) cat <<'MD'
#### Strapi — CMS for terms pages, the letter-builder tool, internal settings
- **Base URL:** `https://api.monacosolicitors.grapple.uk/api/`
- **Auto-injected auth:** `Authorization: Bearer`.
- **Example:** `curl "https://api.monacosolicitors.grapple.uk/api/<content-type>?pagination[pageSize]=5"`
- Collections under `/api/<plural-name>`.
MD
    ;;
    dialpad) cat <<'MD'
#### Dialpad — the firm's phone system
- **Base URL:** `https://dialpad.com/api/v2/`
- **Auto-injected auth:** `Authorization: Bearer` — send no key yourself.
- **Example:** `curl "https://dialpad.com/api/v2/users?limit=5"`
- Lists page with `limit` plus a `cursor` returned in the response; pass the cursor back for
  the next page.
- `GET /api/v2/users/me` **does not exist** on Dialpad and always answers 404. Use
  `/api/v2/users` to check the connection.
- Call history (`/api/v2/call`), recording exports and SMS bodies each need their own scope on
  the key. A 403 there means the key was minted without that scope, not that you called it
  wrong — say so rather than retrying.
- The key belongs to the **whole company**, so anything you do is attributed to the firm's
  integration and not to your user. Placing calls and sending SMS are real actions against real
  numbers: confirm with your user before doing either.
MD
    ;;
    higgsfield) cat <<'MD'
#### Higgsfield — AI video generation for the firm's marketing content
Three helpers in `~/work/bin` do this work. They exist because shellfirm blocks local-file
uploads outright, and each one is a narrow, logged exception to that — not a general upload
tool. All three refuse anything outside `~/work/content/`.
- `hf-mcp list` · `hf-mcp schema <tool>` · `hf-mcp call <tool> '<json>'` — Higgsfield's own
  tools (generation, edits, Virality Predictor). Auth is injected on `mcp.higgsfield.ai`.
- `hf-upload <file>` — send one of OUR generated media files to Higgsfield so its tools can
  use it; prints the media id. Only `.mp4 .mov .png .jpg .jpeg .webp .mp3 .wav`, max 200 MB,
  only from `~/work/content/`, and only to the presigned URL Higgsfield itself returns.
- `el-stems <file> <outdir>` — split audio or video into voice and music stems (ElevenLabs).
  `el-stems --clone <name> <sample>` clones a narrator voice. Video needs ffmpeg; it is at
  `~/work/opt/ffmpeg-7.0.2-amd64-static/ffmpeg` on the machines that have it, and the helper
  says so plainly when it is missing — audio files still work.
- **One account, shared.** This is a single Higgsfield sign-in used by all admins and
  managers, not a key of your own. Everything you generate lands in that account's history
  and counts against its quota, so it is not the place to try things out at volume.
- **A 401 fixes itself — wait, don't investigate.** Higgsfield sells us no API key, so that
  one account is a browser sign-in whose token expires every 24 hours. The host rotates it on
  a timer and again the moment a pod asks, and `hf-mcp` asks by itself: on 401 it touches
  `~/work/.hf-refresh`, waits a few seconds and retries, so you see a pause and nothing else.
  A 401 that survives the retry means the sign-in itself is gone, which one `higgsfield auth
  login` from Dmitrii Rudenko restores. It is never a key missing from your own vault entry,
  and there is nothing for you to store with `vault-put`.
- **`~/work/content/` is a convention, not a guarantee.** The extension list keeps documents
  out, but a scan of a client letter is a `.png` and would go through. Put only marketing
  material the firm generated there. Client names, matter facts and personal data never go
  to Higgsfield or ElevenLabs, the same as any other outside service.
- **Cloning a real person's voice needs their say-so.** `--clone` is for a narrator voice a
  video model produced for our own content. Nothing in the tool can tell the difference, so
  the judgement is yours: ask first, and never clone a client, a colleague or an opponent
  from a recording.
MD
    ;;
    elevenlabs) cat <<'MD'
#### ElevenLabs — transcribing the user's voice messages
When the user sends a Telegram voice message, download it and transcribe it here rather than
guessing at the content.
- **Endpoint:** `POST https://api.elevenlabs.io/v1/speech-to-text`
- **Auto-injected auth:** `xi-api-key` — send no key yourself.
- **Example:** `curl -X POST https://api.elevenlabs.io/v1/speech-to-text -F model_id=scribe_v1 -F file=@/path/voice.ogg`
- The reply contains the transcribed `text`. If the user is clearly dictating something to be
  passed on, give back the clean transcript and don't editorialise.
- If this returns 401/403 the key isn't set yet; if it can't connect at all, ElevenLabs may be
  blocked from this region — say so instead of retrying in a loop.
MD
    ;;
    msgraph) cat <<'MD'
#### Microsoft Graph — the firm's Microsoft 365 (app-only)
Use the **`graph-call`** helper; it does the two-step token exchange for you, so you never hold
a credential:
- `graph-call GET users` · `graph-call GET 'users/<upn>/messages?$top=5'`
- `graph-call GET 'users/<upn>/calendar/events?$top=10'`
- `graph-call POST 'users/<upn>/sendMail' --data @/tmp/mail.json`
- **APP-ONLY: there is no signed-in user, so `/me` does NOT work.** Always name the mailbox or
  drive explicitly — `users/<upn>/...`, `sites/<id>/...`.
- `$select` / `$top` / `$filter` matter here: mailboxes are large and the default page is not.
- ⚠️ This credential is tenant-wide: it can read and send mail as ANY user in the firm, and read
  files and user records across it. Touch only the mailbox or file the user actually asked about,
  show what you are about to send before sending it, and never browse someone else's mail out of
  curiosity.
MD
    ;;
    xero) cat <<'MD'
#### Xero — billing & invoicing (READ ONLY)
Two organisations, two token services. Use the **`xero-call`** helper and choose the company
with `--profile`; it fetches a short-lived token from that company's token service (the proxy
injects the bearer) and calls the Accounting API with it plus the right `Xero-tenant-id`:
- `xero-call --profile monaco GET Invoices` · `xero-call --profile grapple GET Contacts`
- filter: `xero-call --profile monaco GET 'Invoices?where=Type=="ACCREC"&page=1'`
- is it working: `xero-call --profile monaco --health` (a real 200 with data, nothing less)
- `--profile` defaults to monaco. Monaco Solicitors and Grapple Tech are separate companies, so
  when a question spans both, run each separately and say which figure came from which. Never
  present one total as if it covered both.
- **Your access is READ ONLY.** `xero-call` refuses every method except GET, and you must not
  work around it by fetching a token and calling `api.xero.com` yourself. Nothing in a Claude
  session creates, edits, voids, approves or pays an invoice, bill, contact, payment or credit
  note. Asked for a write, say it has to be done in Xero itself, and say why. Invoices raised by
  the firm's Invoice Bot are unaffected: that runs in n8n and does not use this helper.
- The old OAuth2 Custom Connection is gone. It mints valid tokens carrying all 46 scopes and
  Xero still answers 403 with an empty body, because the paid entitlement is not active. Do not
  try to revive it, and do not wait on Xero support to explain that 403.

**Xero's call allowance is tiny and the whole firm shares it.** Xero counts calls per
organisation per app: 1,000 a rolling 24 hours on the firm's current plan, 60 a minute, 5 at
once. Every Claude session, the Invoice Bot, the won-deal sweeper and WordPress draw on the
same allowance. Twice in October 2026 one session's loops used it up and the Invoice Bot could
not raise invoices until the next day. So:
- **Batch, never loop.** One `Invoices?InvoiceNumbers=INV-1,INV-2,…` call (up to about 40
  numbers) replaces 40 calls. Use `ContactIDs=a,b,c`, `Statuses=`, `page=` (100 a page),
  `summaryOnly=true` for lists, and `If-Modified-Since` for "what changed". A per-invoice
  `Invoices/<id>/History` loop costs one call per invoice: run it only with the user's say-so,
  once, and save the output to a file so it is never run again to "refresh".
- **Reuse what you already fetched** in this conversation or saved to disk before calling again.
  Never run a script with `--help` unless you have read that it handles `--help`.
- `xero-call --budget` shows how many calls are left firm-wide, without spending one. Check it
  before anything that will make more than about 20 calls, and tell the user the cost first.
- `xero-call` stops by itself: after a 429 it refuses until Xero reopens (exit 5, and it says
  when), and below a reserve kept for the Invoice Bot it refuses routine calls (`--urgent` lets
  one essential lookup through). When it refuses, do not retry, do not sleep-and-loop, and do
  not call `api.xero.com` another way: tell the user when Xero is back and carry on without it.
- A 429 is not a broken connection and nobody needs to re-authorise anything. Say that it is
  the shared daily allowance, and that the Invoice Bot is held up too.
MD
    ;;
    exa) cat <<'MD'
#### Exa — web search & page fetch
Use the ready **`mcp__exa__*` tools** (`mcp__exa__web_search_exa`, `mcp__exa__crawling_exa`,
`mcp__exa__deep_researcher_start`/`_check`). Load them with ToolSearch if not visible. The
vault injects the Exa key on `mcp.exa.ai` — no URL/key handling needed.
MD
    ;;
    composio) cat <<'MD'
#### Composio — connect the user's OWN external apps
For a service that is NOT a firm system (a user's personal Gmail, Slack, Calendar, Notion):
`composio-connect --toolkit <slug>` prints a one-click sign-in link — send it to the user.
After they connect, act via the `mcp__composio__*` tools. Two accounts of one service:
`--alias work`/`--alias personal`, then `composio-exec --account <alias>`. Never say
"Composio"/"OAuth" to the user; say "I can connect your Gmail, one click, I never see your
password".
MD
    ;;
  esac
  echo
}

# ── render ─────────────────────────────────────────────────────────────────
ROWS="$(svc_rows)"
echo '<!-- BEGIN ROLE-ACCESS (managed; derived from role-matrix.json) -->'
if [ -z "$ROWS" ]; then
  echo "## Your access (role: $ROLE) — no services configured; ask an administrator."
  echo '<!-- END ROLE-ACCESS -->'
  exit 0
fi

echo "## Your access (role: $ROLE)"
echo
echo "| System | What it holds | How you reach it |"
echo "|---|---|---|"
while IFS="$(printf '\t')" read -r svc scope ktype label; do
  [ -n "${svc:-}" ] || continue
  note=""; [ "$scope" = read ] && note=" — **read only**"
  echo "| **${label}**${note} | $(whatis "$svc") | $(howreach "$svc" "$ktype" "$scope") |"
done <<EOF
$ROWS
EOF

if [ "$ROLE" = admin ]; then
  echo
  echo "You are also an administrator (host-root via \`host-sudo\`) — see the **Host admin capability** section below."
fi
echo
# labels of the per_user services this role actually has — feeds the credential-model prose.
# NB: use if/fi, not `[ ] && printf` — under `set -e` a false test on the LAST row makes the
# loop (and this whole assignment) exit non-zero, which silently truncated the rendered block.
OWN_LABELS="$(while IFS="$(printf '\t')" read -r svc scope ktype label; do
  [ -n "${svc:-}" ] || continue
  if [ "$ktype" = per_user ]; then printf '%s, ' "$label"; fi
done <<EOF
$ROWS
EOF
)"
OWN_LABELS="${OWN_LABELS%, }"
cred_note "$OWN_LABELS"
while IFS="$(printf '\t')" read -r svc scope ktype label; do
  [ -n "${svc:-}" ] || continue
  detail "$svc" "$scope"
done <<EOF
$ROWS
EOF
echo '<!-- END ROLE-ACCESS (managed; derived from role-matrix.json) -->'
