#!/usr/bin/env bash
# install-design-pack.sh <login> [--kit <dir>] [--force] [--dry-run]
# install-design-pack.sh --all-managers [--kit <dir>] [--force] [--dry-run]
#
# Gives ONE tenant the design pack, as root on the host:
#   1. headless browser kit (Playwright + Chromium 131 + its libs + fonts) in ~/work/opt/{pw,apt,fonts}
#   2. the Impeccable engine in ~/work/opt/impeccable
#   3. skills design-taste-frontend, impeccable, emil-design-eng, animate in ~/work/.claude/skills
#      (all four carry .noshare, so skill-autoshare lists them privately and offers them to nobody)
#   4. ~/work/DESIGN.md = Monaco brand (Impeccable reads it), only if the tenant has none,
#      and ~/work/opt/pw/README.md so the assistant finds the browser without being told
#   5. ~/work/.claude/CLAUDE.md = the design workflow (brand -> build -> critique -> interactions
#      -> screenshots), only if the tenant has none. Optional: installed when the kit carries
#      design-workflow.md. The CLI loads a project's .claude/CLAUDE.md beside ~/work/CLAUDE.md.
#
# WHO GETS IT. Managers only (Dmitrii Rudenko, 18 Nov 2026) — not lawyers, not finance, not
# starters, not admins. The role gate is /etc/claude-role/<login>, the same file every other
# script reads, so a tenant moved to manager by set-tenant-role.sh gets the pack in the same
# run and a tenant moved OFF manager keeps their files (see that script: a tenant's own ~/work
# is their property, never silently deleted). `--force` installs for any role, deliberately.
#
# WHERE THE PAYLOAD LIVES. /opt/design-kit on the host — about 430 MB of tarballs and one
# vendored binary, which is why it is NOT in git. The repo holds this installer and the kit's
# README; /opt/design-kit/README.md records provenance and how to rebuild it.
#
# COST. About 1.2 GB per tenant in ~/work/opt, and the unpack takes ~20 s. So it is stamped:
# ~/work/opt/.design-pack records the kit version and a re-run with the same kit is a no-op
# unless --force. provision-tenant.sh calls this on every run for a manager, and must stay cheap.
#
# Source skills: emilkowalski/skills@64eb3de, pbakaus/impeccable@d41d986 (Apache-2.0),
# Leonxlnx/taste-skill@f6b7657 (MIT), plus Monaco notes. Built 18 Nov 2026 by dmitriirudenko.
set -uo pipefail

KIT="${DESIGN_KIT_DIR:-/opt/design-kit}"
FORCE=0; DRY=0; ALL=0; USER_NAME=""

while [ $# -gt 0 ]; do
  case "$1" in
    --kit)          KIT="${2:?--kit needs a directory}"; shift 2 ;;
    --force)        FORCE=1; shift ;;
    --dry-run)      DRY=1; shift ;;
    --all-managers) ALL=1; shift ;;
    -h|--help)      sed -n '2,30p' "$0"; exit 0 ;;
    -*)             echo "ERROR: unknown argument: $1" >&2; exit 1 ;;
    *)              USER_NAME="$1"; shift ;;
  esac
done

die(){ printf '\033[31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }
c_ok(){ printf '\033[32m%s\033[0m\n' "$*"; }
c_no(){ printf '\033[31m%s\033[0m\n' "$*"; }

[ "$(id -u)" -eq 0 ] || die "run as root"
[ "$ALL" = 1 ] || [ -n "$USER_NAME" ] || die "usage: install-design-pack.sh <login> | --all-managers"
[ -d "$KIT" ] || die "kit directory not found: $KIT"
for f in browser-kit.tgz skills-kit.tgz impeccable-engine-0.1.25 DESIGN.md pw-README.md; do
  [ -f "$KIT/$f" ] || die "kit is incomplete: $KIT/$f missing"
done

# Kit version: whoever rebuilds the kit bumps $KIT/VERSION. Without one, fall back to a cheap
# digest of the payload's sizes and mtimes — enough to notice a rebuilt kit without hashing
# 430 MB on every provision run.
if [ -f "$KIT/VERSION" ]; then
  KIT_VER="$(tr -d ' \t\r\n' < "$KIT/VERSION")"
else
  KIT_VER="unversioned-$(stat -c '%s-%Y' "$KIT"/browser-kit.tgz "$KIT"/skills-kit.tgz \
                         "$KIT"/impeccable-engine-0.1.25 | md5sum | cut -c1-12)"
fi

install_one() {
  local U="$1" H="/home/$1" ROLE="" OWNER="" STAMP
  printf '\n\033[1;36m== design pack: %s ==\033[0m\n' "$U"

  [ -d "$H/work" ] || { c_no "  no $H/work — not a provisioned tenant; skipped"; return 1; }
  if [ -f "/etc/claude-role/$U" ]; then ROLE="$(tr -d ' \t\r\n' < "/etc/claude-role/$U")"; fi
  if [ "$ROLE" != manager ] && [ "$FORCE" != 1 ]; then
    echo "  role is '${ROLE:-unknown}', not manager — skipped (use --force to install anyway)"
    return 0
  fi

  STAMP="$H/work/opt/.design-pack"
  if [ "$FORCE" != 1 ] && [ -f "$STAMP" ] && grep -qxF "$KIT_VER" "$STAMP" 2>/dev/null; then
    c_ok "  already on kit $KIT_VER — nothing to do"
    return 0
  fi

  if [ "$DRY" = 1 ]; then
    echo "  would install kit $KIT_VER into $H/work/opt and $H/work/.claude/skills"
    return 0
  fi

  OWNER="$(stat -c '%U:%G' "$H/work")"
  mkdir -p "$H/work/opt" "$H/work/.claude/skills" || { c_no "  cannot write to $H/work"; return 1; }

  tar xzf "$KIT/browser-kit.tgz" -C "$H/work/opt" || { c_no "  browser kit failed to unpack"; return 1; }
  # fonts.conf carries an absolute home from the machine the kit was built on.
  sed -i "s#/home/[^/]*/work/opt#$H/work/opt#g" "$H/work/opt/pw/fonts.conf"
  mkdir -p "$H/work/opt/pw/shots" "$H/work/opt/pw/downloads" "$H/work/opt/pw/fontcache"

  mkdir -p "$H/work/opt/impeccable/bin/0.1.25"
  cp "$KIT/impeccable-engine-0.1.25" "$H/work/opt/impeccable/bin/0.1.25/impeccable"
  chmod 755 "$H/work/opt/impeccable/bin/0.1.25/impeccable"

  tar xzf "$KIT/skills-kit.tgz" -C "$H/work/.claude/skills" || { c_no "  skills failed to unpack"; return 1; }
  cp "$KIT/pw-README.md" "$H/work/opt/pw/README.md"
  [ -e "$H/work/DESIGN.md" ] || cp "$KIT/DESIGN.md" "$H/work/DESIGN.md"
  # The workflow rule, if the kit carries it. Only when absent: ~/work/.claude/CLAUDE.md is a
  # project guide the tenant may have written themselves, and overwriting it would silently
  # delete their own standing instructions.
  if [ -f "$KIT/design-workflow.md" ] && [ ! -e "$H/work/.claude/CLAUDE.md" ]; then
    cp "$KIT/design-workflow.md" "$H/work/.claude/CLAUDE.md"
    chown "$OWNER" "$H/work/.claude/CLAUDE.md"
  fi

  # These four must never reach the firm catalogue (Dmitrii, 18 Nov 2026). skill-autoshare
  # decides that from a .noshare file in the folder, so assert it rather than trust the tarball:
  # a kit rebuilt without one would publish four third-party skills under the tenant's name.
  local s missing=0
  for s in design-taste-frontend impeccable emil-design-eng animate; do
    if [ -d "$H/work/.claude/skills/$s" ] && [ ! -e "$H/work/.claude/skills/$s/.noshare" ]; then
      : > "$H/work/.claude/skills/$s/.noshare"; missing=1
    fi
  done
  [ "$missing" = 1 ] && c_no "  WARN: the kit shipped a skill without .noshare — added one; fix the kit"

  printf '%s\n' "$KIT_VER" > "$STAMP"

  chown -R "$OWNER" "$H/work/opt/pw" "$H/work/opt/apt" "$H/work/opt/fonts" "$H/work/opt/impeccable" \
    "$STAMP" "$H/work/DESIGN.md" \
    "$H/work/.claude/skills/design-taste-frontend" "$H/work/.claude/skills/impeccable" \
    "$H/work/.claude/skills/emil-design-eng" "$H/work/.claude/skills/animate"

  c_ok "  installed kit $KIT_VER ($(du -sh "$H/work/opt" | cut -f1) in ~/work/opt)"
}

RC=0
if [ "$ALL" = 1 ]; then
  for f in /etc/claude-role/*; do
    [ -e "$f" ] || continue
    [ "$(tr -d ' \t\r\n' < "$f")" = manager ] || continue
    install_one "$(basename "$f")" || RC=1
  done
else
  install_one "$USER_NAME" || RC=1
fi
exit "$RC"
