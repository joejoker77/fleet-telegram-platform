# Self-service sign-in (`relogin`)

Built 6 October 2026 on the claude-fleet-monaco host. Decision owner: Dmitrii Rudenko.
Rolled out as a canary of one (`vitaliy`); `--all` is deliberately behind a flag.

## The problem

A tenant's Claude session (`refreshTokenExpiresAt`) lasts about 30 days from the last
sign-in and is **not** extended by use. When it lapses the pod keeps running and the bot
keeps looking alive, but every model call fails: the person writes and nothing comes back.
Nobody is told. Only that person can fix it, and the fix — signing in — has until now
required a terminal and an administrator walking them through it. On 17 September 2026 six
of thirty-two tenants were past expiry; one had written to her bot that morning and been
met with silence.

A lapsed sign-in also freezes that person's Claude Code version: `cc-cli-update.sh` skips a
tenant whose refresh token is in the past ("others cannot come back anyway"), which is why
the two dead pods were on 2.1.280 while the fleet was on 2.1.290.

## What this does

The sign-in starts in the person's Telegram chat and **finishes in their browser**.

1. They get a message with a **Sign in to Claude** button — at three days, two days and one
   day before expiry, once a day after it has lapsed, or whenever they send the word
   `relogin`.
2. They tap it. Our own page opens (`relogin-web`), carrying a sign-in link minted for
   that tap, and a box.
3. They open the link, approve with their Claude account, copy the code it gives them, and
   paste it into the box on our page.
4. The page hands the code straight to their pod. They get "Signed in", and the same
   sentence arrives in their chat.

No browser on the server, no administrator, no terminal. The model is not involved at any
point, which is what makes it work in the one state it is for.

**Why the code comes back through the page and not the chat.** It used to come back as a
Telegram message, which meant it had to survive the poller, a session alive enough to
submit a prompt, the mod's hook, a tmux pane of the right width and a ninety-second race.
Each of those broke on its own at least once; on 21 December 2026 all of them broke at
once for one lawyer, who tapped the button five times, sent two codes, was told "I heard
nothing back", and was signed in by an administrator by hand. The person is standing in a
browser at that moment, so the browser now finishes the job.

**The chat route still works**, and is still the answer for somebody who has closed the
page: send the code as an ordinary message and the mod spends it. What changed is that it
is no longer the only road home, and that every way it can fail now says which one it was
(`relogin code` exit codes: 0 signed in, 3 refused, 4 from an older page, 5 no answer in
time, 6 nothing waiting — each with its own sentence in the chat).

**One tap replaces the last one.** A sign-in page is bound to the flow that minted it, so
a code from a page opened before the person's most recent tap cannot complete the sign-in
that is live now. That is what the `state` on every code is compared against: it is the
difference between "that code is from an earlier page, here is a fresh one" and silence.

## Pieces

| Piece | Where | Notes |
|---|---|---|
| Helper | canonical `/opt/relogin/tenant/relogin`, installed as `~/work/bin/relogin` | Python 3, stdlib only, runs as the tenant inside their pod. Does the whole flow. |
| Mod | canonical `/opt/relogin/tenant/mod/`, installed as `~/work/.claude/skills/relogin/` | A plugin of function hooks. Catches the pasted code in a session whose model cannot be reached. Also a `SKILL.md` for the assistant. |
| Host trigger | `/usr/local/sbin/relogin-trigger` (repo `runtime/relogin/relogin-trigger`) | `podman exec`s the helper as the tenant. The timer and any manual test both go through it. |
| Sign-in page | `/opt/relogin/relogin-web.py`, unit `relogin-web.service`, `127.0.0.1:8099` behind nginx at `https://claude.monacosolicitors.co.uk/relogin/<tenant>.<token>` | GET mints a flow and renders the link plus the box; POST spends the pasted code through `relogin-trigger --code -`. Authorised by the tenant's own token file, nothing else. |
| Rollout | `/opt/relogin/rollout.py` | Idempotent; names tenants, `--all` behind a flag, `--status` lists who has it. |
| Expiry timer | `/usr/local/sbin/login-expiry-notify` + `login-expiry-notify.timer` | Daily 07:30 UTC. Now walks the 3/2/1 ladder for enrolled tenants as well as reporting to the admin. |
| Flow state | `~/.claude/run/relogin.json` in the tenant's home | Survives a pod restart, so a half-finished sign-in is not lost. |
| Ladder state | `/var/lib/fleet/login-expiry-personal.json` | Which rung each person was last told about. Delete a name to let a rung fire again. |

## How the sign-in is actually driven

`claude auth login` is interactive: it prints an authorisation URL and waits on
"Paste code here if prompted >". There is no flag that takes the code on the command line,
and a mod's `$.process.spawn` can only write stdin once and close it — so the process has
to be held open by something that can type into it later. That something is **tmux**, which
is already in the pod, already supervises the main session, and is already driven this way
by the entrypoint (which answers the "Press Enter to continue" modal with `send-keys`). The
sign-in runs in its own tmux session, `relogin`, on the tenant's own socket.

The URL is read with `capture-pane -J`. The `-J` is not optional: the link is about 470
characters, tmux wraps it, and without rejoining the lines you send the person a link in
pieces.

**Success is read from the credentials file, not from the screen.** The wording of the
success line has changed between releases and scraping it is how a working sign-in gets
reported as a failure. `relogin code` records `refreshTokenExpiresAt` before typing the
code and waits for it to move forward. The pane is read only for the "Invalid code" line,
which means ask again rather than keep waiting.

## Why there is a mod as well as a helper

The helper can do everything except *hear* the code, and the chat behaves differently on
each side of expiry:

- **Login still valid** (the 3/2/1 warning, or a manual run). The poller is up, the message
  reaches the session, and the assistant runs `relogin code` — the `SKILL.md` tells it how.
- **Login already lapsed, session still running.** The poller was started while the login
  was good and is still polling, so inbound messages arrive — but the model cannot be
  reached, so the assistant cannot act. The mod's `prompt.submit` hook fires *before* the
  model request, so it sees the code in a session that can no longer think. This is the
  only reason the mod exists.

  **The hook must unwrap the channel envelope first.** A message that comes in over a
  channel is not submitted as the person typed it: Claude Code wraps it in
  `<channel source="plugin:telegram:telegram" chat_id="…" …>\n<text>\n</channel>` and
  queues *that* as the prompt, so `e.text` is the whole block. The hook's tests are
  exact — one word, or one whitespace-free token — so from 6 to 24 October 2026 nothing
  sent from Telegram could match either of them, and Telegram is the only way the people
  this is for ever reach it. It read as working because it was first verified by typing
  into the pod's own pane, which has no envelope. Verify this branch over Telegram, never
  from the pane.
- **Login lapsed and the session restarted.** A session that starts without a valid login
  brings up no channel at all ("Channels are not currently available"), so no poller holds
  the single getUpdates slot and `relogin watch` may take it itself. The mod starts that
  watcher at `session.start`; `watch` re-checks `bot.pid` and refuses if the poller is up
  after all, because two pollers on one token lose each other's messages (409).

## Operating it

```
/opt/relogin/rollout.py --status              who is enrolled
/opt/relogin/rollout.py <tenant>              enrol one (or update their copy)
relogin-trigger <tenant>                      send them a link now
relogin-trigger <tenant> --status             what is in flight
relogin-trigger <tenant> --cancel             drop a stale flow
relogin-trigger --all-expiring --days 3       what the timer would do
login-expiry-notify --dry-run                 the whole picture, sending nothing
```

Inside a pod, as the tenant: `~/work/bin/relogin status | start | cancel`, and
`printf %s '<code>' | ~/work/bin/relogin code -` — on standard input, never as an
argument, because a sign-in code is single-use but is a credential until it is spent and
an argument is readable out of `/proc` by anything on the host.

## Limits, stated plainly

- **The pod must be running.** A sign-in has to run beside the credentials it renews, so a
  stopped container has to be started first. That was always an administrator's job.
- **The mod's hooks are read at session start.** Installing it does not arm it until the
  next restart (`graceful-restart-pod-bot <tenant>`). The helper works immediately.
- **One sign-in at a time per person.** A live flow is re-used rather than restarted: the
  page the person may already have open is bound to that flow's PKCE challenge, and
  starting a new one would invalidate it. `--force` overrides.
- **A ten-minute quiet period** between sends, because a pod whose login has lapsed
  restarts every few minutes and `session.start` runs each time. Without it the person's
  phone buzzes all night with the same link.
- **Not yet in the image.** For a full rollout the `expired` branch belongs in the pod
  entrypoint's supervise loop, so it runs even when no session starts at all. While the
  canary is one person, the host timer covers that case.
- **Not yet in provisioning.** `add-user.sh` does not install this; `rollout.py <new-user>`
  does it in one line. Fold it in when the canary is over.

## When the assistant says "Login expired" but the login is fine

Seen on simon-dix, 7 Oct 2026. The person is told their login expired on every real
request while trivial ones are answered normally; the credentials on disk are valid and a
headless run as that tenant answers without complaint.

**What is happening.** The listener resumes the remote-control session named in
`~/.claude/projects/<project>/bridge-pointer.json`. A sign-in replaces the credentials and
the server drops the session bound to the old ones, so the resume answers
`400 Session not found`, which is visible only with `CLAUDE_DEBUG_LOG=1`. The pointer
still names the dead session, so every restart goes back to it. Renaming the remote
control does NOT help: the id comes from that file, not from the name.

**Cure, one command:**

```
rc-reset-bridge <tenant>          # retire the pointer, graceful restart
rc-reset-bridge <tenant> --now    # same, restart immediately
```

The next start creates a fresh session and environment, and remote control stays on, so
the person keeps both the app and Telegram. The only thing lost is scrolling back into
the previous app session.

**Prevention.** The helper retires the pointer itself on a successful sign-in and writes
`~/.claude/run/restart-requested`; `fleet-restart-requests` (timer, every two minutes)
turns that into a graceful restart. A person who signs in through the chat is back to a
working assistant without anyone touching the host.

**Diagnosing another case.** Turn the debug log on for that one pod
(`CLAUDE_DEBUG_LOG=1` in `/etc/claudeapp/tenant-<user>.env`, then restart), look for
`reconnectSession(...) failed`, and turn it off again, because it grows fast. A plain
`GET /v1/code/sessions/<id>` answers 200 for a dead session too, so it cannot be the test.

## If you are helping someone sign in, do not use their terminal

There is a terminal route — attach to the pod's tmux and type `/login` — and it is the
one that goes wrong. `/login` opens a MODAL in the bot's own pane. Until a code is typed
into **that same pane**, the session reads nothing else: every Telegram message the
person sends queues up behind it and the bot goes silent, while the container, the
poller and the credentials all look perfectly healthy. The person, meanwhile, is told
to send their code as a message — so they paste it into Telegram, where it cannot
possibly reach the modal. Both sides then wait for the other. That cost paul-young six
hours on 2026-11-09.

Use the supported route instead. From the host:

    relogin-trigger <tenant>              send them a sign-in link now
    relogin-trigger <tenant> --status     what is in flight, and how long their key has
    relogin-trigger <tenant> --cancel     drop a flow that has gone stale

The link goes to their chat, the code comes back through their chat, and the helper
types it in for them. Nothing blocks the pane.

Two things worth knowing before you touch anything:

- **Check first.** `--status` prints `refresh_expires_at` and `days_left`. More often
  than you would think, the sign-in is fine and the complaint is something else; a
  fresh link will not fix that and sends the person round a loop.
- **A stuck modal is now cleared for you.** `login-modal-watch.timer` looks at every
  bot's pane every five minutes and presses Esc on a sign-in window that has been
  sitting there over ten minutes while the credentials on disk are valid. It leaves
  the window alone when the credentials really are expired, because then it is the
  cure and somebody has to finish it. It reports to the admin's Telegram either way.
