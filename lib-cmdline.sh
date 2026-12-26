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
# lib-cmdline.sh — every place a kernel command line lives, and the block-device
# ids it carries.
#
# A restore onto a new disk gives every filesystem and LUKS container a new
# UUID. fstab and crypttab are rewritten for that by the restore scripts, but
# the kernel finds the root — and the initramfs finds the LUKS container — from
# the command line, and the command line lives in many places: BLS / systemd-
# boot entries, /etc/kernel/cmdline and cmdline.d, GRUB_CMDLINE_LINUX and its
# drop-ins, extlinux.conf, cmdline.txt, refind_linux.conf, limine.conf. A
# carrier left naming the old disk means a machine that stops in the initramfs
# after a restore the suite reported as complete.
#
# This library finds every carrier under a root, rewrites old ids to new ones
# in reference positions only (UUID=, PARTUUID=, rd.luks.uuid=, luks.uuid=,
# rd.luks.name=<uuid>=, cryptdevice=UUID=, resume=UUID=, search --fs-uuid) —
# never inside a mapper NAME, which crypttab keeps — and reports references
# that do not match the system's fstab/crypttab or do not exist on this box.
#
# The carrier list is carried over from the author's LinuxLocker
# (bin/lib-boot.sh, MIT), where it is exercised on the in-place-encryption
# side of the same problem. Sourced, never executed; touches nothing unless
# cl_rewrite_ids is called. Works unprivileged on synthetic trees (tests).

# ---------------------------------------------------------------------------
# cl_find_carriers ROOT — "kind<TAB>path" for every command-line carrier found
# under ROOT ("" or "/" for the live system).
# ---------------------------------------------------------------------------
# Sourced from zsh, dash or ksh: this library is bash (arrays, [[ ]], mapfile).
[ -n "${BASH_VERSION:-}" ] || { echo "$(basename -- "${0:-lib}"): needs bash" >&2; return 1 2>/dev/null || exit 1; }
cl_find_carriers() {
    local root="${1%/}" f d
    [ -f "$root/etc/kernel/cmdline" ] && printf 'cmdline\t%s\n' "$root/etc/kernel/cmdline"
    for f in "$root"/etc/cmdline.d/*.conf "$root"/etc/kernel/cmdline.d/*.conf; do
        [ -f "$f" ] && printf 'dropin\t%s\n' "$f"
    done
    for d in /boot /efi /boot/efi; do
        for f in "$root$d"/loader/entries/*.conf; do
            [ -f "$f" ] && printf 'bls\t%s\n' "$f"
        done
    done
    [ -f "$root/etc/default/grub" ] && printf 'grubdefault\t%s\n' "$root/etc/default/grub"
    for f in "$root"/etc/default/grub.d/*.cfg; do
        [ -f "$f" ] && printf 'grubd\t%s\n' "$f"
    done
    for f in "$root/boot/extlinux/extlinux.conf" "$root/boot/extlinux.conf" "$root/extlinux/extlinux.conf"; do
        [ -f "$f" ] && { printf 'extlinux\t%s\n' "$f"; break; }
    done
    # Debian's initramfs-tools reads the resume device from here, not from the
    # command line; a stale one costs a 30-90 s "gave up waiting for suspend/
    # resume device" at every boot.
    [ -f "$root/etc/initramfs-tools/conf.d/resume" ] && printf 'resumeconf\t%s\n' "$root/etc/initramfs-tools/conf.d/resume"
    # RHEL 8 / CentOS 8: BLS entries say "options $kernelopts" and the real
    # command line lives in grubenv (a fixed-size file; a UUID swap keeps its size).
    for f in "$root/boot/grub2/grubenv" "$root/boot/efi/EFI"/*/grubenv; do
        [ -f "$f" ] && grep -qs '^kernelopts=' "$f" && printf 'grubenv\t%s\n' "$f"
    done
    # The GRUB stub on the ESP (Fedora, RHEL, Ubuntu): the signed grubx64.efi
    # reads EFI/<distro>/grub.cfg first, and that stub finds the real /boot by
    # `search --fs-uuid <uuid-of-/boot>` (Fedora) or `search.fs_uuid <uuid>`
    # (Ubuntu). grub2-mkconfig never regenerates it. Restored verbatim onto a
    # new disk it names the OLD /boot and GRUB lands at a prompt — with every
    # other file correct. Only small files: a full grub.cfg there is Debian's
    # real config with GRUB on the ESP, which grub-mkconfig does regenerate.
    # A stub in front of an encrypted /boot may find it with no search at all:
    # `cryptomount -u <id>` + `set prefix=(cryptouuid/<id>)/grub` (a GRUB built
    # with grub-install from source, Fedora 44) — never counted, never rewritten,
    # it unlocked the OLD disk's /boot.
    for f in "$root"/boot/efi/EFI/*/grub.cfg "$root"/efi/EFI/*/grub.cfg "$root"/boot/EFI/*/grub.cfg; do
        [ -f "$f" ] || continue
        case "$f" in */EFI/BOOT/*|*/EFI/Boot/*) continue ;; esac
        [ "$(wc -l < "$f")" -le 40 ] && grep -vE '^[[:space:]]*#' "$f" 2>/dev/null | grep -qE 'search(\.fs_uuid| .*--fs-uuid)|cryptomount[[:space:]]+-u|cryptouuid/' && printf 'grubstub\t%s\n' "$f"
    done
    for f in "$root/boot/syslinux/syslinux.cfg" "$root/boot/syslinux.cfg"; do
        [ -f "$f" ] && { printf 'syslinux\t%s\n' "$f"; break; }
    done
    for f in "$root/boot/firmware/cmdline.txt" "$root/boot/cmdline.txt"; do
        [ -f "$f" ] && { printf 'cmdlinetxt\t%s\n' "$f"; break; }
    done
    # rEFInd reads refind_linux.conf from the directory the kernel is in; a
    # hand-written refind.conf stanza carries `options "root=UUID=..."` too.
    for f in "$root/boot/refind_linux.conf" \
             "$root"/boot/efi/EFI/*/refind_linux.conf \
             "$root"/efi/EFI/*/refind_linux.conf \
             "$root"/boot/EFI/*/refind_linux.conf \
             "$root"/boot/efi/EFI/refind/refind.conf \
             "$root"/efi/EFI/refind/refind.conf \
             "$root"/boot/EFI/refind/refind.conf; do
        [ -f "$f" ] && printf 'refind\t%s\n' "$f"
    done
    # Limine looks beside its EFI app, then /boot/limine/, /boot/, /limine/, /.
    for f in "$root"/boot/limine.conf "$root"/boot/limine.cfg \
             "$root"/boot/limine/limine.conf "$root"/boot/limine/limine.cfg \
             "$root"/boot/efi/EFI/BOOT/limine.conf "$root"/boot/efi/EFI/BOOT/limine.cfg \
             "$root"/efi/EFI/BOOT/limine.conf "$root"/efi/EFI/BOOT/limine.cfg \
             "$root"/boot/EFI/BOOT/limine.conf "$root"/boot/EFI/BOOT/limine.cfg \
             "$root"/boot/efi/limine.conf "$root"/efi/limine.conf \
             "$root"/boot/efi/limine/limine.conf "$root"/efi/limine/limine.conf; do
        [ -f "$f" ] && printf 'limine\t%s\n' "$f"
    done
    # CachyOS / limine-entry-tool regenerate limine.conf from this file.
    [ -f "$root/etc/default/limine" ] && printf 'limine-default\t%s\n' "$root/etc/default/limine"
    return 0
}

# The id reference forms this library understands, as one ERE prefix group.
# Group 1 is the prefix; the id follows. Case-insensitive at the call sites.
# /dev/disk/by-uuid/ and by-partuuid/ paths are references too: root= and
# cryptdevice= in that form were neither reported nor rewritten, so a restore
# stopped in the initramfs with verify having said the carriers agree.
# `search --fs-uuid --set=dev <id>` (Fedora's ESP stub) and `search.fs_uuid
# <id> root` (Ubuntu's) are the two GRUB stub forms. A stub in front of an
# encrypted /boot also names the LUKS container: `cryptomount -u <id>` and the
# dashless `cryptouuid/<id>` device — left stale, it unlocks the OLD disk's /boot.
# grub-mkconfig puts hints between the option and the id — `search --no-floppy
# --fs-uuid --set=root --hint='cryptouuid/…' --hint-efi=hd2,gpt1 <id>` — so any
# --option[=value] may stand there.
CL_REF_PREFIX='(UUID=|(rd\.)?luks\.uuid=(luks-)?|(rd\.)?luks\.name=|--fs-uuid([ ]+--[A-Za-z-]+(=[^ ]*)?)*[= ]+|search\.fs_uuid[ ]+|/dev/disk/by-uuid/|/dev/disk/by-partuuid/|cryptomount[ ]+-u[ ]+|cryptouuid/)'
CL_ID='[0-9a-fA-F]{4,}(-[0-9a-fA-F]{2,}){0,4}'
# In cl_rewrite_ids the character after the id is captured by the group that
# follows the prefix; its number is one more than the prefix's own groups
# (counted here, so adding a form above cannot silently shift it).
CL_TAIL_GROUP=$(( $(printf '%s' "$CL_REF_PREFIX" | tr -cd '(' | wc -c) + 2 ))

# ---------------------------------------------------------------------------
# cl_ids_in_file FILE — "kind<TAB>id" for every id referenced in the file:
# kind is partuuid (PARTUUID=), luks (rd.luks.uuid= / luks.uuid= / rd.luks.name=)
# or uuid (UUID=, --fs-uuid). Comment lines are skipped. Ids print lowercase.
# ---------------------------------------------------------------------------
cl_ids_in_file() {
    local f="$1" m
    [ -r "$f" ] || return 0
    # rd.md.uuid= carries an mdadm array id (8b1c3e8f:1234…), not a
    # filesystem one; its first field looked like a short UUID and was
    # reported as stale on every mdadm host.
    grep -vE '^[[:space:]]*#' "$f" 2>/dev/null \
    | sed -E 's/rd\.md\.uuid=[^ \t"]*//g' \
    | grep -oiE "(PART)?${CL_REF_PREFIX}${CL_ID}" 2>/dev/null \
    | while IFS= read -r m; do
        local low; low=$(printf '%s' "$m" | tr '[:upper:]' '[:lower:]')
        case "$low" in
            /dev/disk/by-partuuid/*)  printf 'partuuid\t%s\n' "${low#/dev/disk/by-partuuid/}" ;;
            /dev/disk/by-uuid/*)      printf 'uuid\t%s\n' "${low#/dev/disk/by-uuid/}" ;;
            search.fs_uuid*)          printf 'uuid\t%s\n' "${low##search.fs_uuid }" ;;
            partuuid=*)               printf 'partuuid\t%s\n' "${low#partuuid=}" ;;
            rd.luks.uuid=luks-*)      printf 'luks\t%s\n' "${low#rd.luks.uuid=luks-}" ;;
            rd.luks.uuid=*)           printf 'luks\t%s\n' "${low#rd.luks.uuid=}" ;;
            luks.uuid=luks-*)         printf 'luks\t%s\n' "${low#luks.uuid=luks-}" ;;
            luks.uuid=*)              printf 'luks\t%s\n' "${low#luks.uuid=}" ;;
            rd.luks.name=*)           printf 'luks\t%s\n' "${low#rd.luks.name=}" ;;
            luks.name=*)              printf 'luks\t%s\n' "${low#luks.name=}" ;;
            uuid=*)                   printf 'uuid\t%s\n' "${low#uuid=}" ;;
            --fs-uuid*)               printf 'uuid\t%s\n' "${low##*[= ]}" ;;
            cryptomount*)             printf 'luks\t%s\n' "${low##* }" ;;
            cryptouuid/*)             m=${low#cryptouuid/}
                                      [ ${#m} -eq 32 ] && m="${m:0:8}-${m:8:4}-${m:12:4}-${m:16:4}-${m:20:12}"
                                      printf 'luks\t%s\n' "$m" ;;
        esac
    done
    return 0
}

# ---------------------------------------------------------------------------
# cl_luks_name_pairs FILE — "id<TAB>name" for every command-line form that
# binds a LUKS container id to the mapper NAME the initramfs will create:
# cryptdevice=UUID=<id>:<name> (Arch encrypt hook), rd.luks.name=<id>=<name>
# and luks.name=<id>=<name> (systemd/dracut). Those hosts declare the root
# container on the command line, not in crypttab, so a restore that maps old
# ids to new ones through crypttab alone never learns the new id for them —
# the mapper name is the bridge to the container the user opened.
# ---------------------------------------------------------------------------
cl_luks_name_pairs() {
    local f="$1" m
    [ -r "$f" ] || return 0
    grep -vE '^[[:space:]]*#' "$f" 2>/dev/null \
    | grep -oiE "(cryptdevice=UUID=|cryptdevice=/dev/disk/by-uuid/|(rd\.)?luks\.name=)${CL_ID}[:=][A-Za-z0-9_.-]+" 2>/dev/null \
    | while IFS= read -r m; do
        m=$(printf '%s' "$m" | tr '[:upper:]' '[:lower:]')
        m=${m#cryptdevice=uuid=}; m=${m#cryptdevice=/dev/disk/by-uuid/}; m=${m#rd.luks.name=}; m=${m#luks.name=}
        printf '%s\t%s\n' "${m%%[:=]*}" "${m#*[:=]}"
    done
    return 0
}

# ---------------------------------------------------------------------------
# cl_rewrite_ids ROOT MAPFILE — rewrite every carrier under ROOT. MAPFILE holds
# "OLD NEW" pairs, one per line (any id kind; comments and blanks ignored).
# Only reference positions change; a mapper name such as /dev/mapper/luks-OLD
# or the name half of rd.luks.name=OLD=luks-OLD is left alone because crypttab
# keeps that name. Files are rewritten through `cat >` so the inode, mode,
# owner and SELinux label survive (matters on /etc and on a FAT ESP). Prints
# "kind<TAB>path" for each file changed. CL_DRY=1 prints what would change and
# writes nothing.
# ---------------------------------------------------------------------------
cl_rewrite_ids() { # cl_rewrite_ids ROOT MAPFILE
    local root="${1%/}" map="$2"
    [ -r "$map" ] || return 1
    cl_find_carriers "$root" | _cl_rewrite_list "$map"
}
# _cl_rewrite_expr MAPFILE — the sed program that rewrites every OLD id of the
# map to its NEW one, in reference positions only.
_cl_rewrite_expr() {
    local old new expr=""
    while read -r old new _; do
        [ -n "$old" ] && [ -n "$new" ] || continue
        case "$old" in \#*) continue ;; esac
        [ "$old" != "$new" ] || continue
        # ERE, GNU sed, case-insensitive: prefix kept (\1), id replaced.
        # '~' delimits: the prefix group carries '/' (/dev/disk/by-uuid/).
        expr="${expr}/^[[:space:]]*#/!s~(${CL_REF_PREFIX})${old}($|[^0-9a-fA-F-])~\\1${new}\\${CL_TAIL_GROUP}~gI;"
        # GRUB's cryptouuid/ device names a LUKS UUID without its dashes
        case "$old$new" in *-*) expr="${expr}/^[[:space:]]*#/!s~(cryptouuid/)${old//-/}($|[^0-9a-fA-F])~\\1${new//-/}\\2~gI;" ;; esac
    done < "$1"
    printf '%s' "$expr"
}
# cl_rewrite_files MAPFILE KIND FILE... — the same rewrite for files that are not
# carriers (a generated grub.cfg); "KIND<TAB>path" for each file changed.
cl_rewrite_files() {
    local map="$1" kind="$2" f
    [ -r "$map" ] || return 1
    shift 2
    for f in "$@"; do printf '%s\t%s\n' "$kind" "$f"; done | _cl_rewrite_list "$map"
}
_cl_rewrite_list() { # stdin: "kind<TAB>path" lines
    local map="$1" kind path tmp expr
    expr=$(_cl_rewrite_expr "$map")
    [ -n "$expr" ] || { cat >/dev/null; return 0; }
    while IFS=$'\t' read -r kind path; do
        [ -f "$path" ] || continue
        tmp="$(mktemp "$(dirname "$path")/.lbs-cl.XXXXXX")" || return 1
        # A sed that fails must never leave an emptied carrier behind.
        if ! sed -E "$expr" "$path" > "$tmp"; then rm -f "$tmp"; echo "cl_rewrite_ids: sed failed on $path" >&2; return 1; fi
        if cmp -s "$path" "$tmp"; then rm -f "$tmp"; continue; fi
        if [ "${CL_DRY:-0}" = 1 ]; then
            printf '%s\t%s\n' "$kind" "$path"; rm -f "$tmp"; continue
        fi
        cat "$tmp" > "$path" && rm -f "$tmp"
        printf '%s\t%s\n' "$kind" "$path"
    done
    return 0
}

# ---------------------------------------------------------------------------
# cl_expected_ids ROOT — the ids ROOT's own fstab and crypttab declare, one per
# line, lowercase: every UUID=/PARTUUID= in fstab's device column, every UUID=
# in crypttab's device column. The set a carrier must agree with.
# ---------------------------------------------------------------------------
cl_expected_ids() {
    local root="${1%/}" f
    # Quoted values, /dev/disk/by-(part)uuid/ paths (openSUSE's YaST writes
    # crypttab that way) and Arch's crypttab.initramfs all count.
    { [ -r "$root/etc/fstab" ] && awk '$1 !~ /^#/ {d=$1; gsub(/"/, "", d); sub(/^\/dev\/disk\/by-(part)?uuid\//, "", d); sub(/^(PART)?UUID=/, "", d); if (d ~ /^[0-9a-fA-F]{4,}(-[0-9a-fA-F]{2,}){0,4}$/) print d}' "$root/etc/fstab"
      for f in "$root/etc/crypttab" "$root/etc/crypttab.initramfs"; do
          [ -r "$f" ] && awk '$1 !~ /^#/ && NF >= 2 {d=$2; gsub(/"/, "", d); sub(/^\/dev\/disk\/by-(part)?uuid\//, "", d); sub(/^(PART)?UUID=/, "", d); if (d ~ /^[0-9a-fA-F]{4,}(-[0-9a-fA-F]{2,}){0,4}$/) print d}' "$f"
      done
    } 2>/dev/null | tr '[:upper:]' '[:lower:]' | sort -u
    return 0
}

# ---------------------------------------------------------------------------
# cl_carrier_mismatches ROOT — "kind<TAB>path<TAB>refkind<TAB>id" for every id a
# carrier references that fstab/crypttab under the same ROOT do not declare.
# Empty output means every command line agrees with the system's own tables.
# Used by backup-verify.sh on files extracted from an archive, and by the
# restore scripts before the reboot.
# ---------------------------------------------------------------------------
cl_carrier_mismatches() {
    local root="${1%/}" expected kind path rk id
    # CL_EXTRA_EXPECTED: ids declared by other means — the root filesystem when
    # fstab mounts it by mapper path, the one a swapfile's resume= names.
    expected=" $(cl_expected_ids "$root" | tr '\n' ' ') $(printf '%s' "${CL_EXTRA_EXPECTED:-}" | tr '[:upper:]' '[:lower:]') "
    while IFS=$'\t' read -r kind path; do
        while IFS=$'\t' read -r rk id; do
            [ -n "$id" ] || continue
            case "$expected" in *" $id "*) ;; *) printf '%s\t%s\t%s\t%s\n' "$kind" "$path" "$rk" "$id" ;; esac
        done < <(cl_ids_in_file "$path")
    done < <(cl_find_carriers "$root")
    return 0
}

# ---------------------------------------------------------------------------
# fstab / crypttab device references, parsed BY FIELD. A device column is
# KIND=VALUE — UUID, PARTUUID, LABEL or PARTLABEL, optionally quoted — or
# anything else (a path such as /dev/mapper/x or /swapfile), reported as kind
# PATH. The restore scripts once matched "UUID=" as a substring: that also hit
# the tail of "PARTUUID=", and a filesystem UUID was written where a partition
# UUID belongs.
# ---------------------------------------------------------------------------
_CL_REF_AWK='function ref(d,  k) {
    gsub(/"/, "", d)
    if (match(d, /^(UUID|PARTUUID|LABEL|PARTLABEL)=/)) { k = substr(d, 1, RLENGTH - 1); return k "\t" substr(d, RLENGTH + 1) }
    return "PATH\t" d
}'

# cl_table_refs FILE COL — "KIND<TAB>VALUE" of device column COL (fstab 1,
# crypttab 2) on every active line.
cl_table_refs() {
    [ -r "$1" ] || return 0
    awk -v c="$2" "$_CL_REF_AWK"' $1 !~ /^#/ && NF >= c { print ref($c) }' "$1"
}

# cl_fstab_ref FSTAB MOUNT — "KIND<TAB>VALUE" of the entry mounted at MOUNT;
# MOUNT "swap" means the first swap entry. Empty when there is none.
cl_fstab_ref() {
    [ -r "$1" ] || return 0
    awk -v m="$2" "$_CL_REF_AWK"' $1 !~ /^#/ && NF >= 3 && ($2 == m || (m == "swap" && $3 == "swap")) { print ref($1); exit }' "$1"
}

# cl_crypttab_ref CRYPTTAB NAME — "KIND<TAB>VALUE" of mapping NAME's device.
cl_crypttab_ref() {
    [ -r "$1" ] || return 0
    awk -v n="$2" "$_CL_REF_AWK"' $1 == n && NF >= 2 { print ref($2); exit }' "$1"
}

# cl_table_set_ref FILE COL KIND OLD NEW — on every active line whose column
# COL is exactly KIND=OLD (quoted or not), write KIND=NEW. Every line, as btrfs
# subvolumes share one UUID. Nothing else changes: other columns, whitespace
# and comments are kept byte for byte, and the file through `cat >` keeps its
# inode, mode and label.
cl_table_set_ref() {
    local f="$1" tmp
    [ -f "$f" ] || return 1
    tmp="$(mktemp "$(dirname "$f")/.lbs-tab.XXXXXX")" || return 1
    awk -v c="$2" -v k="$3" -v o="$4" -v n="$5" '
        $1 !~ /^#/ && NF >= c {
            d = $c; gsub(/"/, "", d)
            if (d == k "=" o) {
                line = $0; out = ""; i = 0
                while (match(line, /[^ \t]+/)) {
                    i++
                    out = out substr(line, 1, RSTART - 1) (i == c ? k "=" n : substr(line, RSTART, RLENGTH))
                    line = substr(line, RSTART + RLENGTH)
                }
                $0 = out line
            }
        }
        { print }' "$f" > "$tmp" || { rm -f "$tmp"; return 1; }
    cat "$tmp" > "$f"; rm -f "$tmp"
}

# cl_ref_exists KIND VALUE — does a device with this reference exist now?
# PATH is not checked (always true). CL_ID_EXISTS_CMD overrides it (tests).
cl_ref_exists() {
    local kind="$1" val="$2"
    [ "$kind" = PATH ] && return 0
    if [ -n "${CL_ID_EXISTS_CMD:-}" ]; then "$CL_ID_EXISTS_CMD" "$(printf '%s' "$kind" | tr '[:upper:]' '[:lower:]')" "$val"; return; fi
    [ -n "$(blkid -t "$kind=$val" -o device 2>/dev/null)" ]
}

# ---------------------------------------------------------------------------
# cl_id_exists KIND ID — does this id exist on the running system? Uses blkid;
# CL_ID_EXISTS_CMD overrides it (tests): a command given KIND ID.
# ---------------------------------------------------------------------------
cl_id_exists() {
    local kind="$1" id="$2"
    if [ -n "${CL_ID_EXISTS_CMD:-}" ]; then "$CL_ID_EXISTS_CMD" "$kind" "$id"; return; fi
    # Ids arrive lowercase (cl_ids_in_file); blkid matches a FAT volume id
    # (EBA1-A977) only in its own upper case.
    case "$kind" in
        partuuid) [ -n "$(blkid -t "PARTUUID=$id" -o device 2>/dev/null)" ] ;;
        *)        blkid -U "$id" >/dev/null 2>&1 || blkid -U "$(printf '%s' "$id" | tr '[:lower:]' '[:upper:]')" >/dev/null 2>&1 ;;
    esac
}

# cl_stale_ids ROOT — "kind<TAB>path<TAB>refkind<TAB>id" for every referenced id
# that does not exist on this system. Run from a live system against the
# restored target, after the rewrite: anything printed will not boot.
cl_stale_ids() {
    local root="${1%/}" kind path rk id
    while IFS=$'\t' read -r kind path; do
        while IFS=$'\t' read -r rk id; do
            [ -n "$id" ] || continue
            cl_id_exists "$rk" "$id" || printf '%s\t%s\t%s\t%s\n' "$kind" "$path" "$rk" "$id"
        done < <(cl_ids_in_file "$path")
    done < <(cl_find_carriers "$root")
    return 0
}

# ---------------------------------------------------------------------------
# The ROOT's LUKS container, as the restored system's boot declares it.
#
# A restore maps old container ids to new ones through crypttab and through
# mapper names; neither reaches the root container when the machine still has
# the old disk installed (a second-disk restore, a test bed, a disk swap done
# in place): its old id still exists on this machine, so nothing looks stale,
# and the new container cannot be opened under the old mapper name because
# the running system holds that name. The command line then keeps the OLD id —
# and the restored disk boots by unlocking, and running from, the OLD disk.
#
# cl_root_luks_id ROOT — the old root container id (lowercase), or nothing.
#   1. root=/dev/mapper/<name> → the id bound to <name> by rd.luks.name= /
#      luks.name= / cryptdevice=UUID=<id>:<name>, or by a crypttab.initramfs /
#      crypttab line "<name> UUID=<id>";
#   2. else exactly one LUKS id across the command lines and crypttab.initramfs
#      (root=UUID=<fs> on the only container the initramfs opens).
# ---------------------------------------------------------------------------
cl_root_luks_id() {
    local root="${1%/}" name="" id="" f ids
    local files=()
    # Not the ESP GRUB stub: its `cryptomount -u` opens /boot, never the root —
    # counted, a stub in front of an encrypted /boot made two LUKS ids and the
    # root container went unmapped.
    while IFS=$'\t' read -r _k f; do [ "$_k" = grubstub ] || files+=("$f"); done < <(cl_find_carriers "$root")
    [ ${#files[@]} -gt 0 ] || return 0
    name=$(grep -vhE '^[[:space:]]*#' "${files[@]}" 2>/dev/null | grep -ohE 'root=/dev/mapper/[A-Za-z0-9_.:-]+' | head -1 | sed 's#^root=/dev/mapper/##')
    if [ -n "$name" ]; then
        id=$(for f in "${files[@]}"; do cl_luks_name_pairs "$f"; done | awk -F'\t' -v n="$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]')" '$2==n {print $1; exit}')
        if [ -z "$id" ]; then
            for f in "$root/etc/crypttab.initramfs" "$root/etc/crypttab"; do
                [ -r "$f" ] || continue
                id=$(cl_crypttab_ref "$f" "$name" | awk -F'\t' '$1=="UUID"{print tolower($2)}')
                [ -n "$id" ] && break
            done
        fi
        [ -n "$id" ] && { printf '%s\n' "$id"; return 0; }
    fi
    ids=$( { for f in "${files[@]}"; do cl_ids_in_file "$f"; done | awk -F'\t' '$1=="luks"{print $2}'
             for f in "${files[@]}"; do cl_luks_name_pairs "$f"; done | cut -f1
             [ -r "$root/etc/crypttab.initramfs" ] && cl_table_refs "$root/etc/crypttab.initramfs" 2 | awk -F'\t' '$1=="UUID"{print tolower($2)}'
           } | sort -u)
    [ "$(printf '%s' "$ids" | grep -c .)" = 1 ] && printf '%s\n' "$ids"
    return 0
}

# ---------------------------------------------------------------------------
# cl_root_fs_id ROOT — the root FILESYSTEM id the command lines boot
# (root=UUID=<id>, root=/dev/disk/by-uuid/<id>), lowercase, or nothing. Where
# fstab mounts / by a mapper path (/dev/mapper/fedora_crypt, a volume group)
# the command line is the only place that id is written down: fstab gives no old
# id to map, and a restore left root=UUID=<old> in every boot entry. Only when
# all carriers name the same one; two different ids are not guessed between.
# ---------------------------------------------------------------------------
cl_root_fs_id() {
    local root="${1%/}" _k f ids
    ids=$(while IFS=$'\t' read -r _k f; do
              [ "$_k" = grubstub ] && continue
              grep -vE '^[[:space:]]*#' "$f" 2>/dev/null \
              | grep -oiE "(^|[[:space:]\"'])root=(UUID=|/dev/disk/by-uuid/)${CL_ID}" \
              | sed -E 's~^.*(=|/)~~' | tr '[:upper:]' '[:lower:]'
          done < <(cl_find_carriers "$root") | sort -u)
    [ "$(printf '%s' "$ids" | grep -c .)" = 1 ] && printf '%s\n' "$ids"
    return 0
}

# ---------------------------------------------------------------------------
# Hibernation into a SWAPFILE: resume=UUID=<the filesystem holding the file>
# plus resume_offset=<physical block of the file>. Neither survives a restore:
# the filesystem UUID is new, the file is re-created (active swapfiles are
# never in a file-level backup) and its blocks are elsewhere. A stale
# resume_offset makes the initramfs read a hibernation image from arbitrary
# blocks; with the old disk still installed, a stale UUID points at the OLD
# disk's filesystem.
# cl_resume_file_ref ROOT — "id<TAB>offset" when a carrier has both
#   resume=UUID=<id> and resume_offset=<n>; nothing otherwise.
# cl_set_resume_offset ROOT NEW — rewrite every resume_offset= in the carriers
#   (comment lines untouched; CL_DRY=1 lists, writes nothing). Prints
#   "kind<TAB>path" per file changed.
# ---------------------------------------------------------------------------
cl_resume_file_ref() {
    local root="${1%/}" _k f id off
    while IFS=$'\t' read -r _k f; do
        id=$(grep -vE '^[[:space:]]*#' "$f" 2>/dev/null | grep -oiE "resume=UUID=${CL_ID}" | head -1 | sed 's/^resume=UUID=//I' | tr '[:upper:]' '[:lower:]')
        off=$(grep -vE '^[[:space:]]*#' "$f" 2>/dev/null | grep -oE 'resume_offset=[0-9]+' | head -1 | cut -d= -f2)
        [ -n "$id" ] && [ -n "$off" ] && { printf '%s\t%s\n' "$id" "$off"; return 0; }
    done < <(cl_find_carriers "$root")
    return 0
}
cl_set_resume_offset() {
    local root="${1%/}" new="$2" kind path tmp
    case "$new" in ''|*[!0-9]*) return 1 ;; esac
    while IFS=$'\t' read -r kind path; do
        grep -qE 'resume_offset=[0-9]+' "$path" 2>/dev/null || continue
        tmp="$(mktemp "$(dirname "$path")/.lbs-ro.XXXXXX")" || return 1
        if ! sed -E "/^[[:space:]]*#/!s/resume_offset=[0-9]+/resume_offset=$new/g" "$path" > "$tmp"; then rm -f "$tmp"; return 1; fi
        if cmp -s "$path" "$tmp"; then rm -f "$tmp"; continue; fi
        if [ "${CL_DRY:-0}" = 1 ]; then rm -f "$tmp"; printf '%s\t%s\n' "$kind" "$path"; continue; fi
        cat "$tmp" > "$path" && rm -f "$tmp"
        printf '%s\t%s\n' "$kind" "$path"
    done < <(cl_find_carriers "$root")
    return 0
}

# ---------------------------------------------------------------------------
# cl_ref_disk KIND VALUE — the whole disk the referenced device sits on (through
# LUKS/LVM and partitions), or nothing. KIND: uuid | partuuid | luks | UUID |
# PARTUUID | LABEL | PARTLABEL. CL_REF_DISK_CMD overrides it (tests): a command
# given KIND VALUE that prints a disk path.
# Used after a restore: a reference that EXISTS but resolves to a disk other
# than the restore target means the restored system would boot from — or
# mount, or unlock — the old disk that is still installed.
# ---------------------------------------------------------------------------
cl_ref_disk() {
    local kind val dev kn sl pk
    kind=$(printf '%s' "$1" | tr '[:lower:]' '[:upper:]'); val="$2"
    if [ -n "${CL_REF_DISK_CMD:-}" ]; then "$CL_REF_DISK_CMD" "$kind" "$val"; return; fi
    case "$kind" in LUKS) kind=UUID ;; esac
    dev=$(blkid -t "$kind=$val" -o device 2>/dev/null | head -1)
    # a FAT volume id matches only upper case; carrier ids arrive lowercase
    [ -n "$dev" ] || dev=$(blkid -t "$kind=$(printf '%s' "$val" | tr '[:lower:]' '[:upper:]')" -o device 2>/dev/null | head -1)
    [ -n "$dev" ] || return 0
    kn=$(basename "$(readlink -f "$dev")")
    while :; do
        sl=$(ls "/sys/block/$kn/slaves" 2>/dev/null | head -1 || true)
        if [ -n "$sl" ]; then kn="$sl"; continue; fi
        pk=$(lsblk -dno PKNAME "/dev/$kn" 2>/dev/null | head -1 || true)
        if [ -n "$pk" ]; then kn="$pk"; continue; fi
        break
    done
    printf '/dev/%s\n' "$kn"
}

# cl_refs_off_target ROOT "DISK..." — "where<TAB>kind<TAB>id<TAB>disk" for every
# id in a carrier, crypttab.initramfs, or an fstab line for / /boot /efi
# /boot/efi /home, that resolves to a disk NOT in the space-separated list.
# Ids that resolve to nothing are left to cl_stale_ids.
cl_refs_off_target() {
    local root="${1%/}" disks=" $2 " _k f rk id d k v mnt
    {
        while IFS=$'\t' read -r _k f; do
            while IFS=$'\t' read -r rk id; do printf '%s\t%s\t%s\n' "${f#"$root"}" "$rk" "$id"; done < <(cl_ids_in_file "$f")
        done < <(cl_find_carriers "$root")
        [ -r "$root/etc/crypttab.initramfs" ] && cl_table_refs "$root/etc/crypttab.initramfs" 2 \
            | while IFS=$'\t' read -r k v; do [ "$k" = PATH ] || printf '/etc/crypttab.initramfs\t%s\t%s\n' "$k" "$v"; done
        # /etc/crypttab too — Debian's initramfs is built from it — minus the data
        # drives the boot does not wait for (noauto/nofail). An entry still naming
        # the old disk's container, with that disk installed, unlocks the OLD root.
        [ -r "$root/etc/crypttab" ] && awk "$_CL_REF_AWK"' $1 !~ /^#/ && NF >= 2 { o = "," $4 ","; if (o ~ /,(noauto|nofail),/) next; print $1 "\t" ref($2) }' "$root/etc/crypttab" \
            | while IFS=$'\t' read -r n k v; do [ "$k" = PATH ] || printf '/etc/crypttab(%s)\t%s\t%s\n' "$n" "$k" "$v"; done
        [ -r "$root/etc/fstab" ] && awk "$_CL_REF_AWK"' $1 !~ /^#/ && NF >= 3 && ($2=="/" || $2=="/boot" || $2=="/efi" || $2=="/boot/efi" || $2=="/home") { print $2 "\t" ref($1) }' "$root/etc/fstab" \
            | while IFS=$'\t' read -r mnt k v; do [ "$k" = PATH ] || printf '/etc/fstab(%s)\t%s\t%s\n' "$mnt" "$k" "$v"; done
    } | sort -u | while IFS=$'\t' read -r f rk id; do
        d=$(cl_ref_disk "$rk" "$id")
        [ -n "$d" ] || continue
        case "$disks" in *" $d "*) ;; *) printf '%s\t%s\t%s\t%s\n' "$f" "$rk" "$id" "$d" ;; esac
    done
    return 0
}

# ---------------------------------------------------------------------------
# cl_crypttab_optional FILE NAME — true when crypttab entry NAME carries noauto
# or nofail: a data drive the boot does not wait for. After a restore onto a
# different machine or disk it is normally not connected, and that is not a
# boot failure.
# ---------------------------------------------------------------------------
cl_crypttab_optional() {
    [ -r "$1" ] || return 1
    awk -v n="$2" '$1 !~ /^#/ && $1 == n { o = "," $4 ","; if (o ~ /,(noauto|nofail),/) opt = 1; found = 1; exit } END { exit !(found && opt) }' "$1"
}

# cl_fstab_optional FSTAB KIND VALUE — true when every fstab entry whose
# device is KIND=VALUE is one the boot does not wait for (noauto or nofail) and
# none mounts a boot-chain path. An exFAT drive behind x-systemd.automount
# (nofail,noauto) unplugged at restore time failed the restore's verification
# — "the restored disk is NOT ready to boot" — while the same drive's crypttab
# twin was rightly only a warning.
cl_fstab_optional() {
    [ -r "$1" ] || return 1
    awk -v k="$2" -v v="$3" "$_CL_REF_AWK"'
        $1 !~ /^#/ && NF >= 2 && ref($1) == k "\t" v {
            found = 1; o = "," $4 ","
            if (o !~ /,(noauto|nofail),/) req = 1
            if ($2 ~ /^\/(boot(\/efi)?|efi|usr|var|home)?$/) req = 1
        }
        END { exit !(found && !req) }' "$1"
}

# ---------------------------------------------------------------------------
# cl_uki_cmdline FILE — the .cmdline section a Unified Kernel Image carries,
# NUL-stripped, on one line; nothing when the file is not a PE image or has no
# .cmdline. Read by python3 from the PE section table (no binutils needed on a
# live USB), objcopy as the fallback.
#
# A UKI is a carrier no file rewrite reaches: its command line is inside a
# signed binary. The restore rebuilds the UKIs its generator knows about; a
# hand-built one (a rescue image, one from an old preset) keeps the old disk's
# ids and, with the old disk still installed, boots it.
# ---------------------------------------------------------------------------
cl_uki_cmdline() {
    local f="$1" out
    [ -r "$f" ] || return 0
    if command -v python3 >/dev/null 2>&1; then
        out=$(python3 - "$f" 2>/dev/null <<'PY'
import struct, sys
with open(sys.argv[1], "rb") as fh:
    d = fh.read(4096)
    if d[:2] != b"MZ": sys.exit(0)
    pe = struct.unpack_from("<I", d, 0x3c)[0]
    fh.seek(pe); h = fh.read(24)
    if h[:4] != b"PE\0\0": sys.exit(0)
    nsec, = struct.unpack_from("<H", h, 6); optsz, = struct.unpack_from("<H", h, 20)
    fh.seek(pe + 24 + optsz); tab = fh.read(40 * nsec)
    for i in range(nsec):
        name, vsize, _va, rawsz, rawptr = struct.unpack_from("<8sIIII", tab, 40 * i)
        if name.rstrip(b"\0") == b".cmdline":
            fh.seek(rawptr)
            sys.stdout.write(fh.read(min(vsize or rawsz, rawsz)).replace(b"\0", b"").decode("utf-8", "replace").strip())
            break
PY
)
    elif command -v objcopy >/dev/null 2>&1; then
        local t; t=$(mktemp); objcopy -O binary --only-section=.cmdline "$f" "$t" 2>/dev/null && out=$(tr -d '\0' < "$t"); rm -f "$t"
    fi
    [ -n "${out:-}" ] && printf '%s\n' "$out" | tr '\n' ' ' | sed 's/ *$//'
    echo
    return 0
}

# cl_ukis ROOT — every UKI under ROOT's boot directories, one path per line.
cl_ukis() {
    local root="${1%/}" d f
    for d in /boot /efi /boot/efi; do
        for f in "$root$d"/EFI/Linux/*.efi "$root$d"/EFI/Linux/*.EFI; do [ -f "$f" ] && printf '%s\n' "$f"; done
    done | sort -u
    return 0
}

# ---------------------------------------------------------------------------
# GRUB's own files, beyond the command-line carriers.
#
# cl_grub_cfgs ROOT — every full GRUB configuration under ROOT, one path per
# line: /boot/grub/grub.cfg, /boot/grub2/grub.cfg, and a Debian-style full
# config on the ESP. Not carriers: they also name other disks (os-prober
# entries), so they are rewritten through the id map but never checked against
# fstab. Which one the loader reads depends on the GRUB that built it — a
# from-source GRUB reads /boot/grub/ on a distro that generates /boot/grub2/ —
# so every one of them is rewritten and verified.
#
# cl_efi_loaders ROOT — every EFI binary under ROOT's ESP locations.
#
# cl_efi_embedded_ids FILE — "kind<TAB>id" for every id in the early config a
# GRUB core image carries (grub-install / grub-mkimage -c): `cryptomount -u`,
# the `(cryptouuid/…)` prefix, `search --fs-uuid`. No file rewrite reaches it;
# the image has to be built again.
#
# cl_old_ids_in MAPFILE IDFILE — the OLD ids of the map that IDFILE's
# "kind<TAB>id" lines still name: what still points at the source disk.
# ---------------------------------------------------------------------------
cl_grub_cfgs() {
    local root="${1%/}" f
    for f in "$root/boot/grub/grub.cfg" "$root/boot/grub2/grub.cfg"; do [ -f "$f" ] && printf '%s\n' "$f"; done
    for f in "$root"/boot/efi/EFI/*/grub.cfg "$root"/efi/EFI/*/grub.cfg "$root"/boot/EFI/*/grub.cfg; do
        [ -f "$f" ] && [ "$(wc -l < "$f")" -gt 40 ] && printf '%s\n' "$f"
    done
    return 0
}
cl_efi_loaders() {
    local root="${1%/}" d
    for d in /boot/efi /efi /boot; do
        [ -d "$root$d/EFI" ] || continue
        find "$root$d/EFI" -maxdepth 2 -type f -iname '*.efi' 2>/dev/null
    done | sort -u
    return 0
}
cl_efi_embedded_ids() {
    local f="$1" t
    [ -r "$f" ] || return 0
    t=$(mktemp) || return 0
    # || true: most images carry no early config, and the restore scripts run
    # under set -e — grep's "no match" ended the whole check at the first shim.
    LC_ALL=C grep -a -oiE "${CL_REF_PREFIX}${CL_ID}" "$f" > "$t" 2>/dev/null || true
    cl_ids_in_file "$t"
    rm -f "$t"
    return 0
}
cl_old_ids_in() {
    local map="$1" ids="$2"
    [ -r "$map" ] && [ -r "$ids" ] || return 0
    awk 'NR==FNR { if ($1 !~ /^#/ && $2 != "" && tolower($1) != tolower($2)) old[tolower($1)] = 1; next }
         ($2 in old) && !seen[$2]++ { print $2 }' "$map" FS='\t' "$ids"
    return 0
}

# ---------------------------------------------------------------------------
# cl_grub_boot_findings ROOT MAPFILE — after a restore: "LEVEL<TAB>message" lines
# (INFO, OK, WARN, FAIL) for GRUB's own files under ROOT.
#   - every full grub.cfg: an id the map says belongs to the SOURCE disk is a
#     FAIL (its disk may still be installed: "found" is not "right"); an id no
#     device has is a FAIL in the first config, a WARN in the others (a second
#     config may be a leftover no loader reads);
#   - every EFI binary's early config: a source-disk id is a FAIL — the image
#     unlocks or searches the OLD disk and has to be built again.
# ---------------------------------------------------------------------------
cl_grub_boot_findings() {
    # The restore scripts run under set -e, and a process substitution inherits
    # it: every grep "no match" below (an image with no early config, a config
    # with no ids) ended the check silently. Its own errexit is off.
    local -; set +e
    local root="${1%/}" map="$2" cfg f t old rk id first=1 n=0
    t=$(mktemp) || return 0
    while read -r cfg; do
        [ -n "$cfg" ] || continue
        printf 'INFO\tVerifying GRUB config (%s)...\n' "${cfg#"$root"}"
        cl_ids_in_file "$cfg" > "$t"
        old=$(cl_old_ids_in "$map" "$t" | tr '\n' ' ')
        [ -n "$old" ] && printf 'FAIL\t%s still names the SOURCE disk: %s— GRUB would unlock, search or boot the old disk\n' "${cfg#"$root"}" "$old"
        while IFS=$'\t' read -r rk id; do
            [ -n "$id" ] || continue
            case " $old " in *" $id "*) continue ;; esac
            if cl_id_exists "$rk" "$id"; then printf 'OK\tGRUB %s %s found\n' "$rk" "$id"
            elif [ "$first" = 1 ]; then printf 'FAIL\tGRUB %s %s (%s) NOT FOUND on any device\n' "$rk" "$id" "${cfg#"$root"}"
            else printf 'WARN\tGRUB %s %s (%s) not found on any device — harmless if no loader reads this config\n' "$rk" "$id" "${cfg#"$root"}"; fi
        done < <(sort -u "$t")
        first=0
    done < <(cl_grub_cfgs "$root")
    while read -r f; do
        [ -n "$f" ] || continue
        cl_efi_embedded_ids "$f" > "$t"
        [ -s "$t" ] || continue
        n=$((n + 1))
        old=$(cl_old_ids_in "$map" "$t" | tr '\n' ' ')
        if [ -n "$old" ]; then printf 'FAIL\t%s carries an early config naming the SOURCE disk: %s— rebuild it for this disk (grub-install)\n' "${f#"$root"}" "$old"
        else printf 'OK\t%s: early config names this disk\n' "${f#"$root"}"; fi
    done < <(cl_efi_loaders "$root")
    rm -f "$t"
    return 0
}
