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
# restore-rebuild-boot.sh — rebuild the boot chain after a file restore.
#
# Universal across bootloaders and kernel forms. Run INSIDE the restored system
# (the restore scripts copy it into $TARGET and execute it under chroot; it can
# also be run standalone inside an arch-chroot, or with --dry-run on a live
# system to see what it WOULD do). It detects everything from the system it runs
# in — distro, arch, kernels, LUKS, ESP, bootloader and kernel form — so it needs
# no arguments beyond the optional --dry-run.
#
# Handles:
#   - initramfs: dracut / update-initramfs / mkinitcpio
#   - UKI (unified kernel image): kernel-install / dracut --uefi / mkinitcpio, or
#     update-initramfs where the host's own hook builds the UKIs (Debian family)
#   - bootloader: GRUB (EFI + BIOS, x86_64/aarch64), systemd-boot (bootctl),
#     Limine and rEFInd (untested on metal), with a firmware boot entry
#   - encrypted /boot: enables GRUB cryptodisk; warns when no GRUB has the argon2 module (2.14+) for an argon2 /boot
#
# Usage:  restore-rebuild-boot.sh [--dry-run]
# Run by sh (dash), zsh or `bash`-less invocation: re-exec under bash — the
# shebang is ignored when a script is handed to another shell by name.
[ -n "${BASH_VERSION:-}" ] || exec bash "$0" "$@"
set -uo pipefail

DRY=          # empty, not 0: ${DRY:+...} treats the string "0" as set
# RESTORE_NO_NVRAM=1 (set by the restore scripts when they run from an
# installed system): write no firmware boot entry — install the loaders at the
# removable-media fallback path the firmware boots from its boot menu, and
# leave this machine's boot order alone.
NO_NVRAM="${RESTORE_NO_NVRAM:-0}"
# Refused, not ignored: a mistyped --dry-run used to rebuild the boot chain of
# the running system for real.
for a in "$@"; do
    case "$a" in
        --dry-run|-n) DRY=1 ;;
        -h|--help) sed -n '27,44p' "$0"; exit 0 ;;
        *) echo "unknown argument: $a (only --dry-run)" >&2; exit 2 ;;
    esac
done

say()  { echo "[rebuild-boot]${DRY:+ [DRY]} $*"; }
warn() { echo "[rebuild-boot]${DRY:+ [DRY]} WARNING: $*"; }
# run: log the command; execute it unless --dry-run.
run()  { if (( DRY )); then echo "[rebuild-boot] [DRY] would: $*"; else echo "[rebuild-boot] + $*"; "$@"; fi; }
# runsh: same, for a shell snippet (redirections/pipes).
runsh(){ if (( DRY )); then echo "[rebuild-boot] [DRY] would: $1"; else echo "[rebuild-boot] + $1"; bash -c "$1"; fi; }

# ---------------------------------------------------------------------------
# Detect the system we are rebuilding.
# ---------------------------------------------------------------------------
DISTRO_FAMILY=unknown
if [ -f /etc/os-release ]; then
    . /etc/os-release
    case "${ID:-}${ID_LIKE:-}" in
        *debian*|*ubuntu*|*mint*) DISTRO_FAMILY=debian ;;
        *fedora*|*rhel*|*centos*) DISTRO_FAMILY=fedora ;;
        *arch*)                   DISTRO_FAMILY=arch ;;
        *suse*|*sles*)            DISTRO_FAMILY=suse ;;
    esac
fi
ARCH=$(uname -m)

# Kernel versions = the module directories present in the restored system.
mapfile -t KVERS < <(ls -1 /lib/modules 2>/dev/null)

# LUKS in use? (any active crypttab entry in the restored system)
HAS_LUKS=false
grep -qsvE '^\s*#|^\s*$' /etc/crypttab 2>/dev/null && HAS_LUKS=true

# ESP mountpoint.
ESP=""
for e in /boot/efi /efi /boot/firmware; do mountpoint -q "$e" 2>/dev/null && { ESP="$e"; break; }; done
[ -z "$ESP" ] && { for e in /boot/efi /efi; do [ -d "$e/EFI" ] && { ESP="$e"; break; }; done; }
IS_EFI=false; [ -d /sys/firmware/efi ] && IS_EFI=true

# Partition type as firmware and systemd-boot see it: esp | xbootldr | other | unknown.
ptkind() {
    local pt; pt=$(lsblk -dno PARTTYPE "$1" 2>/dev/null | head -1 | tr -d ' ' | tr '[:upper:]' '[:lower:]')
    case "$pt" in
        c12a7328-f81f-11d2-ba4b-00a0c93ec93b|0xef) echo esp ;;
        bc13c2ff-59e6-4262-a352-b275fd6f7172|0xea) echo xbootldr ;;
        "") echo unknown ;;
        *) echo other ;;
    esac
}
# /boot itself may be the ESP (systemd-boot on Arch mounts it there): vfat,
# typed EFI System — or, untyped, holding EFI/ — and no dedicated ESP found.
BOOT_KIND=""
# A GRUB system reads its own /boot (any type); the XBOOTLDR check is for systemd-boot.
USES_GRUB_HINT=false
{ [ -f /boot/grub2/grub.cfg ] || [ -f /boot/grub/grub.cfg ]; } && USES_GRUB_HINT=true
if [ "$(findmnt -no FSTYPE /boot 2>/dev/null)" = vfat ]; then
    BOOT_KIND=$(ptkind "$(findmnt -no SOURCE /boot 2>/dev/null)")
    if [ -z "$ESP" ] && { [ "$BOOT_KIND" = esp ] || { [ "$BOOT_KIND" = unknown ] && [ -d /boot/EFI ]; }; }; then
        ESP=/boot
    fi
fi
# Awareness checks for the NEW disk: the firmware only boots an ESP it can
# recognise, and systemd-boot only reads entries from a /boot typed XBOOTLDR.
if [ "$IS_EFI" = true ] && [ -n "$ESP" ] && mountpoint -q "$ESP" 2>/dev/null; then
    esp_kind=$(ptkind "$(findmnt -no SOURCE "$ESP" 2>/dev/null)")
    case "$esp_kind" in
        esp)     say "ESP $ESP: partition type EFI System — OK" ;;
        unknown) warn "ESP $ESP: partition type unreadable — make sure it is 'EFI System' (GPT C12A7328-…, sgdisk -t N:ef00) or the firmware will not boot it" ;;
        *)       warn "ESP $ESP is NOT typed 'EFI System' ($esp_kind) — the firmware will not find the bootloader. Fix: sgdisk -t N:ef00 <disk>" ;;
    esac
fi
if [ -n "$ESP" ] && [ "$ESP" != /boot ] && [ -n "$BOOT_KIND" ] && mountpoint -q /boot 2>/dev/null; then
    case "$BOOT_KIND" in
        xbootldr) say "/boot: separate vfat, partition type XBOOTLDR — OK" ;;
        # kernel-install may still write there (BOOT_ROOT=/boot), but the
        # loader only reads entries from an ESP or a partition typed XBOOTLDR.
        *) [ "$USES_GRUB_HINT" = true ] || warn "/boot is a separate vfat partition next to ESP $ESP but not typed XBOOTLDR ($BOOT_KIND) — systemd-boot will not see the entries on it. Fix: sgdisk -t N:ea00 <disk>" ;;
    esac
fi
# Raspberry Pi firmware boot: the SoC firmware reads config.txt / cmdline.txt /
# kernel*.img straight from the vfat partition; there is no bootloader to
# install. UNTESTED ON METAL — see the README status table.
IS_PI_FW=false; PI_FW_DIR=""
if [ "$IS_EFI" = false ]; then
    for d in /boot/firmware /boot; do [ -f "$d/config.txt" ] && { IS_PI_FW=true; PI_FW_DIR="$d"; break; }; done
fi

# Kernel form: UKI if the ESP — or an XBOOTLDR /boot — holds unified images,
# or kernel-install is set to uki. And WHICH tool built them: the one whose
# config says so. Preferring kernel-install because it exists (it exists on
# every systemd host) on an Arch box whose UKIs come from mkinitcpio presets
# left the restored UKIs with the OLD command line embedded.
IS_UKI=false; UKI_TOOL=""
for _d in ${ESP:+"$ESP/EFI/Linux"} /boot/EFI/Linux /boot/efi/EFI/Linux /efi/EFI/Linux; do
    compgen -G "$_d/*.efi" >/dev/null 2>&1 && { IS_UKI=true; break; }
done
grep -qs 'layout[[:space:]]*=[[:space:]]*uki' /etc/kernel/install.conf /etc/kernel/install.conf.d/*.conf 2>/dev/null && IS_UKI=true
if [ "$IS_UKI" = true ]; then
    if grep -qsE '^[[:space:]]*default_uki=|^[[:space:]]*fallback_uki=' /etc/mkinitcpio.d/*.preset 2>/dev/null && command -v mkinitcpio >/dev/null 2>&1; then
        UKI_TOOL=mkinitcpio
    elif grep -qsE '^[[:space:]]*uefi=["'"'"']?yes' /etc/dracut.conf /etc/dracut.conf.d/*.conf 2>/dev/null && command -v dracut >/dev/null 2>&1; then
        UKI_TOOL=dracut
    elif grep -qs 'layout[[:space:]]*=[[:space:]]*uki' /etc/kernel/install.conf /etc/kernel/install.conf.d/*.conf 2>/dev/null && command -v kernel-install >/dev/null 2>&1; then
        UKI_TOOL=kernel-install
    # Debian family, UKIs built by a local hook (ukify/objcopy in kernel
    # postinst.d or initramfs post-update.d): update-initramfs is what makes the
    # hook rebuild each image. kernel-install with layout=none did nothing, and
    # every UKI kept the source disk's initramfs.
    elif command -v update-initramfs >/dev/null 2>&1 \
         && grep -qsE 'ukify|objcopy.*\.linux|EFI/Linux' /etc/kernel/postinst.d/* /etc/initramfs/post-update.d/* 2>/dev/null; then
        UKI_TOOL=update-initramfs
    elif command -v kernel-install >/dev/null 2>&1; then UKI_TOOL=kernel-install
    elif command -v dracut >/dev/null 2>&1; then UKI_TOOL=dracut
    elif command -v mkinitcpio >/dev/null 2>&1; then UKI_TOOL=mkinitcpio
    fi
fi

# Bootloader: GRUB if a grub.cfg exists; systemd-boot if its EFI binary is on the
# ESP (or bootctl reports installed) — checked independently, a host can have one
# or the other. loader/entries alone does NOT mean systemd-boot: Fedora GRUB uses
# BLS entries in /boot/loader/entries too.
# GRUB is in use when its config exists (or /etc/default/grub next to a
# /boot/grub{,2} directory). NOT merely because the grub package is installed:
# a systemd-boot host with grub still on disk (Manjaro after a migration) got
# grub-install onto its ESP and a new default NVRAM entry pointing at a GRUB
# with no config.
USES_GRUB=false
{ [ -f /boot/grub2/grub.cfg ] || [ -f /boot/grub/grub.cfg ] \
  || { [ -f /etc/default/grub ] && { [ -d /boot/grub2 ] || [ -d /boot/grub ]; }; }; } && USES_GRUB=true
USES_SDBOOT=false
if [ -n "$ESP" ] && compgen -G "$ESP/EFI/systemd/systemd-boot*.efi" >/dev/null 2>&1; then
    USES_SDBOOT=true
elif [ -n "$ESP" ] && [ -d "$ESP/loader/entries" ] && [ ! -f /boot/grub2/grub.cfg ] && [ ! -f /boot/grub/grub.cfg ] \
     && { [ -f "$ESP/EFI/BOOT/BOOTX64.EFI" ] || [ -f "$ESP/EFI/BOOT/BOOTAA64.EFI" ]; }; then
    USES_SDBOOT=true
fi
command -v bootctl >/dev/null 2>&1 && bootctl --quiet is-installed 2>/dev/null && [ "$USES_GRUB" = false ] && USES_SDBOOT=true
# Both found on a UEFI host: GRUB counts only if the ESP holds a GRUB image. A
# Debian-family systemd-boot host with the grub packages still installed has a
# grub.cfg that update-grub rewrites on every kernel change, and no GRUB on the
# ESP — its "grubx64.efi" is systemd-boot behind shim. grub-install + update-grub
# put shim → GRUB on the fallback path of the restored disk, and GRUB had no
# kernel to boot (the kernels are UKIs). The markers: "GNU GRUB" (distro-signed
# images), "grub rescue> " / grub_mod_init (a bare grub-install core).
if [ "$USES_GRUB" = true ] && [ "$USES_SDBOOT" = true ] && [ "$IS_EFI" = true ] && [ -n "$ESP" ]; then
    _grub_img=""
    while IFS= read -r -d '' _f; do
        grep -aqE 'GNU GRUB|grub rescue> |grub_mod_init' "$_f" && { _grub_img=$_f; break; }
    done < <(find "$ESP" -xdev -type f -iname '*.efi' -print0 2>/dev/null)
    if [ -z "$_grub_img" ]; then
        USES_GRUB=false
        say "grub.cfg present, but no GRUB image on $ESP (its loaders are systemd-boot/shim) — GRUB is not this system's boot loader; left alone"
    fi
fi

# Limine (CachyOS's default): limine.conf wherever Limine reads it, or its EFI
# binary under EFI/limine. rEFInd: its binary or refind.conf under EFI/refind.
# UNTESTED ON METAL — see the README status table.
USES_LIMINE=false; LIMINE_EFI=""
for f in /boot/limine.conf /boot/limine/limine.conf ${ESP:+"$ESP/limine.conf" "$ESP/limine/limine.conf" "$ESP/EFI/limine/limine.conf" "$ESP/EFI/BOOT/limine.conf"}; do
    [ -f "$f" ] && { USES_LIMINE=true; break; }
done
if [ -n "$ESP" ]; then
    for f in "$ESP"/EFI/limine/BOOT*.EFI "$ESP"/EFI/limine/*.efi; do [ -f "$f" ] && { USES_LIMINE=true; LIMINE_EFI="$f"; break; }; done
    [ -z "$LIMINE_EFI" ] && [ -f "$ESP/EFI/BOOT/limine.conf" ] && for f in "$ESP"/EFI/BOOT/BOOT*.EFI; do [ -f "$f" ] && { LIMINE_EFI="$f"; break; }; done
fi
USES_REFIND=false
if [ -n "$ESP" ] && { compgen -G "$ESP/EFI/refind/refind_*.efi" >/dev/null 2>&1 || [ -f "$ESP/EFI/refind/refind.conf" ]; }; then
    USES_REFIND=true
fi

# efi_boot_entry LABEL LOADER — create a firmware boot entry for LOADER (a file
# on the ESP) unless one already points at it on this ESP. NVRAM entries are in
# no backup: a new disk has none, and without one the firmware only tries
# EFI/BOOT/BOOT<arch>.EFI. grub-install and bootctl make their own; Limine
# and a hand-copied rEFInd do not.
efi_boot_entry() {
    local label="$1" loader="$2" src kn disk part puuid rel
    [ "$IS_EFI" = true ] || return 0
    if [ "$NO_NVRAM" = 1 ]; then say "no firmware boot entry for $label (RESTORE_NO_NVRAM=1) — boot it from the firmware boot menu"; return 0; fi
    if ! command -v efibootmgr >/dev/null 2>&1; then
        warn "efibootmgr not installed — no firmware boot entry for $label; install efibootmgr, or pick the disk from the firmware boot menu"
        return 0
    fi
    src=$(findmnt -no SOURCE "$ESP" 2>/dev/null); kn=$(basename "$(readlink -f "$src" 2>/dev/null)")
    disk=$(disk_of "$src")   # not `lsblk PKNAME`: it lists every device stacked on $src too
    part=$(cat "/sys/class/block/$kn/partition" 2>/dev/null || true)
    puuid=$(lsblk -no PARTUUID "$src" 2>/dev/null | head -1)
    rel="\\${loader#"$ESP"/}"; rel="${rel//\//\\}"
    if [ -z "$disk" ] || [ -z "$part" ]; then
        warn "could not resolve the ESP's disk and partition — create the entry by hand: efibootmgr --create --disk <disk> --part <n> --label $label --loader '$rel'"
        return 0
    fi
    if [ -n "$puuid" ] && efibootmgr -v 2>/dev/null | grep -iF "$puuid" | grep -qiF "$(basename "$loader")"; then
        say "firmware boot entry for $label on this ESP already present"
        return 0
    fi
    run efibootmgr --create --disk "$disk" --part "$part" --label "$label" --loader "$rel"
}

# Is /boot on LUKS, and if GRUB, is it new enough for argon2?
BOOT_ON_LUKS=false
boot_src=$(findmnt -no SOURCE /boot 2>/dev/null | sed 's/\[.*//')
[ -z "$boot_src" ] && boot_src=$(findmnt -no SOURCE / 2>/dev/null | sed 's/\[.*//')
[[ "$boot_src" == /dev/mapper/* ]] && BOOT_ON_LUKS=true

# The WHOLE DISK a device sits on, through LUKS/LVM/RAID and partitions. A
# BIOS grub-install wants the disk; `lsblk PKNAME` of /dev/mapper/cryptboot
# gave the partition, and grub-install refused it ("will not proceed with
# blocklists") — no MBR written.
disk_of() {
    local d kn pk sl
    d=$(readlink -f "$1" 2>/dev/null) || return 1; kn=$(basename "$d")
    while :; do
        sl=$(ls "/sys/block/$kn/slaves" 2>/dev/null | head -1 || true)
        if [ -n "$sl" ]; then kn="$sl"; continue; fi
        pk=$(lsblk -dno PKNAME "/dev/$kn" 2>/dev/null | head -1 || true)
        if [ -n "$pk" ]; then kn="$pk"; continue; fi
        break
    done
    [ -b "/dev/$kn" ] && echo "/dev/$kn"
}

# kernel-install takes the command line from /etc/kernel/cmdline, else
# /usr/lib/kernel/cmdline, else /proc/cmdline — which, in this chroot, is the
# LIVE USB's (root=live:CDLABEL=… rd.live.image). Baked into a UKI or a Type #1
# entry that is the only bootable image. Make sure a real one exists first,
# from the restored (already id-rewritten) loader entries if need be.
ensure_kernel_cmdline() {
    [ -s /etc/kernel/cmdline ] && return 0
    [ -s /usr/lib/kernel/cmdline ] && return 0
    local e opts=""
    for e in ${ESP:+"$ESP"/loader/entries/*.conf} /boot/loader/entries/*.conf /efi/loader/entries/*.conf /boot/efi/loader/entries/*.conf; do
        [ -f "$e" ] || continue
        opts=$(awk '$1=="options"{ $1=""; sub(/^ /,""); printf "%s ", $0 }' "$e" | sed 's/ $//')
        [ -n "$opts" ] && break
    done
    if [ -z "$opts" ] && [ -f /etc/default/grub ]; then
        opts=$( . /etc/default/grub 2>/dev/null; echo "${GRUB_CMDLINE_LINUX:-} ${GRUB_CMDLINE_LINUX_DEFAULT:-}" | sed 's/^ //; s/ $//')
    fi
    if [ -z "$opts" ]; then
        warn "no /etc/kernel/cmdline and no restored loader entry to take one from — kernel-install would embed the LIVE system's command line; skipped. Write /etc/kernel/cmdline (root=… etc.) and run kernel-install add by hand."
        return 1
    fi
    say "writing /etc/kernel/cmdline from the restored loader entry: $opts"
    runsh "mkdir -p /etc/kernel && printf '%s\\n' '$opts' > /etc/kernel/cmdline"
}

say "distro=$DISTRO_FAMILY arch=$ARCH efi=$IS_EFI esp=${ESP:-none} no_nvram=$NO_NVRAM"
say "kernels: ${KVERS[*]:-none}"
say "has_luks=$HAS_LUKS boot_on_luks=$BOOT_ON_LUKS uki=$IS_UKI grub=$USES_GRUB systemd-boot=$USES_SDBOOT limine=$USES_LIMINE refind=$USES_REFIND pi_firmware=$IS_PI_FW"
[ ${#KVERS[@]} -eq 0 ] && warn "no kernels found under /lib/modules — cannot rebuild"

# debian_initramfs_all — update-initramfs for every installed kernel.
# One kernel at a time, newest first, and every one of them: `-k all -c`
# writes each new image beside the old one and STOPS at the first
# failure. On a small /boot (a 732 MiB encrypted one holding four
# kernels) the first write hit ENOSPC and every initramfs stayed the
# source disk's — whose crypttab unlocks the OLD root. The old image
# moves aside to the root filesystem while its replacement is written,
# and comes back if the new one fails.
# With UKI_TOOL=update-initramfs the host's post-update hook turns each new
# initramfs into a UKI; such hooks swallow their own failures, so the UKI of
# each kernel must have changed afterwards.
DONE_KVERS=()
debian_initramfs_all() {
    local kv img aside=/var/tmp/restore-initrd-aside u before _h
    (( DRY )) || mkdir -p "$aside"
    # Installed kernels only: /lib/modules keeps directories of kernels
    # long removed (module leftovers, DKMS builds), and an initramfs for
    # each of those filled /boot again. A UKI-only host keeps no
    # /boot/vmlinuz-*: the package database says what is installed.
    while read -r kv; do
        [ -n "$kv" ] || continue
        if [ ! -f "/boot/vmlinuz-$kv" ]; then
            if [ "$UKI_TOOL" = update-initramfs ] && dpkg-query -W -f='${db:Status-Status}\n' "linux-image-$kv" "linux-image-unsigned-$kv" 2>/dev/null | grep -qx installed; then
                :
            else
                say "skipping $kv — /lib/modules only, no /boot/vmlinuz-$kv"; continue
            fi
        fi
        img="/boot/initrd.img-$kv"
        before=""
        if [ "$UKI_TOOL" = update-initramfs ]; then
            for u in /boot/EFI/Linux/*"$kv"*.efi /efi/EFI/Linux/*"$kv"*.efi /boot/efi/EFI/Linux/*"$kv"*.efi; do
                [ -f "$u" ] && before+="$(sha256sum "$u")"$'\n'
            done
        fi
        if [ -f "$img" ] && (( ! DRY )); then mv "$img" "$aside/"; fi
        if run update-initramfs -c -k "$kv"; then
            DONE_KVERS+=("$kv")
            (( DRY )) || rm -f "$aside/initrd.img-$kv"
            if [ -n "$before" ] && (( ! DRY )); then
                while read -r _h u; do
                    [ -n "$u" ] || continue
                    if [ ! -f "$u" ]; then warn "$u is gone after update-initramfs for $kv — the host's UKI hook did not write it back"
                    elif [ "$(sha256sum "$u" | cut -d' ' -f1)" = "$_h" ]; then
                        warn "$u was not rebuilt by the host's UKI hook — it still holds the SOURCE disk's initramfs: do not boot this kernel"
                    else say "UKI rebuilt: $u"; fi
                done <<<"$before"
            fi
        else
            warn "update-initramfs failed for $kv — its previous initramfs is put back (it still describes the SOURCE disk: do not boot this kernel)"
            (( DRY )) || { rm -f "$img"; [ -f "$aside/initrd.img-$kv" ] && mv "$aside/initrd.img-$kv" "$img"; }
        fi
    done < <(printf '%s\n' "${KVERS[@]}" | sort -rV)
    (( DRY )) || rmdir "$aside" 2>/dev/null || true
}

# ---------------------------------------------------------------------------
# 1. Rebuild kernels: UKI or plain initramfs, distro-appropriate.
# ---------------------------------------------------------------------------
say "===== kernel / initramfs rebuild ====="
if [ "$IS_UKI" = true ]; then
    say "UKI layout — regenerating unified images with ${UKI_TOOL:-?}"
    case "$UKI_TOOL" in
        mkinitcpio) run mkinitcpio -P ;;
        dracut)     for kv in "${KVERS[@]}"; do run dracut --force --uefi --kver "$kv"; done ;;
        kernel-install)
            if ensure_kernel_cmdline; then
                for kv in "${KVERS[@]}"; do
                    img="/lib/modules/$kv/vmlinuz"; [ -f "$img" ] || img="/boot/vmlinuz-$kv"
                    run kernel-install add "$kv" "$img"
                done
            fi ;;
        update-initramfs) debian_initramfs_all ;;
        *) warn "no mkinitcpio, dracut or kernel-install — cannot regenerate UKIs" ;;
    esac
    # kernel-install and dracut name each image after its kernel version and
    # rebuild only the installed kernels. Anything else on the boot partitions
    # still embeds the SOURCE disk's command line, and the loader menu offers
    # it: a rescue image (Fedora's <token>-0-rescue.efi — its plugin writes
    # Type #1 rescue entries only, so it is rebuilt here with dracut), and the
    # images of kernels removed since (a package removal that left its UKI;
    # no modules, nothing to rebuild from — moved off the boot partitions).
    case "$UKI_TOOL" in kernel-install|dracut|update-initramfs)
        _newest=$(printf '%s\n' "${KVERS[@]}" | sort -V | tail -1)
        _stale=/var/lib/linux-backup-system/stale-ukis
        for _u in /boot/EFI/Linux/*.efi /efi/EFI/Linux/*.efi /boot/efi/EFI/Linux/*.efi; do
            [ -f "$_u" ] || continue
            _b=$(basename "$_u"); _known=false
            # the hook path rebuilt only packaged kernels: a UKI of a kernel with
            # leftover modules and no package kept the source disk's initramfs
            _kl=("${KVERS[@]}"); [ "$UKI_TOOL" = update-initramfs ] && _kl=("${DONE_KVERS[@]}")
            for kv in "${_kl[@]}"; do case "$_b" in *"$kv"*) _known=true; break ;; esac; done
            [ "$_known" = true ] && continue
            case "$_b" in
                *rescue*)
                    if [ -n "$_newest" ] && command -v dracut >/dev/null 2>&1 && ensure_kernel_cmdline; then
                        say "rescue image $_u: rebuilt for this disk (kernel $_newest, no-hostonly)"
                        _cl=$(tr '\n' ' ' < /etc/kernel/cmdline 2>/dev/null || tr '\n' ' ' < /usr/lib/kernel/cmdline)
                        run rm -f "$_u"
                        run dracut --force --uefi --no-hostonly --kver "$_newest" --kernel-cmdline "$_cl" "$_u" \
                            || warn "rescue image rebuild failed — $_u is gone from the menu; rebuild it by hand: dracut --uefi --no-hostonly --kver $_newest $_u"
                        continue
                    fi ;;
            esac
            warn "$_u belongs to no installed kernel (${KVERS[*]}) and cannot be rebuilt — moved to $_stale/ (it names the source disk)"
            run mkdir -p "$_stale"; run mv -f "$_u" "$_stale/"
        done ;;
    esac
else
    if command -v update-initramfs >/dev/null 2>&1; then
        say "Debian family — update-initramfs, one kernel at a time (newest first)"
        debian_initramfs_all
    elif command -v dracut >/dev/null 2>&1; then
        say "dracut (Fedora / openSUSE family) — dracut --regenerate-all --force"
        if ! run dracut --regenerate-all --force; then
            for kv in "${KVERS[@]}"; do run dracut --force "/boot/initramfs-$kv.img" "$kv"; done
        fi
    elif command -v mkinitcpio >/dev/null 2>&1; then
        say "Arch family — mkinitcpio -P"
        run mkinitcpio -P
    else
        warn "no initramfs tool found (update-initramfs/dracut/mkinitcpio)"
    fi
fi

# ---------------------------------------------------------------------------
# 2. GRUB: enable cryptodisk when /boot is encrypted, reinstall, regenerate.
# ---------------------------------------------------------------------------
if [ "$USES_GRUB" = true ]; then
    say "===== GRUB ====="
    case "$ARCH" in x86_64) gt=x86_64-efi; ea=x64 ;; aarch64) gt=arm64-efi; ea=aa64 ;; *) gt="$ARCH-efi"; ea="" ;; esac
    [ "$IS_EFI" = true ] || gt=i386-pc
    # Every grub-install on the system, newest first: the distro's, and one built
    # from source into /usr/local (the only GRUB that opens an argon2 /boot on a
    # distro whose own GRUB cannot). "version<TAB>path", symlinks resolved.
    grub_installs() {
        local g
        for g in /usr/local/sbin/grub-install /usr/local/bin/grub-install /usr/local/sbin/grub2-install /usr/local/bin/grub2-install \
                 /usr/sbin/grub2-install /usr/sbin/grub-install /usr/bin/grub2-install /usr/bin/grub-install; do
            [ -x "$g" ] || continue
            g=$(readlink -f "$g")
            printf '%s\t%s\n' "$("$g" --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -1)" "$g"
        done | sort -u -t$'\t' -k2,2 | sort -t$'\t' -k1,1Vr
    }
    # grub_moddir INSTALL — the module directory that grub-install builds images from.
    grub_moddir() {
        local p d; p=$(dirname "$(dirname "$1")")
        for d in "$p/lib/grub/$gt" "$p/lib64/grub/$gt" "$p/share/grub/$gt"; do [ -d "$d" ] && { echo "$d"; return 0; }; done
        return 1
    }
    gi=""; gv=""; need_mod=""
    if [ "$BOOT_ON_LUKS" = true ]; then
        if ! grep -qs '^GRUB_ENABLE_CRYPTODISK=y' /etc/default/grub 2>/dev/null; then
            say "enabling GRUB_ENABLE_CRYPTODISK=y (encrypted /boot)"
            runsh "sed -i '/^GRUB_ENABLE_CRYPTODISK=/d' /etc/default/grub 2>/dev/null; echo GRUB_ENABLE_CRYPTODISK=y >> /etc/default/grub"
        fi
        # What GRUB must be able to open depends on the /boot container: LUKS1
        # needs cryptodisk (GRUB >= 2.02), LUKS2 with pbkdf2 needs >= 2.06, argon2
        # needs the argon2 module — GRUB 2.14 or later; 2.12 has no argon2 (Fedora
        # 44's own GRUB is 2.12). Read the container, and the
        # modules of the GRUB that builds the image, not a version number.
        boot_mapper=$(findmnt -no SOURCE /boot 2>/dev/null | sed 's/\[.*//'); boot_mapper=${boot_mapper#/dev/mapper/}
        boot_luks=$(cryptsetup status "$boot_mapper" 2>/dev/null | awk '/device:/{print $2}')
        boot_kdf=$(cryptsetup luksDump "$boot_luks" 2>/dev/null | awk '/PBKDF:/{print $2; exit}')
        boot_lv=$(cryptsetup luksDump "$boot_luks" 2>/dev/null | awk '/^Version:/{print $2; exit}')
        case "${boot_lv:-?}/${boot_kdf:-?}" in
            */argon2*) need=2.14; need_mod=argon2 ;;
            2/*)       need=2.06; need_mod=luks2 ;;
            1/*)       need=2.02; need_mod=luks ;;
            *)         need=2.14; need_mod=argon2 ;;   # unknown: assume the strictest
        esac
        # The newest grub-install whose modules open this container.
        while IFS=$'\t' read -r _v _g; do
            _md=$(grub_moddir "$_g") || continue
            [ -f "$_md/$need_mod.mod" ] || continue
            gi=$_g; gv=$_v; break
        done < <(grub_installs)
        if [ -n "$gi" ]; then
            say "encrypted /boot: LUKS${boot_lv:-?}/${boot_kdf:-?} — needs GRUB with $need_mod.mod: $gi (GRUB ${gv:-?}, $(grub_moddir "$gi"))"
        else
            warn "encrypted /boot: LUKS${boot_lv:-?}/${boot_kdf:-?} needs a GRUB with the $need_mod module (>= $need) — none of these has it: $(grub_installs | tr '\t\n' ' ,')the restored /boot may be unopenable"
        fi
    fi
    [ -n "$gi" ] || gi=$(grub_installs | head -1 | cut -f2)
    # Reinstall the bootloader
    if [ "$IS_EFI" = true ]; then
        bid="${ID:-linux}"; edir="${ESP:-/boot/efi}"
        # --- ESP vendor directory ---
        # os-release's ID names the ESP's vendor directory on most distros — not
        # on all: Fedora Asahi Remix has ID=fedora-asahi-remix and ships its
        # loaders in EFI/fedora, so the shim branch below was never taken and
        # the removable path got no GRUB beside its shim (found by the restore
        # test bed on an M2 Max). The directory holding this arch's shim or GRUB
        # wins: ID, then each ID_LIKE token, then whichever has a shim, then one
        # with a GRUB image; EFI/BOOT is the removable path, never a vendor.
        if [ -n "$ea" ] && [ ! -f "$edir/EFI/$bid/shim$ea.efi" ] && [ ! -f "$edir/EFI/$bid/grub$ea.efi" ]; then
            _vd=""
            for _c in ${ID_LIKE:-}; do
                if [ -f "$edir/EFI/$_c/shim$ea.efi" ] || [ -f "$edir/EFI/$_c/grub$ea.efi" ]; then _vd=$_c; break; fi
            done
            for _want in "shim$ea.efi" "grub$ea.efi"; do
                [ -n "$_vd" ] && break
                for _c in "$edir"/EFI/*/; do
                    case "$(basename "$_c")" in [Bb][Oo][Oo][Tt]) continue ;; esac
                    [ -f "$_c$_want" ] && { _vd=$(basename "$_c"); break; }
                done
            done
            if [ -n "$_vd" ]; then say "ESP vendor directory: EFI/$_vd — os-release ID '$bid' has no loader directory on this ESP"; bid=$_vd; fi
        fi
        # --- end ESP vendor directory ---
        # A core image built ON the source machine (grub-install, grub-mkimage -c)
        # carries its own early config naming that machine's disk: `cryptomount
        # -u <id>`, a `(cryptouuid/<id>)` prefix, `search --fs-uuid <id>`. A
        # distro's signed image carries none. Kept as a "signed image", a from-
        # source GRUB 2.14 behind shim unlocked the OLD disk's /boot and never
        # found its config on the restored one. It is built again, by the GRUB
        # that can open this /boot, the way grub-install builds it.
        # Only the shim branch below keeps the image as it is; every other branch
        # runs grub-install anyway.
        core="$edir/EFI/$bid/grub$ea.efi"; LOCAL_CORE=false
        if [ "$DISTRO_FAMILY" = fedora ] && [ -n "$ea" ] && [ -f "$core" ] && compgen -G "$edir/EFI/$bid/shim*.efi" >/dev/null 2>&1 \
           && LC_ALL=C grep -qaE 'cryptomount -u [0-9a-fA-F-]{8,}|cryptouuid/[0-9a-fA-F]{32}|search(\.fs_uuid| .*--fs-uuid) [0-9a-fA-F-]{8,}' "$core"; then
            LOCAL_CORE=true
            say "${core#"$edir"/} carries an early config naming the source disk — a GRUB core built on that machine, not the distro's signed image"
        fi
        if [ "$LOCAL_CORE" = true ]; then
            # --boot-directory=/boot: the prefix is /boot/grub for grub-install,
            # /boot/grub2 for Fedora's grub2-install — the config the restore rewrote.
            if [ -z "$gi" ]; then
                warn "no grub-install to rebuild ${core#"$edir"/} with — it still names the source disk; the restored disk will not boot through it"
            elif run env GRUB_ENABLE_CRYPTODISK=y "$gi" --target="$gt" --efi-directory="$edir" --boot-directory=/boot --bootloader-id="$bid" --no-nvram; then
                say "rebuilt ${core#"$edir"/} with $gi"
                # grub-install ran with --no-nvram (it would point the entry at
                # grub, past shim): the entry goes to what loads this core.
                if [ -f "$edir/EFI/$bid/shim$ea.efi" ]; then efi_boot_entry "$bid" "$edir/EFI/$bid/shim$ea.efi"; else efi_boot_entry "$bid" "$core"; fi
            else
                warn "$gi failed to rebuild ${core#"$edir"/} — it still names the source disk; the restored disk will not boot through it"
            fi
        elif [ "$DISTRO_FAMILY" = fedora ] && compgen -G "$edir/EFI/$bid/shim*.efi" >/dev/null 2>&1; then
            # Fedora/RHEL boot shim -> the SIGNED grubx64.efi from the grub2-efi
            # package. grub2-install would replace it with an unsigned image
            # (Secure Boot then refuses it) or fail for lack of the modules
            # package; the binaries were restored with the files and need no
            # reinstall. The ESP stub EFI/<id>/grub.cfg was id-rewritten by
            # the restore script.
            say "Fedora family with shim on the ESP — keeping the signed GRUB image, not running $gi"
            say "(if the ESP was empty or damaged: dnf reinstall shim-x64 grub2-efi-x64 restores it)"
            # The stub's one job is to find the filesystem holding grub2/grub.cfg.
            # The id rewrite maps only ids the source disk had: a stub that was
            # already dead on the source (left from an earlier /boot) stays dead.
            # Point it at the restored filesystem that holds grub2/ instead.
            _stub="$edir/EFI/$bid/grub.cfg"
            if [ -f "$_stub" ] && [ -f /boot/grub2/grub.cfg ]; then
                if mountpoint -q /boot; then _want=$(findmnt -no UUID /boot); _pfx='($dev)/grub2'
                else _want=$(findmnt -no UUID /); _pfx='($dev)/boot/grub2'; fi
                _have=$(sed -nE 's/.*search .*--fs-uuid --set=dev ([^ ]+).*/\1/p' "$_stub" | head -1)
                if [ -n "$_want" ] && [ -n "$_have" ] && [ "$_have" != "$_want" ]; then
                    say "ESP GRUB stub named fs uuid $_have (not this disk's) — pointed at $_want, the filesystem holding grub2/"
                    runsh "sed -i -E 's/(search .*--fs-uuid --set=dev )$_have/\\1$_want/; s|^set prefix=.*|set prefix=$_pfx|' '$_stub'"
                fi
            fi
        elif [ "$DISTRO_FAMILY" = suse ] && [ -f "$edir/EFI/$bid/shim.efi" ] && command -v shim-install >/dev/null 2>&1; then
            # openSUSE / SLE: firmware → EFI/<id>/shim.efi → the SIGNED grub.efi
            # (SUSE's shim loads grub.efi, never grubx64.efi), whose stub
            # EFI/<id>/grub.cfg finds /boot/grub2 by fs uuid; with no firmware
            # entry, EFI/boot/bootx64.efi is shim and fallback.efi recreates the
            # entry from boot.csv. grub2-install --removable put an UNSIGNED core
            # on EFI/boot/bootx64.efi — Secure Boot refuses it, and the firmware
            # of a new disk starts exactly that file (found by the restore test
            # bed on Leap 16.1). shim-install lays the signed chain out the way
            # the installer did; it replaces bootx64.efi only while that is SUSE's.
            say "openSUSE/SLE with shim on the ESP — shim-install (the signed shim → grub.efi chain, as installed), not $gi"
            _si=(shim-install --config-file=/boot/grub2/grub.cfg); [ "$NO_NVRAM" = 1 ] && _si+=(--no-nvram)
            run "${_si[@]}" || warn "shim-install failed — the ESP keeps the restored signed loaders; if it does not boot: zypper in -f shim grub2-x86_64-efi, then shim-install"
            # No firmware entry: the disk is started from the firmware menu through
            # EFI/boot, where shim finds no grub.efi and runs fallback.efi — which
            # WRITES a firmware entry at that first boot. --removable puts shim,
            # the signed grub.efi and the stub there, the way shim-install lays out
            # a removable install (its own grub2-install never touches EFI/boot).
            [ "$NO_NVRAM" = 1 ] && { run shim-install --config-file=/boot/grub2/grub.cfg --no-nvram --removable \
                || warn "shim-install --removable failed — booted from the firmware menu, EFI/boot's shim runs fallback.efi, which writes a firmware entry"; }
        elif [ -n "$gi" ] && [ "$NO_NVRAM" = 1 ]; then
            say "RESTORE_NO_NVRAM=1: GRUB installed without a firmware entry, at the removable-media path"
            run "$gi" --target="$gt" --efi-directory="$edir" --bootloader-id="$bid" --recheck --no-nvram
            run "$gi" --target="$gt" --efi-directory="$edir" --bootloader-id="$bid" --recheck --no-nvram --removable
        elif [ -n "$gi" ]; then
            if ! run "$gi" --target="$gt" --efi-directory="$edir" --bootloader-id="$bid" --recheck; then
                # A firmware that refuses NVRAM writes (efivars read-only, some
                # VMs, Apple): install the files anyway, and as the removable-
                # media fallback path the firmware tries without any entry.
                warn "$gi failed — retrying without touching NVRAM, plus the removable-media fallback (EFI/BOOT/BOOT*.EFI)"
                run "$gi" --target="$gt" --efi-directory="$edir" --bootloader-id="$bid" --recheck --no-nvram || true
                run "$gi" --target="$gt" --efi-directory="$edir" --bootloader-id="$bid" --recheck --no-nvram --removable || true
            fi
        fi
        # The removable-media path holding shim (EFI/BOOT/BOOTX64.EFI = shimx64.efi):
        # shim loads grubx64.efi from its OWN directory, and there is none in
        # EFI/BOOT on a Fedora ESP — with no firmware entry (an installed-system
        # restore writes none) the disk boots from the firmware menu only through
        # that path. Put this ESP's GRUB core beside it (and MokManager, which shim
        # also loads from there).
        if [ "$NO_NVRAM" = 1 ] && [ -n "$ea" ]; then
            _fb="$edir/EFI/BOOT/BOOT$(tr '[:lower:]' '[:upper:]' <<<"$ea").EFI"; _shim="$edir/EFI/$bid/shim$ea.efi"
            if [ -f "$_fb" ] && [ -f "$_shim" ] && cmp -s "$_fb" "$_shim" && [ -f "$core" ] && ! cmp -s "$core" "$edir/EFI/BOOT/grub$ea.efi" 2>/dev/null; then
                say "EFI/BOOT/${_fb##*/} is shim: this ESP's GRUB core copied beside it (EFI/BOOT/grub$ea.efi), the loader shim looks for there"
                run cp -f "$core" "$edir/EFI/BOOT/grub$ea.efi"
                [ -f "$edir/EFI/$bid/mm$ea.efi" ] && run cp -f "$edir/EFI/$bid/mm$ea.efi" "$edir/EFI/BOOT/mm$ea.efi"
            fi
        fi
    else
        disk=$(disk_of "$boot_src" 2>/dev/null || true)
        if [ -n "$disk" ]; then
            command -v grub2-install >/dev/null 2>&1 && run grub2-install "$disk" --recheck \
                || { command -v grub-install >/dev/null 2>&1 && run grub-install "$disk" --recheck; }
        else
            warn "could not determine BIOS boot disk for grub-install (from $boot_src)"
        fi
    fi
    # Regenerate config — without os-prober: in a restore it finds the SOURCE
    # system on a disk that is still attached (an installed-system restore, the
    # test bed) and adds a menu entry that boots it. openSUSE runs it
    # (GRUB_DISABLE_OS_PROBER="false"), and its /etc/default/grub wins over the
    # environment; the restored system's own next grub update brings the entry
    # back if it is wanted.
    _osp=""
    if ! (( DRY )) && [ -x /etc/grub.d/30_os-prober ]; then chmod -x /etc/grub.d/30_os-prober && _osp=/etc/grub.d/30_os-prober && say "os-prober off for this grub.cfg (it would add the source disk's system)"; fi
    if command -v update-grub >/dev/null 2>&1; then run update-grub
    elif [ -f /boot/grub2/grub.cfg ] && command -v grub2-mkconfig >/dev/null 2>&1; then run grub2-mkconfig -o /boot/grub2/grub.cfg
    elif command -v grub-mkconfig >/dev/null 2>&1; then run grub-mkconfig -o /boot/grub/grub.cfg
    elif command -v grub2-mkconfig >/dev/null 2>&1; then run grub2-mkconfig -o /boot/grub2/grub.cfg
    else warn "no grub config generator found"; fi
    [ -n "$_osp" ] && chmod +x "$_osp"
    # A rebuilt local core reads the config under its own prefix, which need not
    # be the one the distro generator just wrote (a from-source grub-install
    # reads /boot/grub/ on Fedora, whose generator writes /boot/grub2/). The
    # restore rewrote that config's ids; it is kept — it is the owner's, with
    # whatever the owner's own generator put in it. Missing, it is generated by
    # the mkconfig that belongs to that GRUB.
    if [ "${LOCAL_CORE:-false}" = true ] && [ -n "$gi" ]; then
        _gd=grub; case "$(basename "$gi")" in grub2-*) _gd=grub2 ;; esac
        if [ -f "/boot/$_gd/grub.cfg" ]; then
            say "/boot/$_gd/grub.cfg (the config the rebuilt core reads) kept as restored — its ids were rewritten for this disk"
        else
            _mk="$(dirname "$gi")/$(basename "$gi" | sed 's/install$/mkconfig/')"
            if [ -x "$_mk" ]; then run "$_mk" -o "/boot/$_gd/grub.cfg"
            else warn "no /boot/$_gd/grub.cfg for the rebuilt core and no $_mk to generate it — GRUB will stop at a prompt"; fi
        fi
    fi
fi

# ---------------------------------------------------------------------------
# 3. systemd-boot: reinstall the loader and (re)create entries.
# ---------------------------------------------------------------------------
if [ "$USES_SDBOOT" = true ]; then
    say "===== systemd-boot ====="
    if command -v bootctl >/dev/null 2>&1; then
        # A shim where bootctl installs (firmware → shim → grubx64.efi, which is
        # systemd-boot): shim puts the MOK keys that DKMS/akmods sign out-of-tree
        # modules with into the kernel's keyring. bootctl install replaced it with
        # plain systemd-boot, and the restored disk booted without them — nvidia
        # and zfs "Key was rejected by service". Kept; the new systemd-boot becomes
        # its chain target.
        sd_shims=()
        for f in "${ESP:-/boot/efi}"/EFI/systemd/systemd-boot*.efi; do
            [ -f "$f" ] && grep -aq MokListRT "$f" && ! grep -aq '#### LoaderInfo: systemd-boot' "$f" || continue
            sd_shims+=("$f")
            (( DRY )) || cp -f "$f" "$f.restore-shim"
        done
        if [ "$NO_NVRAM" = 1 ]; then
            say "RESTORE_NO_NVRAM=1: systemd-boot installed without touching EFI variables (EFI/BOOT/BOOT*.EFI is the entry point)"
            run bootctl ${ESP:+--esp-path="$ESP"} --no-variables install
        elif ! run bootctl ${ESP:+--esp-path="$ESP"} install; then
            warn "bootctl install failed — retrying without NVRAM variables (the firmware boots EFI/BOOT/BOOT*.EFI, which bootctl also writes)"
            run bootctl ${ESP:+--esp-path="$ESP"} --no-variables install || true
        fi
        for f in "${sd_shims[@]}"; do
            say "shim kept at ${f#"${ESP:-/boot/efi}"} (the source's chain: shim → grubx64.efi = systemd-boot)"
            run cp -f "$f" "$(dirname "$f")/grubx64.efi"
            (( DRY )) || mv -f "$f.restore-shim" "$f"
            case "$ARCH" in x86_64) b=BOOTX64.EFI ;; aarch64) b=BOOTAA64.EFI ;; *) b="" ;; esac
            b="${ESP:-/boot/efi}/EFI/BOOT/$b"
            if [ "$NO_NVRAM" = 1 ] && [ -f "$b" ] && ! grep -aq MokListRT "$b"; then
                warn "no firmware entry is written, and the firmware's fallback ${b#"${ESP:-/boot/efi}"} is not shim: booted from it, the restored system has no MOK keys — out-of-tree modules signed with them (nvidia, zfs) are rejected under Secure Boot. Boot it through a firmware entry for ${f#"${ESP:-/boot/efi}"} (RESTORE_NO_NVRAM=0), or put shim on the fallback path."
            fi
        done
        # kernel-install writes Type#1 entries (or UKIs) per the install layout.
        # Only where kernel-install owns the entries: on a mkinitcpio host the
        # restored entries are already right (their ids were rewritten) and
        # kernel-install would add a second set with the live USB's cmdline.
        if [ "$IS_UKI" = true ] && [ "$UKI_TOOL" != kernel-install ]; then
            say "entries/UKIs are managed by $UKI_TOOL (rebuilt above) — not running kernel-install"
        elif command -v kernel-install >/dev/null 2>&1 && compgen -G "${ESP:-/boot}/$(cat /etc/machine-id 2>/dev/null)/*" >/dev/null 2>&1; then
            if ensure_kernel_cmdline; then
                for kv in "${KVERS[@]}"; do
                    img="/lib/modules/$kv/vmlinuz"; [ -f "$img" ] || img="/boot/vmlinuz-$kv"
                    run kernel-install add "$kv" "$img"
                done
            fi
        elif command -v kernel-install >/dev/null 2>&1 && ! compgen -G "${ESP:-/boot}/loader/entries/*.conf" >/dev/null 2>&1 && ! compgen -G "/boot/loader/entries/*.conf" >/dev/null 2>&1; then
            # no entries at all were restored: let kernel-install create them
            if ensure_kernel_cmdline; then
                for kv in "${KVERS[@]}"; do
                    img="/lib/modules/$kv/vmlinuz"; [ -f "$img" ] || img="/boot/vmlinuz-$kv"
                    run kernel-install add "$kv" "$img"
                done
            fi
        else
            say "loader entries restored with the files (ids rewritten) — kept as they are"
        fi
    else
        warn "systemd-boot detected but bootctl not available"
    fi
fi

# ---------------------------------------------------------------------------
# 4. Limine: reinstall the loader binary (UEFI) or its boot sector (BIOS) and
#    create the firmware boot entry. limine.conf itself was restored with the
#    files and its kernel command lines rewritten by the restore script.
#    UNTESTED ON METAL.
# ---------------------------------------------------------------------------
if [ "$USES_LIMINE" = true ]; then
    say "===== Limine ====="
    if command -v limine-install >/dev/null 2>&1; then
        # CachyOS's limine-mkinitcpio-hook: installs the binary, the entries
        # and the firmware boot entry for this system's own layout.
        run limine-install || warn "limine-install reported errors — review above"
        command -v limine-update >/dev/null 2>&1 && { run limine-update || warn "limine-update reported errors — review above"; }
    elif [ "$IS_EFI" = true ]; then
        case "$ARCH" in x86_64) lb=BOOTX64.EFI ;; aarch64) lb=BOOTAA64.EFI ;; *) lb="" ;; esac
        if [ -z "$ESP" ]; then
            warn "Limine on UEFI but no ESP mounted — cannot reinstall it"
        elif [ -z "$lb" ] || [ ! -f "/usr/share/limine/$lb" ]; then
            warn "Limine EFI binary /usr/share/limine/${lb:-BOOT<arch>.EFI} not found — is the limine package installed in the restored system?"
        else
            dest="${LIMINE_EFI:-$ESP/EFI/limine/$lb}"
            runsh "mkdir -p '$(dirname "$dest")' && cp /usr/share/limine/$lb '$dest'"
            efi_boot_entry Limine "$dest"
        fi
    else
        disk=$(disk_of "$boot_src")
        if [ -n "$disk" ] && command -v limine >/dev/null 2>&1; then
            run limine bios-install "$disk"
        else
            warn "Limine BIOS install needs the boot disk and the limine tool (disk: ${disk:-unknown}) — run: limine bios-install <disk>"
        fi
    fi
fi

# ---------------------------------------------------------------------------
# 5. rEFInd: refind-install finds the ESP, reinstalls the binary and drivers,
#    and creates the firmware boot entry. refind.conf and refind_linux.conf
#    were restored with the files. UNTESTED ON METAL.
# ---------------------------------------------------------------------------
if [ "$USES_REFIND" = true ]; then
    say "===== rEFInd ====="
    if command -v refind-install >/dev/null 2>&1; then
        run refind-install --yes || warn "refind-install reported errors — review above"
    else
        case "$ARCH" in x86_64) rb=refind_x64.efi ;; aarch64) rb=refind_aa64.efi ;; *) rb="" ;; esac
        if [ -n "$rb" ] && [ -f "/usr/share/refind/$rb" ]; then
            runsh "mkdir -p '$ESP/EFI/refind' && cp /usr/share/refind/$rb '$ESP/EFI/refind/$rb'"
            efi_boot_entry rEFInd "$ESP/EFI/refind/$rb"
        else
            warn "rEFInd detected but neither refind-install nor /usr/share/refind/${rb:-refind_<arch>.efi} is present — reinstall rEFInd before rebooting"
        fi
    fi
fi

if [ "$IS_PI_FW" = true ]; then
    say "===== Raspberry Pi firmware boot ($PI_FW_DIR) — nothing to install ====="
    # The firmware finds the root by PARTUUID in cmdline.txt; a restore onto a
    # new card has a new PARTUUID. Rewrite root= to the device / is on now.
    root_src=$(findmnt -no SOURCE / 2>/dev/null | sed 's/\[.*//')
    root_puuid=$(lsblk -no PARTUUID "$root_src" 2>/dev/null | head -1)
    if [ -f "$PI_FW_DIR/cmdline.txt" ] && [ -n "$root_puuid" ]; then
        if grep -q "root=PARTUUID=$root_puuid" "$PI_FW_DIR/cmdline.txt"; then
            say "cmdline.txt already points root= at PARTUUID=$root_puuid"
        else
            runsh "sed -i 's#root=[^ ]*#root=PARTUUID=$root_puuid#' $PI_FW_DIR/cmdline.txt"
        fi
    else
        warn "could not rewrite root= in $PI_FW_DIR/cmdline.txt (file or PARTUUID missing) — check it by hand before rebooting"
    fi
    [ -f "$PI_FW_DIR/config.txt" ] && grep -q '^initramfs' "$PI_FW_DIR/config.txt" \
        && say "config.txt loads an initramfs; update-initramfs (rpi hooks) refreshed it above" \
        || say "config.txt loads no initramfs — kernel*.img boots the root directly"
elif [ "$USES_GRUB" = false ] && [ "$USES_SDBOOT" = false ] && [ "$USES_LIMINE" = false ] && [ "$USES_REFIND" = false ]; then
    warn "no bootloader detected (neither GRUB, systemd-boot, Limine, rEFInd nor Pi firmware) — boot install skipped"
fi

# ---------------------------------------------------------------------------
# 6. Secure Boot: everything regenerated above is unsigned. A host enrolled
#    with its own keys (sbctl) refuses them at the firmware until re-signed;
#    the sbctl pacman hook does not fire here. Sign what sbctl knows about.
# ---------------------------------------------------------------------------
if command -v sbctl >/dev/null 2>&1 && { [ -d /var/lib/sbctl ] || [ -d /usr/share/secureboot/keys ]; }; then
    say "===== Secure Boot (sbctl keys present) ====="
    # sign-all fails as a whole when its database names a file that is gone (a
    # kernel removed since it was enrolled): not a signing failure — say which.
    if (( DRY )); then run sbctl sign-all
    else
        echo "[rebuild-boot] + sbctl sign-all"
        sb_out=$(sbctl sign-all 2>&1); sb_rc=$?
        printf '%s\n' "$sb_out"
        if [ "$sb_rc" != 0 ]; then
            sb_gone=$(sed -n 's/^failed signing \(.*\): .* does not exist$/\1/p' <<<"$sb_out")
            if [ -n "$sb_gone" ] && ! grep -v -e '^failed signing .* does not exist$' <<<"$sb_out" | grep -qiE 'fail|error'; then
                say "sbctl's database names files that are no longer there (not a signing failure; drop them with sbctl remove-file): $(tr '\n' ' ' <<<"$sb_gone")"
            else
                warn "sbctl sign-all reported errors — sign the loader and kernels by hand before rebooting"
            fi
        fi
    fi
    # sign-all signs only sbctl's database. bootctl install (step 5) wrote
    # EFI/systemd/systemd-boot<arch>.efi fresh and unsigned; a host that signed
    # it outside the database (a systemd-boot-update drop-in, by hand) kept
    # booting, and the restored disk would not: sign what bootctl wrote.
    if [ "$USES_SDBOOT" = true ] && (( ! DRY )); then
        sb_unsigned=$(sbctl verify 2>/dev/null | sed -n 's/^.*✗ \(.*\) is not signed$/\1/p')
        for f in "${ESP:-/boot/efi}"/EFI/systemd/systemd-boot*.efi "${ESP:-/boot/efi}"/EFI/systemd/grubx64.efi "${ESP:-/boot/efi}"/EFI/BOOT/BOOT*.EFI; do
            [ -f "$f" ] && grep -qxF "$f" <<<"$sb_unsigned" || continue
            # systemd-boot only: a shim or GRUB on these paths is not bootctl's (and shim is Microsoft-signed)
            grep -aq '#### LoaderInfo: systemd-boot' "$f" || continue
            run sbctl sign -s "$f" || warn "could not sign $f — the firmware refuses it with Secure Boot on"
        done
    fi
    if (( ! DRY )); then sbctl verify 2>&1 | sed 's/^/[rebuild-boot]   /' || true; fi
elif [ "$IS_EFI" = true ] && command -v mokutil >/dev/null 2>&1 && mokutil --sb-state 2>/dev/null | grep -q enabled; then
    if ! compgen -G "${ESP:-/boot/efi}/EFI/*/shim*.efi" >/dev/null 2>&1; then
        warn "Secure Boot is enabled, no shim on the ESP and no sbctl keys — the firmware may refuse the (unsigned) loader/kernels rebuilt above; disable Secure Boot for the first boot or sign them"
    fi
fi

say "===== boot rebuild ${DRY:+(dry run) }complete ====="
