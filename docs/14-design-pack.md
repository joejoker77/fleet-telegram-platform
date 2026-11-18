# The design pack (manager role)

Asked for by Dmitrii Rudenko on 18 Nov 2026, after installing it by hand for the four
managers: *"Can you add it to provisioning so every manager (and anyone switched to manager)
gets it too? Managers only, it shouldn't go to lawyers or other roles."*

## What a manager gets

| what | where it lands |
|---|---|
| headless browser (Playwright + Chromium 131, its libraries and fonts) | `~/work/opt/{pw,apt,fonts}` |
| the Impeccable engine | `~/work/opt/impeccable/bin/0.1.25/impeccable` |
| skills `design-taste-frontend`, `impeccable`, `emil-design-eng`, `animate` | `~/work/.claude/skills` |
| Monaco's brand (colours, fonts, logo) — only when the tenant has none | `~/work/DESIGN.md` |
| the design workflow rule — only when the tenant has none | `~/work/.claude/CLAUDE.md` |
| how to drive the browser | `~/work/opt/pw/README.md` |

About 1.2 GB per tenant. The pods have no Chromium sandbox, so anything that launches its own
Chrome must go through `~/work/opt/pw/chrome-wrap` (`CHROME_PATH`), which supplies
`--no-sandbox`.

## How it is wired

- **Payload:** `/opt/design-kit` on the host — tarballs and one vendored binary, ~430 MB, so
  **not in git**. `/opt/design-kit/README.md` records provenance, hashes and how to rebuild.
  `/opt/design-kit/VERSION` is the stamp; bump it whenever a payload file changes.
- **Installer:** `runtime/install/install-design-pack.sh <login> | --all-managers`, with
  `--dry-run`, `--force` (ignore the role gate) and `--kit <dir>`. It reads the role from
  `/etc/claude-role/<login>` and refuses anything but `manager`. It stamps
  `~/work/opt/.design-pack`, so a second run with the same kit is a no-op.
- **New tenants:** `provision-tenant.sh` calls it on every run, right after the Sonnet
  subagents. `add-user.sh` passes `--role`, so a manager hired tomorrow is born with it and
  every other role costs nothing.
- **Role changes:** `set-tenant-role.sh` installs it as step 5/5 when the new role is manager.
  A tenant moved **off** manager keeps the files and the script says so loudly with the exact
  removal commands — `~/work` is the tenant's own space, like their personal keys.
- **The guide:** `tenant-skel/design-pack.md.snippet` is appended to the managed block of
  `~/.claude/CLAUDE.md` for managers, by all three generators —
  `provision-tenant.sh`, `set-tenant-role.sh` and `refresh-tenant-guide.sh`. Miss one and the
  next refresh silently deletes the only description of tools the manager actually has.

## The firm catalogue

These four skills must stay out of it: they are third-party packs under their own licences,
installed for one role. `skill-autoshare` decides that from a `.noshare` file in each folder,
and the installer **asserts** it after unpacking rather than trusting the tarball — a kit
rebuilt without one would publish four third-party skills under a tenant's name.

Two of them would be held back anyway (the catalogue's client-data scan reads
`design-taste-frontend/assets/icons/index.json` as outside email addresses and
`impeccable/scripts/data/font-index.json` as a phone number), but that is a side effect, not
the control.

## Updating the pack

1. Replace the files in `/opt/design-kit` and bump `/opt/design-kit/VERSION`.
2. `install-design-pack.sh --all-managers --dry-run`, then without `--dry-run`.

Re-running over a live tenant overwrites the kit files in place. Check first that the tenant
is not driving the browser at that moment (`ps` for `work/opt/pw`); a running Chromium cannot
have its own binary replaced.
