#!/usr/bin/env bash
#
# build.sh - builds PureTestImage from scratch on a Debian/Ubuntu host.
#
# Output:
#   output/puretest.img  (hybrid BIOS+UEFI bootable GPT raw disk image)
#
# Partition layout:
#   p1: 1MiB..2MiB   BIOS boot partition (for GRUB's core.img on GPT)
#   p2: 2MiB..66MiB  EFI System Partition (FAT32, mounted at /boot/efi)
#   p3: 66MiB..1.5G  Debian rootfs (ext4, LABEL=PUREROOT)
#   p4: 1.5G..end    Data partition (FAT32, LABEL=DATADISK, type Microsoft
#                    basic data so Windows auto-mounts it when plugged in)
#
# Requirements on host:
#   debootstrap rsync parted dosfstools e2fsprogs util-linux grub-pc-bin grub-efi-amd64-bin
#
# Usage:
#   sudo ./scripts/build.sh
#
set -euo pipefail
export LC_ALL=C
export LANG=C

# ------------------------------------------------------------------ setup
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$REPO_ROOT/output"
IMG="$OUT/puretest.img"
TMP=$(mktemp -d)
LOOP=""

# ------------------------------------------------------------ knobs (env)
RELEASE="${RELEASE:-bookworm}"                 # Debian suite
MIRROR="${MIRROR:-http://deb.debian.org/debian}"
IMG_SIZE="${IMG_SIZE:-2.6G}"                   # total image file size
ROOT_SIZE="${ROOT_SIZE:-1.5G}"                 # root partition size
ESP_SIZE="${ESP_SIZE:-64MiB}"                  # EFI System Partition size
ALIGN="1MiB"
ROOT_PASS="${ROOT_PASS:-puretest}"             # default root password: puretest
CUSTOM_PACKAGES="${CUSTOM_PACKAGES:-g++ make binutils time usbutils pciutils util-linux less nano kbd console-setup locales firmware-linux-free firmware-realtek firmware-iwlwifi firmware-atheros firmware-misc-nonfree amd64-microcode intel-microcode}"
USE_CACHE="${USE_CACHE:-1}"                    # 1 = cache debian .deb packages; 0 = fresh download
CACHE_DIR="${CACHE_DIR:-$REPO_ROOT/.cache}"
APT_CACHE="$CACHE_DIR/apt"
USE_BACKPORTS_KERNEL="${USE_BACKPORTS_KERNEL:-1}" # 1 = Linux 6.12+ LTS from bookworm-backports (supports Zen 5 & modern CPUs)

cleanup() {
    set +e
    # An aborted build can leave chroot bind-mounts (/proc,/dev,/sys) up.
    # Unmount all mountpoints under $TMP recursively using lazy unmount.
    if command -v findmnt >/dev/null 2>&1; then
        for m in $(findmnt -rn -o TARGET 2>/dev/null | grep "^$TMP" | sort -r); do
            umount -l "$m" 2>/dev/null
        done
    fi
    for m in "$TMP/root/var/cache/apt/archives" \
             "$TMP/root/proc" "$TMP/root/sys" "$TMP/root/dev" \
             "$TMP/root-boot" "$TMP/esp" "$TMP/data-mnt"; do
        [ -d "$m" ] && umount -l "$m" 2>/dev/null
    done
    [ -n "$LOOP" ] && losetup -d "$LOOP" 2>/dev/null

    # Safety check: never rm -rf if any mount is still active under $TMP to protect host
    if grep -q "$TMP" /proc/mounts 2>/dev/null; then
        echo "WARNING: Mounts under $TMP are still active; skipped rm -rf to protect host system." >&2
    else
        rm -rf "$TMP"
    fi
}
trap cleanup EXIT

step() { echo; echo "### $1"; }

need_root() {
    [ "$(id -u)" -eq 0 ] || { echo "ERROR: run with sudo:  sudo ./scripts/build.sh" >&2; exit 1; }
}

need_cmd() {
    command -v "$1" >/dev/null || { echo "ERROR: missing host tool '$1'"; exit 1; }
}

need_root
for c in debootstrap rsync parted losetup mkfs.ext4 mkfs.vfat chroot grub-install; do
    need_cmd "$c"
done
mkdir -p "$TMP/root" "$OUT"

if [ "$USE_CACHE" = "1" ]; then
    mkdir -p "$APT_CACHE/partial"
    chmod -R 777 "$APT_CACHE"
    mkdir -p "$TMP/root/var/cache/apt/archives/partial"
    mount --bind "$APT_CACHE" "$TMP/root/var/cache/apt/archives"
    echo "  Package cache active: $APT_CACHE ($(ls -1 "$APT_CACHE"/*.deb 2>/dev/null | wc -l) deb(s) cached)"
fi

step "Debootstrap $RELEASE amd64 (minbase) — first run downloads ~100 MB"
debootstrap --arch=amd64 --variant=minbase --include=ca-certificates \
    "$RELEASE" "$TMP/root" "$MIRROR"

# ========================================================= 1. Debian install
step "Configure rootfs (kernel, g++, packages, Secure Boot shim)"
mount --bind /dev  "$TMP/root/dev"
mount --bind /proc "$TMP/root/proc"
mount --bind /sys  "$TMP/root/sys"
cp /etc/resolv.conf "$TMP/root/etc/resolv.conf"

chroot "$TMP/root" /bin/bash -s <<EOF
    set -e
    export DEBIAN_FRONTEND=noninteractive
    echo 'APT::Install-Recommends "false";' > /etc/apt/apt.conf.d/99puretest
    # Enable contrib, non-free, and non-free-firmware for hardware drivers & firmware
    cat > /etc/apt/sources.list <<SOURCES
deb $MIRROR $RELEASE main contrib non-free non-free-firmware
deb $MIRROR ${RELEASE}-updates main contrib non-free non-free-firmware
deb $MIRROR ${RELEASE}-backports main contrib non-free non-free-firmware
SOURCES
    # Acquire::Retries cushions transient network failures (this image is
    # usually built over a flaky VPN/WAN link from Windows).
    apt-get -o Acquire::Retries=5 update
    # systemd-sysv is REQUIRED: it provides /sbin/init.
    # shim-signed and grub-efi-amd64-signed provide Microsoft-signed UEFI Secure Boot support.
    apt-get -o Acquire::Retries=5 install -y --no-install-recommends \
        $CUSTOM_PACKAGES kmod initramfs-tools systemd-sysv \
        shim-signed grub-efi-amd64-signed

    # Generate UTF-8 locales (en_US and ru_RU)
    if [ -f /etc/locale.gen ]; then
        sed -i 's/^# *\(ru_RU.UTF-8 UTF-8\)/\1/' /etc/locale.gen 2>/dev/null || true
        sed -i 's/^# *\(en_US.UTF-8 UTF-8\)/\1/' /etc/locale.gen 2>/dev/null || true
        locale-gen || true
        update-locale LANG=ru_RU.UTF-8 LC_ALL=ru_RU.UTF-8 2>/dev/null || true
    fi

    # Modern Linux kernel (6.12+ LTS from backports) + cpupower for Zen 5 (Family 1Ah) & modern hardware
    if [ "$USE_BACKPORTS_KERNEL" = "1" ] && [ "$RELEASE" = "bookworm" ]; then
        echo "  Installing modern kernel (Linux 6.12+ LTS) and linux-cpupower from ${RELEASE}-backports..."
        apt-get -o Acquire::Retries=5 install -y --no-install-recommends -t ${RELEASE}-backports \
            linux-image-amd64 linux-cpupower
    else
        apt-get -o Acquire::Retries=5 install -y --no-install-recommends \
            linux-image-amd64
    fi
    [ "$USE_CACHE" != "1" ] && apt-get clean
    # drop apt's downloaded package lists (~40-60 MB) — saves real space in the image
    rm -rf /var/lib/apt/lists/*
EOF

[ -n "$ROOT_PASS" ] && printf 'root:%s\n' "$ROOT_PASS" | chroot "$TMP/root" chpasswd
rm -f "$TMP/root/etc/resolv.conf"
umount -l "$TMP/root/sys" 2>/dev/null || true
umount -l "$TMP/root/proc" 2>/dev/null || true
umount -l "$TMP/root/dev" 2>/dev/null || true
if [ "$USE_CACHE" = "1" ]; then
    umount -l "$TMP/root/var/cache/apt/archives" 2>/dev/null || true
fi

# kernel + initramfs symlinks so grub.cfg can reference stable paths (version sort to pick latest)
KERNEL_IMG=$(cd "$TMP/root/boot" && ls -1v vmlinuz-* 2>/dev/null | grep -v '^vmlinuz$' | tail -1)
INITRD_IMG=$(cd "$TMP/root/boot" && ls -1v initrd.img-* 2>/dev/null | grep -v '^initrd.img$' | tail -1)

if [ -z "$KERNEL_IMG" ] || [ ! -f "$TMP/root/boot/$KERNEL_IMG" ]; then
    echo "ERROR: Kernel image not found in $TMP/root/boot!" >&2
    exit 1
fi
if [ -z "$INITRD_IMG" ] || [ ! -f "$TMP/root/boot/$INITRD_IMG" ]; then
    echo "ERROR: Initramfs image not found in $TMP/root/boot!" >&2
    exit 1
fi

( cd "$TMP/root/boot" && ln -sf "$KERNEL_IMG" vmlinuz && ln -sf "$INITRD_IMG" initrd.img )
( cd "$TMP/root" && ln -sf "boot/$KERNEL_IMG" vmlinuz && ln -sf "boot/$INITRD_IMG" initrd.img )
echo "  Boot symlinks: /boot/vmlinuz -> $KERNEL_IMG, /boot/initrd.img -> $INITRD_IMG"

step "Install overlay (harness, fstab, systemd unit, rescue tools)"
rsync -a "$REPO_ROOT/board/overlay/" "$TMP/root/"
rm -f "$TMP/root/etc/console-setup/cached_"* 2>/dev/null || true
chroot "$TMP/root" setupcon --save-only 2>/dev/null || true
chmod +x "$TMP/root/opt/puretest/runner.sh" 2>/dev/null || true
chmod +x "$TMP/root/usr/local/bin/"* 2>/dev/null || true

# Offline enable/mask, straight from the host (no running systemd needed).
systemctl --root="$TMP/root" enable puretest.service || true
systemctl --root="$TMP/root" mask getty@tty1.service || true

# Explicitly ensure target symlinks exist so units run unconditionally
mkdir -p "$TMP/root/etc/systemd/system/multi-user.target.wants"
ln -sf /etc/systemd/system/puretest.service "$TMP/root/etc/systemd/system/multi-user.target.wants/puretest.service"
mkdir -p "$TMP/root/etc/systemd/system/getty.target.wants"
ln -sf /lib/systemd/system/getty@.service "$TMP/root/etc/systemd/system/getty.target.wants/getty@tty2.service"

# ================================================================ 2. image
step "Create $IMG_SIZE GPT image ($IMG)"
# truncate only accepts INTEGER sizes, so convert e.g. '2.6G' to bytes first
IMG_BYTES=$(LC_ALL=C numfmt --from=iec "${IMG_SIZE//,/.}" 2>/dev/null || true)
if [ -z "$IMG_BYTES" ] || [ "$IMG_BYTES" -le 0 ]; then
    IMG_BYTES=$(LC_ALL=C awk -v s="${IMG_SIZE//,/.}" '
        BEGIN {
            u = tolower(substr(s, length(s)));
            v = substr(s, 1, length(s)-1) + 0;
            if (u == "g") printf "%.0f", v * 1024 * 1024 * 1024;
            else if (u == "m") printf "%.0f", v * 1024 * 1024;
            else if (u == "k") printf "%.0f", v * 1024;
            else printf "%.0f", s + 0;
        }' 2>/dev/null || true)
fi
if [ -z "$IMG_BYTES" ] || [ "$IMG_BYTES" -le 0 ]; then
    echo "ERROR: cannot parse IMG_SIZE='$IMG_SIZE' (examples: 2.6G, 3G, 16G)" >&2
    exit 1
fi
# round UP to a 1MiB boundary: '2.6G' comes out of numfmt as 2791728743 bytes,
# which is NOT a multiple of 512 -> losetup warns "file does not end on a 512-byte
# sector boundary" and parted refuses to place the backup GPT table.
ALIGN_BYTES=$((1024 * 1024))
IMG_BYTES=$(( ((IMG_BYTES + ALIGN_BYTES - 1) / ALIGN_BYTES) * ALIGN_BYTES ))
truncate -s "$IMG_BYTES" "$IMG"

to_mib() {
    local s="$1"
    local bytes
    bytes=$(LC_ALL=C numfmt --from=iec "${s//,/.}" 2>/dev/null || true)
    if [ -z "$bytes" ] || [ "$bytes" -le 0 ]; then
        bytes=$(LC_ALL=C awk -v str="${s//,/.}" '
            BEGIN {
                u = tolower(substr(str, length(str)));
                v = substr(str, 1, length(str)-1) + 0;
                if (u == "g") printf "%.0f", v * 1024 * 1024 * 1024;
                else if (u == "m") printf "%.0f", v * 1024 * 1024;
                else if (u == "k") printf "%.0f", v * 1024;
                else printf "%.0f", str + 0;
            }' 2>/dev/null || true)
    fi
    echo $(( (bytes + 1048576 - 1) / 1048576 ))
}

ESP_MIB=$(to_mib "$ESP_SIZE")
ROOT_MIB=$(to_mib "$ROOT_SIZE")
[ "$ESP_MIB" -lt 32 ] && ESP_MIB=64
[ "$ROOT_MIB" -lt 1024 ] && ROOT_MIB=1536

ESP_START=2
ESP_END=$((ESP_START + ESP_MIB))
ROOT_START=$ESP_END
ROOT_END=$((ROOT_START + ROOT_MIB))

# =========================================================== 3. partition
step "Partition GPT (BIOS_boot, EFI, PUREROOT, DATADISK)"
parted -s "$IMG" mklabel gpt
parted -s "$IMG" mkpart BIOS_boot 1MiB "${ESP_START}MiB"
parted -s "$IMG" set 1 bios_grub on
parted -s "$IMG" mkpart EFI "${ESP_START}MiB" "${ESP_END}MiB"
parted -s "$IMG" set 2 boot on
parted -s "$IMG" set 2 esp on
parted -s "$IMG" mkpart root "${ROOT_START}MiB" "${ROOT_END}MiB"
parted -s "$IMG" mkpart data "${ROOT_END}MiB" 100%
# make data partition Windows-mountable: GPT type -> Microsoft basic data
# (Windows refuses FAT partitions whose GPT type is a Linux GUID)
parted -s "$IMG" set 4 msftdata on

LOOP=$(losetup -f --show -P "$IMG")
PART="$LOOP" # /dev/loopN ; partitions named loopNp1..p4

step "mkfs partitions"
mkfs.vfat -n EFIBOOT  "$PART"p2
mkfs.ext4 -F -L PUREROOT "$PART"p3
mkfs.vfat -n DATADISK "$PART"p4

step "Populate root, ESP and DATADISK"
mkdir -p "$TMP/root-boot" "$TMP/esp" "$TMP/data-mnt"
mount "$PART"p3 "$TMP/root-boot"
mount "$PART"p2 "$TMP/esp"
mount "$PART"p4 "$TMP/data-mnt"

# copy rootfs (excluding live device/fs mounts), preserve perms/ownership
( cd "$TMP/root" \
   && tar --exclude='./dev/*' --exclude='./proc/*' --exclude='./sys/*' \
          --exclude='./tmp/*' --exclude='./run/*' --exclude='./lost+found' \
          --exclude='./var/cache/apt/archives/*.deb' \
          -cf - . ) | ( cd "$TMP/root-boot" && tar -xf - )

# preload ready-made tests into DATADISK/tests (so the flash drive boots
# straight into a working menu — no need to write tests from Windows).
# NOTE: -rt, not -a: FAT32 has no owner/group (rsync -a would fail on chown)
if [ -d "$REPO_ROOT/tests" ]; then
    rsync -rt --no-o --no-g "$REPO_ROOT/tests/" "$TMP/data-mnt/tests/"
    echo "  preloaded $(find "$REPO_ROOT/tests" -maxdepth 1 -type d ! -name tests | wc -l) test folder(s) into DATADISK/tests"
fi

# Preload editable runner, config, test lists and documentation to DATADISK root
[ -f "$REPO_ROOT/board/overlay/opt/puretest/runner.sh" ] && cp "$REPO_ROOT/board/overlay/opt/puretest/runner.sh" "$TMP/data-mnt/runner.sh.template"
[ -f "$REPO_ROOT/config.env" ] && cp "$REPO_ROOT/config.env" "$TMP/data-mnt/config.env"
[ -f "$REPO_ROOT/run_list.txt" ] && cp "$REPO_ROOT/run_list.txt" "$TMP/data-mnt/run_list.txt.sample"
[ -f "$REPO_ROOT/tests/README.txt" ] && cp "$REPO_ROOT/tests/README.txt" "$TMP/data-mnt/README.txt"

umount "$TMP/data-mnt"

# ========================================================= 4. GRUB BIOS+UEFI & Secure Boot
step "Install GRUB — BIOS (i386-pc, MBR+core.img into BIOS_boot part)"
grub-install --target=i386-pc \
    --boot-directory="$TMP/root-boot/boot" \
    --modules="part_gpt fat ext2 search search_label" \
    --force "$PART" || echo "WARN: BIOS grub-install failed (UEFI image still works)"

step "Install GRUB — UEFI with Secure Boot (Microsoft-signed shim + Debian-signed GRUB)"
mkdir -p "$TMP/esp/EFI/BOOT" "$TMP/esp/boot/grub" "$TMP/esp/EFI/debian"

SHIM_SRC="$TMP/root-boot/usr/lib/shim/shimx64.efi.signed"
GRUB_SIGNED_SRC="$TMP/root-boot/usr/lib/grub/x86_64-efi-signed/grubx64.efi.signed"
MM_SRC="$TMP/root-boot/usr/lib/shim/mmx64.efi"

if [ -f "$SHIM_SRC" ] && [ -f "$GRUB_SIGNED_SRC" ]; then
    echo "  Installing signed UEFI Secure Boot binaries (shim + signed GRUB)..."
    cp "$SHIM_SRC" "$TMP/esp/EFI/BOOT/BOOTX64.EFI"
    cp "$GRUB_SIGNED_SRC" "$TMP/esp/EFI/BOOT/grubx64.efi"
    cp "$GRUB_SIGNED_SRC" "$TMP/esp/EFI/debian/grubx64.efi"
    [ -f "$MM_SRC" ] && cp "$MM_SRC" "$TMP/esp/EFI/BOOT/mmx64.efi"
    # NOTE: Never copy fbx64.efi to a live USB / removable image!
    # fbx64.efi is the fallback NVRAM restorer. When present on removable media without BOOT.CSV,
    # it fails and reboots the machine in an infinite loop ("Boot Option Restoration / Resetting in 4 seconds").
    echo "  UEFI Secure Boot enabled: BOOTX64.EFI (shim) -> grubx64.efi (signed)"
else
    echo "  WARN: Signed shim/grub packages not found inside rootfs; falling back to host grub-install"
    grub-install --target=x86_64-efi \
        --efi-directory="$TMP/esp" \
        --boot-directory="$TMP/root-boot/boot" \
        --modules="part_gpt fat ext2 search search_label" \
        --removable --no-nvram || { echo "ERROR: EFI grub-install failed"; exit 1; }
fi

# Install GRUB Unicode font for Cyrillic menu rendering
mkdir -p "$TMP/root-boot/boot/grub/fonts" "$TMP/esp/boot/grub/fonts" "$TMP/esp/EFI/BOOT/fonts"
for gf in "$TMP/root-boot/boot/grub/fonts/unicode.pf2" "$TMP/root-boot/usr/share/grub/unicode.pf2" /usr/share/grub/unicode.pf2; do
    if [ -f "$gf" ]; then
        cp "$gf" "$TMP/root-boot/boot/grub/fonts/unicode.pf2" 2>/dev/null || true
        cp "$gf" "$TMP/esp/boot/grub/fonts/unicode.pf2" 2>/dev/null || true
        cp "$gf" "$TMP/esp/EFI/BOOT/fonts/unicode.pf2" 2>/dev/null || true
        echo "  Installed GRUB Unicode font for Cyrillic menu support"
        break
    fi
done

# Populate grub.cfg in all discovery locations for BIOS, UEFI, and Debian signed GRUB
cp "$REPO_ROOT/board/grub.cfg.in" "$TMP/root-boot/boot/grub/grub.cfg"
cp "$REPO_ROOT/board/grub.cfg.in" "$TMP/esp/EFI/BOOT/grub.cfg"
cp "$REPO_ROOT/board/grub.cfg.in" "$TMP/esp/EFI/debian/grub.cfg"
cp "$REPO_ROOT/board/grub.cfg.in" "$TMP/esp/boot/grub/grub.cfg"

sync
umount "$TMP/root-boot"
umount "$TMP/esp"
losetup -d "$LOOP"; LOOP=""

# ================================================================ 5. done
chown "${SUDO_USER:-$(whoami)}" "$IMG" 2>/dev/null || true

step "Compressing image to puretest.img.tar.gz (max compression: gzip -9)"
if command -v pigz >/dev/null 2>&1; then
    tar -I "pigz -9" -cf "$OUT/puretest.img.tar.gz" -C "$OUT" puretest.img
else
    GZIP="-9" tar -czf "$OUT/puretest.img.tar.gz" -C "$OUT" puretest.img
fi
chown "${SUDO_USER:-$(whoami)}" "$OUT/puretest.img.tar.gz" 2>/dev/null || true

step "DONE"
echo "  Raw Image : $IMG ($(du -h "$IMG" | cut -f1), GPT: BIOS/EFI/root/data)"
echo "  Archive   : $OUT/puretest.img.tar.gz ($(du -h "$OUT/puretest.img.tar.gz" | cut -f1))"
echo "  Write to a USB stick in RAW-DD mode:"
echo "    Windows: Rufus -> select $IMG -> 'DD image' mode  (or Etcher)"
echo "    Linux : sudo dd if=$IMG of=/dev/sdX bs=4M status=progress"
echo "  Tests are already inside DATADISK/tests; add more anytime —"
echo "  the layout is described in board/overlay/opt/puretest/README.txt."