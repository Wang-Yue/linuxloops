#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail

# Minimal ChromeOS Flex loop-image installer for Debian 13 (Trixie)
# Derived from ChromeOS Flex support in https://github.com/sebanc/linuxloops
# Usage: sudo bash install-chromeos-flex.sh /path/to/chromeos-flex.img [size_in_GB]

if [ "${EUID}" -ne 0 ]; then
    echo "Please run as root (e.g., sudo bash $0 ...)." >&2
    exit 1
fi

if [ $# -lt 1 ] || [ $# -gt 2 ]; then
    echo "Usage: sudo bash $0 <output_image_path> [size_in_GB (default: 32, min: 14)]" >&2
    exit 1
fi

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

IMG_FILE="$(realpath -m "$1")"
SIZE_GB="${2:-32}"

if ! [[ "$SIZE_GB" =~ ^[0-9]+$ ]] || [ "$SIZE_GB" -lt 14 ]; then
    echo "Error: size_in_GB must be an integer >= 14." >&2
    exit 1
fi

# Check required host tools on Debian 13
for cmd in awk blkid busybox cpio curl dd findmnt fdisk losetup lsblk mkfs.ext4 mkfs.fat modprobe partprobe realpath sfdisk sha1sum tune2fs unzip e2fsck; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "Missing required command: $cmd" >&2
        echo "On Debian 13, install with: sudo apt install curl unzip fdisk util-linux e2fsprogs dosfstools cpio busybox kmod parted" >&2
        exit 1
    fi
done

IMG_DIR="$(dirname "$IMG_FILE")"
mkdir -p "$IMG_DIR"

HOST_FSTYPE="$(findmnt -n -o FSTYPE -T "$IMG_DIR")"
if [ "$HOST_FSTYPE" = "btrfs" ]; then
    echo "Error: ChromeOS Flex kernel does not support btrfs. Please store the .img on ext4/xfs/etc." >&2
    exit 1
fi

HOST_SRC="$(findmnt -n -o SOURCE -T "$IMG_DIR")"
if [ "$(lsblk -no TYPE "$HOST_SRC" 2>/dev/null | head -n1)" = "crypt" ]; then
    echo "Warning: Target directory is on an encrypted (LUKS) partition; GRUB/ChromeOS initramfs cannot unlock LUKS at boot." >&2
    read -r -p "Continue anyway? (type yes): " confirm
    [ "$confirm" = "yes" ] || exit 1
fi

WORK_DIR="$(mktemp -d "$IMG_DIR"/crosflex.XXXXXX)"
IMG_LOOP=""
REC_LOOP=""

cleanup() {
    set +e
    for mp in "$WORK_DIR/mnt/efi" "$WORK_DIR/mnt/tmp" "$WORK_DIR/mnt/rootc" "$WORK_DIR/mnt/roota"; do
        mountpoint -q "$mp" && umount "$mp"
    done
    [ -n "$REC_LOOP" ] && losetup -d "$REC_LOOP" 2>/dev/null
    [ -n "$IMG_LOOP" ] && losetup -d "$IMG_LOOP" 2>/dev/null
    rm -rf "$WORK_DIR"
}
trap cleanup EXIT INT TERM

# 1. Download and verify official ChromeOS Flex recovery image
echo "[1/5] Fetching official ChromeOS Flex recovery metadata..."
CONF_DATA="$(curl -fsSL --connect-timeout 30 --retry 5 https://dl.google.com/dl/edgedl/chromeos/recovery/cloudready_recovery.conf)"
REC_URL="$(printf '%s\n' "$CONF_DATA" | awk -v RS='' '/reven/ {for(i=1;i<=NF;i++) if($i ~ /^url=/) {sub(/^url=/,"",$i); u=$i}} END{print u}')"
REC_SHA1="$(printf '%s\n' "$CONF_DATA" | awk -v RS='' '/reven/ {for(i=1;i<=NF;i++) if($i ~ /^sha1=/) {sub(/^sha1=/,"",$i); s=$i}} END{print s}')"

if [ -z "$REC_URL" ] || [ -z "$REC_SHA1" ]; then
    echo "Error: Failed to parse ChromeOS Flex (reven) URL/SHA1 from Google recovery config." >&2
    exit 1
fi

echo "[2/5] Downloading and verifying recovery image..."
curl -fL --progress-bar --connect-timeout 60 --retry 5 -o "$WORK_DIR/recovery.zip" "$REC_URL"
ACTUAL_SHA1="$(sha1sum "$WORK_DIR/recovery.zip" | awk '{print $1}')"
if [ "$ACTUAL_SHA1" != "$REC_SHA1" ]; then
    echo "Error: SHA1 mismatch (expected $REC_SHA1, got $ACTUAL_SHA1)." >&2
    exit 1
fi

unzip -q "$WORK_DIR/recovery.zip" -d "$WORK_DIR/rec"
rm -f "$WORK_DIR/recovery.zip"
REC_BIN="$(ls "$WORK_DIR"/rec/chromeos_*.bin | head -n1)"
REC_LOOP="$(losetup --show -rfP "$REC_BIN")"
partprobe "$REC_LOOP" 2>/dev/null || true
udevadm settle 2>/dev/null || sleep 2

declare -a PART_UUIDS
for i in {1..12}; do
    PART_UUIDS[$i]="$(blkid -o value -s PARTUUID "${REC_LOOP}p${i}")"
done

# 2. Create sparse disk image and ChromeOS 12-partition GPT table
echo "[3/5] Creating ${SIZE_GB}GB sparse image and GPT layout at $IMG_FILE..."
rm -f "$IMG_FILE" "${IMG_FILE}.grub.cfg"
truncate -s "${SIZE_GB}G" "$IMG_FILE"
IMG_LOOP="$(losetup --show -fP "$IMG_FILE")"

{
    echo "label: gpt"
    echo "2  : size=64M,   type=FE3A2A5D-4F32-41A7-B725-ACCC3285A309, name=\"KERN-A\",     uuid=${PART_UUIDS[2]}"
    echo "3  : size=4G,    type=3CB8E202-3B7E-47DD-8A3C-7FF2A13CFCEC, name=\"ROOT-A\",     uuid=${PART_UUIDS[3]}"
    echo "4  : size=64M,   type=FE3A2A5D-4F32-41A7-B725-ACCC3285A309, name=\"KERN-B\",     uuid=${PART_UUIDS[4]}"
    echo "5  : size=4G,    type=3CB8E202-3B7E-47DD-8A3C-7FF2A13CFCEC, name=\"ROOT-B\",     uuid=${PART_UUIDS[5]}"
    echo "6  : size=1K,    type=FE3A2A5D-4F32-41A7-B725-ACCC3285A309, name=\"KERN-C\",     uuid=${PART_UUIDS[6]}"
    echo "7  : size=1G,    type=3CB8E202-3B7E-47DD-8A3C-7FF2A13CFCEC, name=\"ROOT-C\",     uuid=${PART_UUIDS[7]}"
    echo "8  : size=16M,   type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, name=\"OEM\",        uuid=${PART_UUIDS[8]}"
    echo "9  : size=1K,    type=2E0A753D-9E48-43B0-8337-B15192CB1B5E, name=\"reserved\",   uuid=${PART_UUIDS[9]}"
    echo "10 : size=1K,    type=2E0A753D-9E48-43B0-8337-B15192CB1B5E, name=\"reserved\",   uuid=${PART_UUIDS[10]}"
    echo "11 : size=8M,    type=CAB6E88E-ABF3-4102-A07A-D4BB9BE3C1D3, name=\"RWFW\",       uuid=${PART_UUIDS[11]}"
    echo "12 : size=64M,   type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B, name=\"EFI-SYSTEM\", uuid=${PART_UUIDS[12]}"
    echo "1  :             type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, name=\"STATE\",      uuid=${PART_UUIDS[1]}"
} | sfdisk -w always -W always "$IMG_LOOP" >/dev/null

partprobe "$IMG_LOOP" 2>/dev/null || true
udevadm settle 2>/dev/null || sleep 2

# 3. Populate partitions
echo "[4/5] Copying ChromeOS Flex partitions..."
mkdir -p "$WORK_DIR/mnt/"{roota,rootc,efi,tmp}

mkfs.ext4 -q -E nodiscard -F -L "H-STATE" "${IMG_LOOP}p1"

for i in 2 3 4 5 6 8 9 10 11; do
    src_part="$i"
    [ "$i" -eq 2 ] && src_part=4
    dd if="${REC_LOOP}p${src_part}" of="${IMG_LOOP}p${i}" bs=4M conv=notrunc status=none
done

mkfs.ext4 -q -E nodiscard -F -L "ROOT-C" "${IMG_LOOP}p7"
for feat in large_dir metadata_csum_seed orphan_file; do
    if tune2fs -l "${IMG_LOOP}p7" | grep -q -w "$feat"; then
        tune2fs -O "^${feat}" "${IMG_LOOP}p7" >/dev/null
    fi
done

mkfs.fat -F 16 -S 4096 -n "EFI" "${IMG_LOOP}p12" >/dev/null
mount "${REC_LOOP}p12" "$WORK_DIR/mnt/tmp"
mount "${IMG_LOOP}p12" "$WORK_DIR/mnt/efi"
cp -r "$WORK_DIR/mnt/tmp/"* "$WORK_DIR/mnt/efi/"
umount "$WORK_DIR/mnt/efi" "$WORK_DIR/mnt/tmp"

losetup -d "$REC_LOOP"; REC_LOOP=""
rm -rf "$WORK_DIR/rec"

mount -o ro "${IMG_LOOP}p3" "$WORK_DIR/mnt/roota"
ROOTA="$WORK_DIR/mnt/roota"
LD_LIBRARY_PATH="$ROOTA/lib64:$ROOTA/usr/lib64" "$ROOTA/lib64/ld-linux-x86-64.so.2" "$ROOTA/usr/bin/cgpt" add -i 2 -S 0 -T 15 -P 15 "$IMG_LOOP"
LD_LIBRARY_PATH="$ROOTA/lib64:$ROOTA/usr/lib64" "$ROOTA/lib64/ld-linux-x86-64.so.2" "$ROOTA/usr/bin/cgpt" add -i 4 -S 0 -T 15 -P 0 "$IMG_LOOP"
LD_LIBRARY_PATH="$ROOTA/lib64:$ROOTA/usr/lib64" "$ROOTA/lib64/ld-linux-x86-64.so.2" "$ROOTA/usr/bin/cgpt" add -i 6 -S 0 -T 15 -P 0 "$IMG_LOOP"

# 4. Build initramfs and extract kernel/firmware/modules into p7 (ROOT-C)
echo "[5/5] Building initramfs, kernel, and GRUB config..."
mount "${IMG_LOOP}p7" "$WORK_DIR/mnt/rootc"
ROOTC="$WORK_DIR/mnt/rootc"
INITRAMFS="$WORK_DIR/initramfs"
mkdir -p "$INITRAMFS"/{etc,proc,sys,tmp,dev,usr/bin,usr/mbin,usr/sbin,usr/lib}
ln -s usr/bin "$INITRAMFS/bin"
ln -s usr/sbin "$INITRAMFS/sbin"
ln -s usr/lib "$INITRAMFS/lib"
ln -s usr/lib "$INITRAMFS/lib64"

copy_bin() {
    local dest="$1" name="$2" src lib base
    src="$(command -v "$name")"
    cp -L "$src" "$INITRAMFS/$dest/"
    while read -r lib; do
        [ -e "$lib" ] || continue
        base="$(basename "$lib")"
        [ -e "$INITRAMFS/usr/lib/$base" ] || cp -L "$lib" "$INITRAMFS/usr/lib/$base"
    done < <(ldd "$src" 2>/dev/null | awk '{for(i=1;i<=NF;i++) if ($i ~ /^\//) print $i}' || true)
}

copy_bin usr/bin bash
copy_bin usr/bin busybox
for tool in blkid e2fsck losetup mkfs.ext4 modprobe; do
    copy_bin usr/mbin "$tool"
done
for gcc_lib in /lib/x86_64-linux-gnu/libgcc_s.so.1 /usr/lib/x86_64-linux-gnu/libgcc_s.so.1 /usr/lib/libgcc_s.so.1; do
    if [ -e "$gcc_lib" ]; then
        [ -e "$INITRAMFS/usr/lib/libgcc_s.so.1" ] || cp -L "$gcc_lib" "$INITRAMFS/usr/lib/libgcc_s.so.1"
        break
    fi
done

cat > "$INITRAMFS/init" <<'INIT_EOF'
#!/usr/bin/bash
export PATH=/usr/mbin:/usr/sbin:/usr/bin:/sbin:/bin
export LD_LIBRARY_PATH=/usr/lib

busybox mount -t proc none /proc
busybox mount -t sysfs none /sys
busybox mount -t devtmpfs none /dev
busybox --install -s
ln -s /proc/mounts /etc/mtab

timeout=0
until false; do
    [ -n "$img_uuid" ] && img_part="$(blkid --match-token PARTUUID="$img_uuid" | cut -d':' -f1)"
    [ -b "$img_part" ] && break
    [ "$timeout" -eq 15 ] && { echo "Host partition ($img_uuid) not found" > /dev/kmsg; exec sh; }
    timeout=$((timeout + 1))
    sleep 1
done

mkdir -p /mainroot
fstype="$(blkid -s TYPE -o value "$img_part")"
modprobe "$fstype" 2>/dev/null || true
mount -n -t "$fstype" "$img_part" /mainroot || { echo "Failed to mount $img_part ($fstype)" > /dev/kmsg; exec sh; }

[ -f "/mainroot${img_path}" ] || { echo "Image /mainroot${img_path} not found" > /dev/kmsg; exec sh; }
[ -b /dev/loop0 ] || mknod -m660 /dev/loop0 b 7 0
losetup --direct-io=off -P /dev/loop0 "/mainroot${img_path}"
partpath=/dev/loop0p

[ "$bootimage" = "B" ] && bootpart=5 || bootpart=3
printf '\000' | dd of="${partpath}${bootpart}" seek=$((0x464 + 3)) conv=notrunc count=1 bs=1 status=none
mkdir -p /chromeosroot
mount "${partpath}${bootpart}" /chromeosroot

touch /chromeosroot/.nodelta
cat > /chromeosroot/sbin/chromeos_startup <<'STARTUP_EOF'
#!/bin/bash
mount_or_fail() { echo "mount_or_fail: $*"; mount "$@" || reboot -f; }
mount_with_log() { echo "mount_with_log: $*"; mount "$@"; }

exec 1>>/root/chromeos_startup_log 2>&1
systemd-tmpfiles --create --remove --boot --prefix /dev --prefix /proc --prefix /run

mount_with_log -t efivarfs -o nosuid,nodev,noexec efivarfs /sys/firmware/efi/efivars
mount_with_log -t debugfs -o nosuid,nodev,noexec,mode=0750,uid=0,gid=$(grep '^debugfs-access:' /etc/group | cut -d':' -f3) debugfs /sys/kernel/debug
mount_with_log -t tracefs -o nosuid,nodev,noexec,mode=0755 tracefs /sys/kernel/tracing
mount_with_log -t configfs -o nosuid,nodev,noexec configfs /sys/kernel/config
mount_with_log -t bpf -o nosuid,nodev,noexec,mode=0770,gid=$(grep '^bpf-access:' /etc/group | cut -d':' -f3) bpf /sys/fs/bpf
mount_with_log -t securityfs -o nosuid,nodev,noexec securityfs /sys/kernel/security
sysctl -q --system
mount_with_log -o bind /run/namespaces /run/namespaces
mount_with_log --make-private /run/namespaces

data_partition="$(df -h --output=source / | tail -1 | sed 's/.$//')1"
[ -b "$data_partition" ] || { echo "Missing $data_partition"; reboot -f; }
tune2fs -g 20119 -O encrypt,project,quota,verity -Q usrquota,grpquota,prjquota "$data_partition"
mount_or_fail -o nosuid,nodev,noexec,noatime,commit=600,discard "$data_partition" /mnt/stateful_partition
[ -f /mnt/stateful_partition/factory_install_reset ] && find /mnt/stateful_partition -mindepth 1 -delete
mount_with_log -o ro,nosuid,nodev,noexec /dev/loop0p8 /usr/share/oem
systemd-tmpfiles --create --remove --boot --prefix /mnt/stateful_partition
mount_or_fail -o bind /mnt/stateful_partition/home /home
mount_with_log -o remount,nosuid,nodev,noexec,nosymfollow /home
[ -f /etc/init/tpm2-simulator.conf ] && initctl start tpm2-simulator
mkdir -p /mnt/stateful_partition/encrypted/chronos /mnt/stateful_partition/encrypted/var
chmod 0755 /mnt/stateful_partition/encrypted/chronos /mnt/stateful_partition/encrypted/var
mount_or_fail -o bind /mnt/stateful_partition/encrypted /mnt/stateful_partition/encrypted
mount_or_fail -o bind /mnt/stateful_partition/encrypted/chronos /home/chronos
mount_or_fail -o bind /mnt/stateful_partition/encrypted/var /var
rm -rf /var/log
systemd-tmpfiles --create --remove --boot --prefix /home --prefix /var
mount_with_log -o bind /run /var/run
mount_with_log -o bind /run/lock /var/lock

for d in /etc/daemon-store/*/; do
    b="$(basename "$d")"
    for p in "/run/daemon-store/$b" "/run/daemon-store-cache/$b"; do
        mkdir -p "$p" && chmod 0755 "$p"
        mount_with_log -o bind "$p" "$p"
        mount_with_log --make-shared "$p"
    done
done

mount_with_log -t tmpfs -o nosuid,nodev,noexec media /media
mount_with_log --make-shared /media
systemd-tmpfiles --create --remove --boot --prefix /media

restorecon -r /home/chronos /home/root /home/user /sys/devices/system/cpu /var
for f in /home/.shadow/* /home/.shadow/.* /home/.shadow/*/*; do [ -f "$f" ] && restorecon "$f"; done

mkdir -p /var/log/asan /mnt/stateful_partition/dev_image
chmod 1777 /var/log/asan
chmod 0755 /mnt/stateful_partition/dev_image
mount_with_log -o bind /mnt/stateful_partition/dev_image /usr/local
mount_with_log -o remount,suid,dev,exec /usr/local
for sub in cache/dlc-images db/pkg lib/portage; do
    [ -d "/mnt/stateful_partition/var_overlay/$sub" ] && mount_with_log -o bind "/mnt/stateful_partition/var_overlay/$sub" "/var/$sub"
done

mount_with_log -o remount,ro /sys/kernel/security
exit 0
STARTUP_EOF
chmod 0755 /chromeosroot/sbin/chromeos_startup

if [ ! -f /chromeosroot/usr/bin/chroot.real ]; then
    mv /chromeosroot/usr/bin/chroot /chromeosroot/usr/bin/chroot.real
    cat > /chromeosroot/usr/bin/chroot <<'CHROOT_EOF'
#!/bin/bash
set -e
if [ "$EUID" -eq 0 ] && [ "${1:-}" = "." ] && [ "${2:-}" = "/usr/bin/cros_installer" ]; then
    rootpath="$(rootdev | sed 's/.$//')"
    mkdir -p /mnt/stateful_partition/rootc
    mount "${rootpath}7" /mnt/stateful_partition/rootc
    find ./lib/firmware | bsdcpio -o -H newc > /mnt/stateful_partition/rootc/firmwares.img
    find ./lib/modules  | bsdcpio -o -H newc > /mnt/stateful_partition/rootc/modules.img
    if [ "$(rootdev)" = "${rootpath}3" ]; then
        futility vbutil_kernel --get-vmlinuz "${rootpath}4" --vmlinuz-out /mnt/stateful_partition/rootc/vmlinuz.B
        echo "bootimage=B" > /mnt/stateful_partition/rootc/bootimage.cfg
    else
        futility vbutil_kernel --get-vmlinuz "${rootpath}2" --vmlinuz-out /mnt/stateful_partition/rootc/vmlinuz.A
        echo "bootimage=A" > /mnt/stateful_partition/rootc/bootimage.cfg
    fi
    umount /mnt/stateful_partition/rootc
else
    exec chroot.real "$@"
fi
CHROOT_EOF
    chmod 0755 /chromeosroot/usr/bin/chroot
fi

umount /chromeosroot
printf '\377' | dd of="${partpath}${bootpart}" seek=$((0x464 + 3)) conv=notrunc count=1 bs=1 status=none
mount -o ro "${partpath}${bootpart}" /chromeosroot

mount --move /dev /chromeosroot/dev
mount --move /sys /chromeosroot/sys
mount --move /proc /chromeosroot/proc
sync
exec switch_root /chromeosroot /sbin/init "$@"
INIT_EOF

chmod 0755 "$INITRAMFS/init"
(cd "$INITRAMFS" && find . | cpio -o -H newc --quiet > "$ROOTC/initramfs.img")

LD_LIBRARY_PATH="$ROOTA/lib64:$ROOTA/usr/lib64" "$ROOTA/lib64/ld-linux-x86-64.so.2" \
    "$ROOTA/usr/bin/futility" vbutil_kernel --get-vmlinuz "${IMG_LOOP}p2" --vmlinuz-out "$ROOTC/vmlinuz.A"
(cd "$ROOTA" && find ./lib/firmware | cpio -o -H newc --quiet > "$ROOTC/firmwares.img")
(cd "$ROOTA" && find ./lib/modules  | cpio -o -H newc --quiet > "$ROOTC/modules.img")

umount "$ROOTC" "$ROOTA"
losetup -d "$IMG_LOOP"; IMG_LOOP=""

# 5. Generate GRUB configuration snippet
IMG_UUID="$(blkid -s PARTUUID -o value "$HOST_SRC")"
if [ -z "$IMG_UUID" ]; then
    echo "Error: Could not determine PARTUUID for $HOST_SRC (LVM/RAID/virtual block devices are not supported)." >&2
    exit 1
fi
MOUNT_TARGET="$(findmnt -n -o TARGET -T "$IMG_FILE")"
if [ "$MOUNT_TARGET" = "/" ]; then
    REL_PATH="$IMG_FILE"
else
    REL_PATH="${IMG_FILE#"$MOUNT_TARGET"}"
fi

if [ -n "${SUDO_UID:-}" ] && [ -n "${SUDO_GID:-}" ]; then
    chown "${SUDO_UID}:${SUDO_GID}" "$IMG_FILE"
fi

cat > "${IMG_FILE}.grub.cfg" <<GRUB_EOF
menuentry 'ChromeOS-Flex' {
	rmmod tpm
	unset theme
	img_path="${REL_PATH}"
	img_uuid="${IMG_UUID}"
	search --no-floppy --set=root --file \${img_path}
	loopback loop \${img_path}
	if [ -f (loop,7)/bootimage.cfg ]; then source (loop,7)/bootimage.cfg; else bootimage=A; fi
	linux (loop,7)/vmlinuz.\${bootimage} img_uuid=\${img_uuid} img_path=\${img_path} bootimage=\${bootimage} loop.max_part=16 ro quiet splash boot=local noresume noswap loglevel=7 console= vt.global_cursor_default=0 cros_efi kvm-intel.vmentry_l1d_flush=always loadpin.enabled=0 loadpin.enforce=0 rootfstype=ramfs
	initrd (loop,7)/initramfs.img (loop,7)/firmwares.img (loop,7)/modules.img
}
GRUB_EOF

if [ -n "${SUDO_UID:-}" ] && [ -n "${SUDO_GID:-}" ]; then
    chown "${SUDO_UID}:${SUDO_GID}" "${IMG_FILE}.grub.cfg"
fi

echo ""
echo "Done! Image created: $IMG_FILE"
echo "GRUB entry saved to: ${IMG_FILE}.grub.cfg"
echo ""
echo "To add it to Debian 13 GRUB, run:"
echo "  cat \"${IMG_FILE}.grub.cfg\" | sudo tee -a /etc/grub.d/40_custom"
echo "  sudo update-grub"
echo ""
echo "Note: Disable Secure Boot in BIOS/UEFI before booting ChromeOS-Flex."
