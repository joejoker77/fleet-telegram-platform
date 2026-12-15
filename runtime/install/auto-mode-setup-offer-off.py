#!/usr/bin/python3
"""auto-mode-setup-offer-off.py — stop Claude Code offering /auto-mode-setup in a pod.

THE PROBLEM IT FIXES. Once auto mode has blocked a few actions and the tenant has no
`autoMode.environment` entries, Claude Code ends a turn with a dialog: "Teach auto mode about
your environment?  1. Yes  2. Not now  3. Don't show again". In a terminal you press a key and
forget it. Our lawyers never see that terminal — they work from Telegram, where a dialog does
not appear at all. Helen Alty watched her console fill with a question nobody could answer and
concluded the assistant was broken (reported 2026-12-15). It had shown seven times in one
morning; five other tenants had it too.

THE FIX. The documented off switch, from Anthropic's "Configure auto mode" page:

    {"skillOverrides": {"auto-mode-setup": "off"}}

in the tenant's ~/.claude/settings.json. That removes both the offer and the command. It is a
built-in command, not a bundled skill, so `disableBundledSkills` does NOT cover it.

Nothing else in the file is touched, and the key is outside the security subset the settings
guard enforces (permissions + hooks), so this is a pass-through write — but the baseline is
re-adopted anyway where one exists, so a later guard run cannot revert it.

A tenant's live session reads settings.json at start, so the offer stops for certain at that
pod's next restart. Nobody is restarted here: a restart costs a live turn, and the offer is a
nuisance, not an outage.

    auto-mode-setup-offer-off.py            # say what would change
    auto-mode-setup-offer-off.py --apply    # change it
    auto-mode-setup-offer-off.py --apply <user> [<user> ...]
"""
import json
import os
import subprocess
import sys

REBASELINE = "/usr/local/sbin/agentshield-settings-rebaseline"
GOLDEN = "/var/lib/agentshield/golden/%s.settings.json"


def tenants(argv):
    named = [a for a in argv if not a.startswith("-")]
    if named:
        return named
    try:
        return sorted(os.listdir("/etc/claude-role"))
    except OSError:
        sys.exit("no /etc/claude-role on this host — name the tenants explicitly")


def main(argv):
    apply_ = "--apply" in argv
    if os.geteuid() != 0:
        sys.exit("run as root through the broker")
    changed = skipped = 0
    for u in tenants(argv):
        p = "/home/%s/.claude/settings.json" % u
        if not os.path.isfile(p):
            print("  %-20s no settings.json" % u)
            continue
        try:
            with open(p) as f:
                d = json.load(f)
        except (OSError, ValueError) as e:
            print("  %-20s UNREADABLE (%s) — left alone" % (u, e))
            continue
        if d.get("skillOverrides", {}).get("auto-mode-setup") == "off":
            skipped += 1
            continue
        if not apply_:
            print("  %-20s would turn the offer off" % u)
            changed += 1
            continue

        d.setdefault("skillOverrides", {})["auto-mode-setup"] = "off"
        st = os.stat(p)
        tmp = p + ".tmp-amso"
        with open(tmp, "w") as f:
            json.dump(d, f, indent=2)
            f.write("\n")
        os.chown(tmp, st.st_uid, st.st_gid)
        os.chmod(tmp, st.st_mode & 0o7777)
        os.replace(tmp, p)
        note = ""
        if os.path.exists(REBASELINE) and os.path.exists(GOLDEN % u):
            r = subprocess.run([REBASELINE, u], capture_output=True, text=True)
            note = " (rebaselined)" if r.returncode == 0 else " (REBASELINE FAILED)"
        print("  %-20s offer off%s" % (u, note))
        changed += 1

    print("%s: %d changed, %d already set" % ("applied" if apply_ else "dry run", changed, skipped))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
