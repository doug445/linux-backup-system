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
# man/install.sh — install the man pages.
#
# deploy.sh runs this. Run it yourself to have the pages without the rest, or to
# take them away again:
#
#   sudo ./man/install.sh
#   sudo ./man/install.sh --uninstall
#
# Start with: man linux-backup-system
# Without installing anything, a page can be read with: man ./man/restore.sh.8
# Run by sh (dash), zsh or `bash`-less invocation: re-exec under bash — the
# shebang is ignored when a script is handed to another shell by name.
[ -n "${BASH_VERSION:-}" ] || exec bash "$0" "$@"
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# BACKUP_SYSTEM_MANDIR is for tests/man-test.sh, and for a prefix of your own.
DEST="${BACKUP_SYSTEM_MANDIR:-/usr/local/share/man}"
UNINSTALL=0
for a in "$@"; do
    case "$a" in
        --uninstall) UNINSTALL=1 ;;
        -h|--help) sed -n '/^# man\/install.sh —/,/^# Without installing/p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown argument: $a" >&2; exit 2 ;;
    esac
done
[ -n "${BACKUP_SYSTEM_MANDIR:-}" ] || [ "$(id -u)" -eq 0 ] || { echo "run as root: sudo $0" >&2; exit 1; }

rc=0; n=0
for p in "$HERE"/*.[1-8]; do
    [ -f "$p" ] || continue
    to="$DEST/man${p##*.}/${p##*/}"
    if (( UNINSTALL )); then rm -f "$to" || { rc=1; continue; }
    else install -D -m 644 "$p" "$to" || { rc=1; continue; }; fi
    n=$((n+1))
done
[ "$n" -gt 0 ] || { echo "no man pages found next to $0" >&2; exit 1; }
if (( UNINSTALL )); then echo "$n man pages removed from $DEST"; else echo "$n man pages installed in $DEST"; fi
exit "$rc"
