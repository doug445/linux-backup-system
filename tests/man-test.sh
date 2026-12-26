#!/usr/bin/env bash
#
# linux-backup-system — restore-verified multi-layer Linux backups for every distro and boot layout
# https://github.com/doug445/linux-backup-system
#
# Copyright (c) 2026 William MacKinnon <spilled-bowline0j@icloud.com>
# SPDX-License-Identifier: MIT
#
# Permission is hereby granted, free of charge, to any person obtaining a copy
# of this software and associated documentation files (the "Software"), to deal
# in the Software without restriction, including without limitation the rights
# to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
# copies of the Software, and to permit persons to whom the Software is
# furnished to do so, subject to the following conditions:
#
# The above copyright notice and this permission notice shall be included in all
# copies or substantial portions of the Software.
#
# THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
# IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
# FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
# AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
# LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
# OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
# SOFTWARE.
#
# tests/man-test.sh — the man pages: one for every command that deploy.sh installs,
# readable by groff and whatis, with every option of the command and every setting
# of the configuration file, and installed and removed whole. No root: it installs
# into a temporary directory. Needs groff and man-db (lexgrog).
# Run by sh (dash), zsh or `bash`-less invocation: re-exec under bash — the
# shebang is ignored when a script is handed to another shell by name.
[ -n "${BASH_VERSION:-}" ] || exec bash "$0" "$@"
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE/.." || exit 1
pass=0; fail=0
ok()  { pass=$((pass+1)); echo "  PASS  $*"; }
bad() { fail=$((fail+1)); echo "  FAIL  $*"; }
for c in groff lexgrog; do command -v "$c" >/dev/null || { echo "missing tool: $c (groff, man-db)"; exit 1; }; done
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT

echo "== every command has a page, and every page has a subject"
# The libraries are sourced, deploy.sh is in linux-backup-system(7), and the
# snapper patch is run by deploy.sh.
want="backup-system.conf.5 backup-tray.1 linux-backup-system.7"
for f in ./*.sh; do
    case "$f" in ./deploy.sh|./backup-common.sh|./lib-*.sh) ;; *) want+=" ${f#./}.8" ;; esac
done
want=$(tr ' ' '\n' <<<"$want" | sort); have=$(cd man && ls -- *.[1-8] | sort)
if [ "$want" = "$have" ]; then ok "$(wc -l <<<"$have") pages"; else bad "missing (<) or without a subject (>):"; diff <(echo "$want") <(echo "$have"); fi

echo "== each page"
for p in $have; do
    name="${p%.*}"; sec="${p##*.}"; why=""
    text=$(sed 's/\\f[BIR]//g; s/\\-/-/g; s/\\&//g' "man/$p")
    out=$(groff -man -ww -Tutf8 -z "man/$p" 2>&1); [ -z "$out" ] || why+=" [groff: $out]"
    lexgrog "man/$p" 2>/dev/null | grep -qF "\"$name - " || why+=" [whatis cannot read NAME]"
    grep -q "^\.TH ${name^^} $sec " <<<"$text" || why+=" [.TH is not ${name^^} $sec]"
    while IFS= read -r ref; do
        r="${ref%(*}"; s="${ref##*(}"; s="${s%)}"
        if compgen -G "man/$r.[1-8]" >/dev/null && [ ! -f "man/$r.$s" ]; then why+=" [refers to $ref]"; fi
    done < <(grep -oE '[a-z][a-z0-9.-]*\([1-8]\)' <<<"$text" | sort -u)
    src="$name"; [ "$name" != linux-backup-system ] || src=deploy.sh
    opts=""
    case "$src" in
        restore-rebuild-boot.sh) opts="--dry-run" ;;      # not a case statement
        *.sh) opts=$(grep -vE '^[[:space:]]*#' "$src" | grep -oE '(^[[:space:]]*| in |;; )[-a-z|]*--[a-z][-a-z|]*\)' | grep -oE -- '--[a-z][a-z-]+' | sort -u) ;;
        backup-system.conf) opts=$(sed -n 's/^BX_CONFIG_VARS="\(.*\)"$/\1/p' backup-common.sh | tr ' ' '\n'; grep -oE '^#?[A-Z_]+=' backup-system.conf.example | tr -d '#=') ;;
    esac
    [ "$src" != backup-system.conf ] || [ "$(wc -l <<<"$opts")" -ge 25 ] || why+=" [the list of settings was not found]"
    for o in $opts; do
        grep -qE -- "(^|[^a-zA-Z_-])$o([^a-zA-Z_-]|\$)" <<<"$text" || why+=" [does not mention $o]"
    done
    [ -z "${SHOW_OPTIONS:-}" ] || echo "        $name:" $opts
    if [ -z "$why" ]; then ok "$p"; else bad "$p:$why"; fi
done

echo "== installing"
export BACKUP_SYSTEM_MANDIR="$T/man"
out=$(bash man/install.sh 2>&1); rc=$?; miss=""
for p in $have; do cmp -s "man/$p" "$T/man/man${p##*.}/$p" || miss+=" $p"; done
if [ "$rc" -eq 0 ] && [ -z "$miss" ]; then ok "man/install.sh installs every page"; else bad "man/install.sh: exit $rc, missing:$miss; $out"; fi
bash man/install.sh --uninstall >/dev/null 2>&1; left=$(find "$T/man" -type f)
if [ -z "$left" ]; then ok "--uninstall leaves nothing"; else bad "left behind: $left"; fi
bash man/install.sh --bogus >/dev/null 2>&1; rc=$?
if [ "$rc" -eq 2 ]; then ok "unknown argument -> 2"; else bad "unknown argument -> $rc"; fi
if grep -q '"$SCRIPT_DIR/man/install.sh"' deploy.sh; then ok "deploy.sh installs the pages"; else bad "deploy.sh does not call man/install.sh"; fi

echo; echo "man-test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
