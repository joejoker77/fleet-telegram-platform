#!/usr/bin/env python3
"""relogin-web — the stable address behind the sign-in button.

    GET  /relogin/<tenant>.<secret>   →  a page carrying a FRESH Claude sign-in link
    POST /relogin/<tenant>.<secret>   →  the code from that page, spent in the pod

THE CODE COMES BACK THROUGH THIS PAGE, NOT THROUGH TELEGRAM. Until 2026-12-21 the
person was redirected at Claude, approved, and then had to carry the code back by hand
into their chat, where it had to survive: the Telegram poller, the session being alive
enough to submit a prompt, the mod's hook, a tmux pane of the right width, and a
ninety-second race. Every one of those links has failed on its own at least once, and
on 21 December all of them failed at once for one lawyer: she tapped the button five
times, sent two codes, was told "I heard nothing back", and an administrator finished
the sign-in by hand from the host.

The person is standing in a browser at that moment. So the browser finishes the job:
this page carries the Claude link and a box, and the box hands the code straight to the
pod. No chat, no session, no hook, no pane. The chat route still works and is still
worth having — it is the one that works when the person has closed this page — but it
is no longer the only way home.

WHY THIS EXISTS. The expiry ladder warns a tenant three, two and one day before their
Claude login lapses, and the warning carries a button. A Telegram inline URL button is
STATIC: the link in it is fixed when the message is sent. Behind a sign-in link sits a
live flow in that tenant's pod which dies in twenty minutes (FLOW_TTL_S). So a button
minted days ahead sent the person to a page that worked, handed them a code, and then
the code came back to "the sign-in is no longer running" — a support ticket every time.

So the button points HERE, at an address that never changes, and the Claude link is
made when the browser arrives.

WHY A HOST SERVICE AND NOT A ROUTE IN cp-api. cp-api runs in a container with /home
bind-mounted but no podman and no host sbin, so it cannot reach into a tenant's pod —
and reaching into the pod is the entire job. This runs on the host as root, beside
`relogin-trigger`, which is the thing that already knows how to do it. nginx proxies
/relogin/ here exactly as it proxies the other two routes to cp-api.

THE TOKEN IS THE TENANT'S OWN, NOT A SIGNATURE. Each pod mints a random value into its
own state dir and builds its button URL from it; this service reads that same file to
recognise the caller. No shared signing secret exists anywhere, and rotating one tenant
is deleting one file.

WHY PUBLIC IS ACCEPTABLE. The token authorises exactly one thing: "start a sign-in for
this tenant". It is not a Claude credential. Someone who steals it can make the pod
offer a sign-in page and complete it with their OWN Claude account — but the resulting
code only takes effect if it reaches the pod, and the only road in is that tenant's own
allowlisted Telegram chat. The realistic abuse is noise, which the rate limit covers.

WHY THE TOKEN DOES NOT EXPIRE. The defect being fixed is a button that goes stale while
the message waits to be read. A lifetime on the token would put the staleness back one
layer down. The token is a long-lived permission to START; the Claude link is minted per
request and never stored here.

Listens on 127.0.0.1 only — nginx terminates TLS and is the sole way in.
"""
from __future__ import annotations

import html
import os
import re
import subprocess
import sys
import threading
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HOME_ROOT = os.environ.get("TENANT_HOME_ROOT", "/home")
TRIGGER = os.environ.get("RELOGIN_TRIGGER", "/usr/local/sbin/relogin-trigger")
PORT = int(os.environ.get("RELOGIN_WEB_PORT", "8099"))

# The in-pod helper waits up to 45s for the link to appear; leave room for podman exec.
TRIGGER_TIMEOUT_S = 75
# Spending a code is a round trip to Anthropic: the helper allows 90s for it, so this
# must be comfortably longer or we would report a failure it is still working on.
CODE_TIMEOUT_S = 150
# One start per tenant per window. A second tap inside it is a double-tap or a prefetch.
RATE_WINDOW_S = 30

TENANT_RE = re.compile(r"^[a-z][a-z0-9_-]{0,31}$")
SECRET_RE = re.compile(r"^[0-9a-f]{32,128}$")
PATH_RE = re.compile(r"^/relogin/([a-z][a-z0-9_-]{0,31})\.([0-9a-f]{32,128})/?$")
# Only a real Anthropic/Claude authorize URL is ever worth redirecting at: if the
# helper's output shape ever drifts, a stray line must not become an open redirect.
URL_RE = re.compile(r"^https://[a-z0-9.-]*(anthropic|claude)\.(com|ai)/\S*$", re.I)

# A pasted code is small; anything larger is not a person filling in the box.
MAX_FORM_BYTES = 4096
# Wrong codes happen (half a code, an old page). A machine guessing does not get many.
MAX_TRIES = 8
TRY_WINDOW_S = 600

_last_start: dict[str, float] = {}
_tries: dict[str, list[float]] = {}
_lock = threading.Lock()


def log(msg: str) -> None:
    print(f"{time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())} {msg}", flush=True)


def token_path(tenant: str) -> str:
    return os.path.join(HOME_ROOT, tenant, ".claude", "channels",
                        f"telegram-{tenant}", "relogin-token")


def verify(tenant: str, presented: str) -> bool:
    """Constant-time compare against the tenant's own file."""
    if not TENANT_RE.match(tenant) or not SECRET_RE.match(presented):
        return False
    try:
        with open(token_path(tenant), encoding="utf8") as fh:
            stored = fh.read().strip()
    except OSError:
        return False
    if not SECRET_RE.match(stored):
        return False
    # hmac.compare_digest is the constant-time primitive; nothing is being HMACed.
    import hmac
    return hmac.compare_digest(stored, presented)


def mint(tenant: str) -> tuple[str | None, str]:
    """Ask the pod for a fresh link. Returns (url, diagnostic)."""
    try:
        out = subprocess.run([TRIGGER, tenant, "--print-url"],
                             capture_output=True, text=True, timeout=TRIGGER_TIMEOUT_S)
    except subprocess.TimeoutExpired:
        return None, "trigger timed out"
    except OSError as exc:
        return None, f"trigger not runnable: {exc}"
    if out.returncode != 0:
        return None, (out.stderr or out.stdout).strip()[-300:]
    url = ""
    for line in out.stdout.splitlines():
        if line.strip().startswith("https://"):
            url = line.strip()
    if not URL_RE.match(url):
        return None, f"unrecognised output: {url[:200]!r}"
    return url, ""


def spend(tenant: str, code: str) -> tuple[int, str]:
    """Hand the code to the pod. Returns (exit code, diagnostic).

    The code goes in on stdin, never as an argument: until it is spent it is a
    credential, and an argument is readable out of /proc by anything on the host for as
    long as the call lasts. The helper's exit codes are the contract — 0 signed in,
    3 refused, 4 from an older page, 5 no answer in time, 6 nothing waiting.
    """
    try:
        out = subprocess.run([TRIGGER, tenant, "--code", "-"], input=code,
                             capture_output=True, text=True, timeout=CODE_TIMEOUT_S)
    except subprocess.TimeoutExpired:
        return 5, "trigger timed out"
    except OSError as exc:
        return 1, f"trigger not runnable: {exc}"
    return out.returncode, (out.stderr or out.stdout).strip()[-300:]


# One stylesheet, no scripts, no fonts, no third party. This page is opened inside
# Telegram's own browser on a phone with one bar of signal, by someone whose assistant
# has just gone quiet, and the only thing it owes them is to work.
STYLE = (
    "font:17px/1.55 system-ui,-apple-system,Segoe UI,Roboto,sans-serif;"
    "margin:0 auto;padding:1.6rem;max-width:30rem;color:#16161a"
)
BUTTON = (
    "display:block;text-align:center;text-decoration:none;background:#1f6feb;"
    "color:#fff;padding:.85rem 1rem;border-radius:.6rem;font-weight:600;margin:1rem 0"
)
BOX = (
    "width:100%;box-sizing:border-box;padding:.7rem;font:16px/1.4 ui-monospace,monospace;"
    "border:1px solid #c9ccd4;border-radius:.6rem"
)
SUBMIT = (
    "width:100%;margin-top:.8rem;padding:.85rem;border:0;border-radius:.6rem;"
    "background:#16161a;color:#fff;font:600 17px system-ui;cursor:pointer"
)


def shell(title: str, body: str) -> bytes:
    return (
        "<!doctype html><meta charset=\"utf-8\">"
        "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">"
        f"<title>{html.escape(title)}</title>"
        f"<body style=\"{STYLE}\">{body}"
    ).encode("utf8")


def sign_in_page(path: str, url: str, note: str = "") -> bytes:
    """The one page: the link out, and the box the code comes back into."""
    return shell("Sign in to Claude", (
        f"{note}"
        "<h2 style=\"margin:.2rem 0 1rem\">Renew your Claude sign-in</h2>"
        f"<a style=\"{BUTTON}\" href=\"{html.escape(url, quote=True)}\" "
        "target=\"_blank\" rel=\"noopener noreferrer\">1 &nbsp;Open the Claude sign-in "
        "page</a>"
        "<p style=\"margin:.2rem 0 1.4rem;color:#555\">Approve it with your Claude "
        "account. It gives you a code — copy it, then come back to this page.</p>"
        f"<form method=\"post\" action=\"{html.escape(path, quote=True)}\">"
        "<label for=\"code\"><b>2 &nbsp;Paste the code here</b></label>"
        f"<input style=\"{BOX}\" id=\"code\" name=\"code\" autocomplete=\"off\" "
        "autocapitalize=\"off\" autocorrect=\"off\" spellcheck=\"false\" "
        "placeholder=\"the long code with a # in the middle\">"
        f"<button style=\"{SUBMIT}\" type=\"submit\">Finish sign-in</button>"
        "</form>"
        "<p style=\"color:#555;margin-top:1.4rem\">Keep this page open while you "
        "approve. If you lose it, send the code to your assistant in Telegram instead "
        "and it will use it.</p>"
    ))


def plain_page(line: str, path: str | None = None, again: str = "",
               done: bool = False) -> bytes:
    """Anything that is not the form: one sentence, and a way on.

    `done` is the end of the road in the good sense — signed in. Offering a fresh
    sign-in there would read as though this one had not worked.
    """
    body = f"<p>{html.escape(line)}</p>"
    if path:
        body += (f"<a style=\"{BUTTON}\" href=\"{html.escape(path, quote=True)}\">"
                 f"{html.escape(again or 'Start a new sign-in')}</a>")
    elif not done:
        body += ("<p>Send the word <b>relogin</b> to your assistant in Telegram and it "
                 "will set one up for you.</p>")
    return shell("Sign-in", body)


class Handler(BaseHTTPRequestHandler):
    server_version = "relogin-web"
    sys_version = ""
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):  # noqa: D102 — our own logging, not stderr noise
        pass

    def _send(self, status: int, body: bytes) -> None:
        self.send_response(status)
        self.send_header("content-type", "text/html; charset=utf-8")
        self.send_header("content-length", str(len(body)))
        self.send_header("cache-control", "no-store")
        self.send_header("referrer-policy", "no-referrer")
        self.send_header("x-content-type-options", "nosniff")
        self.end_headers()
        self.wfile.write(body)

    def _who(self) -> tuple[str, str, str] | None:
        """(tenant, secret, path) for a caller that proved it is this tenant."""
        m = PATH_RE.match(self.path.split("?")[0])
        if not m:
            return None
        tenant, secret = m.group(1), m.group(2)
        if not verify(tenant, secret):
            log(f"reject {tenant}")
            return None
        return tenant, secret, f"/relogin/{tenant}.{secret}"

    # ---- GET: mint a flow and show the page ----------------------------------------

    def do_GET(self) -> None:  # noqa: N802 — BaseHTTPRequestHandler's interface
        who = self._who()
        if who is None:
            # Deliberately the same answer as a well-formed token for a tenant that
            # does not exist: a probe learns nothing about who is on this host.
            self._send(404, plain_page("This sign-in link is not valid."))
            return
        tenant, _secret, path = who

        now = time.time()
        with _lock:
            if now - _last_start.get(tenant, 0.0) < RATE_WINDOW_S:
                # A double tap, or the browser prefetching. Showing the page again
                # would mint a second flow and kill the one they are looking at.
                self._send(429, plain_page(
                    "A sign-in was just started for you — go back to the page it "
                    "opened. If you have lost it, try again in half a minute.", path))
                return
            _last_start[tenant] = now

        url, why = mint(tenant)
        if url is None:
            with _lock:
                _last_start.pop(tenant, None)  # a failure must not lock them out
            log(f"fail {tenant}: {why}")
            self._send(503, plain_page(
                "I could not start a sign-in just now. Try once more in a minute — if "
                "it still will not, tell your administrator.", path, "Try again"))
            return

        log(f"ok {tenant}")
        self._send(200, sign_in_page(path, url))

    # ---- POST: spend the code the person pasted ------------------------------------

    def do_POST(self) -> None:  # noqa: N802 — BaseHTTPRequestHandler's interface
        who = self._who()
        if who is None:
            self._send(404, plain_page("This sign-in link is not valid."))
            return
        tenant, _secret, path = who

        try:
            length = int(self.headers.get("content-length") or 0)
        except ValueError:
            length = 0
        if length <= 0 or length > MAX_FORM_BYTES:
            self._send(400, plain_page("I did not get a code from that page.", path))
            return
        raw = self.rfile.read(length).decode("utf8", "replace")
        code = urllib.parse.parse_qs(raw).get("code", [""])[0].strip()
        if not code:
            self._send(200, plain_page(
                "The box was empty — paste the whole code, including the part after "
                "the #.", path, "Back to the sign-in"))
            return

        now = time.time()
        with _lock:
            tries = [t for t in _tries.get(tenant, []) if now - t < TRY_WINDOW_S]
            if len(tries) >= MAX_TRIES:
                _tries[tenant] = tries
                log(f"throttle {tenant}")
                self._send(429, plain_page(
                    "That is a lot of attempts in a short time. Wait a few minutes, "
                    "then start a fresh sign-in.", path))
                return
            tries.append(now)
            _tries[tenant] = tries

        rc, why = spend(tenant, code)
        log(f"code {tenant} rc={rc}" + (f" ({why[:120]})" if rc not in (0,) and why else ""))

        if rc == 0:
            self._send(200, plain_page(
                "Signed in. Your assistant is picking the new sign-in up now — give it "
                "a minute, then ask it anything in Telegram.", done=True))
        elif rc == 3:
            # The refusal ends the sign-in itself, so there is nothing to go "back" to:
            # the only move is a new page, and the button says so.
            self._send(200, plain_page(
                "That code was not accepted, and this sign-in has closed. Usually it is "
                "half a code — they are long, with a # in the middle — or one from an "
                "earlier page. Start a fresh sign-in and copy the whole code the new "
                "page gives you.", path))
        elif rc == 4:
            self._send(200, plain_page(
                "That code is from an earlier sign-in page, so it cannot finish this "
                "one. Start a fresh sign-in and use the code the NEW page gives you.",
                path))
        elif rc == 5:
            self._send(200, plain_page(
                "I passed your code on but Claude has not answered yet. Give it a "
                "minute and ask your assistant something in Telegram — if it replies, "
                "it worked. If it is still silent, start a fresh sign-in.", path,
                "Start a fresh sign-in"))
        elif rc == 6:
            self._send(200, plain_page(
                "This sign-in has timed out — they are only good for about twenty "
                "minutes. Start a fresh one; it takes a few seconds.", path))
        else:
            self._send(503, plain_page(
                "Something went wrong on our side, and it is not your code. Start a "
                "fresh sign-in, and if that fails too, tell your administrator.", path))


def main() -> int:
    if os.geteuid() != 0:
        print("relogin-web: must run as root — it drives relogin-trigger", file=sys.stderr)
        return 1
    srv = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    srv.daemon_threads = True
    log(f"listening on 127.0.0.1:{PORT}, trigger={TRIGGER}, homes={HOME_ROOT}")
    srv.serve_forever()
    return 0


if __name__ == "__main__":
    sys.exit(main())
