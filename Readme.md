# ChromeOS Flex loop-image installer

A Bash script for creating a bootable ChromeOS Flex disk image on Debian 13
(Trixie). It creates a sparse image and a GRUB configuration snippet; it does
not install ChromeOS Flex directly to a physical disk.

This script is derived from and adapted from the ChromeOS Flex support in
[sebanc/linuxloops](https://github.com/sebanc/linuxloops). This project is
independent and is not affiliated with the linuxloops project or Google.

## Requirements

- Debian 13 (Trixie), running on an x86-64 system
- Root privileges
- A target location on a filesystem supported by the ChromeOS Flex kernel
  (do not use Btrfs)
- A supported host block device; LVM, RAID, and virtual block devices are not
  supported

Install the required packages:

```sh
sudo apt install curl unzip fdisk util-linux e2fsprogs dosfstools cpio busybox kmod parted
```

## Usage

```sh
sudo bash ./install-chromeos-flex.sh /path/to/chromeos-flex.img [size_in_GB]
```

The image size defaults to 32 GB and must be at least 14 GB. The script also
creates `/path/to/chromeos-flex.img.grub.cfg`.

To add the generated entry to Debian's GRUB configuration:

```sh
cat /path/to/chromeos-flex.img.grub.cfg | sudo tee -a /etc/grub.d/40_custom
sudo update-grub
```

Disable Secure Boot in BIOS/UEFI before booting ChromeOS Flex. The script
replaces an existing output image at the path you specify, so choose the path
carefully.

## Known issues

### Storage Management shows "System: Unknown"

ChromeOS Flex's Storage Management service (`spaced`) expects to map system
and STATE partitions to a conventional block device and its corresponding
`/sys/block` information. In this setup those partitions are inside the
`/dev/loop0` image, so ChromeOS may not be able to report the system size and
can show **"System: Unknown"** or omit capacity details.

This is a reporting limitation and does not by itself mean the STATE partition
cannot store files. The usable space is still limited by the image's configured
size and the free space on the Debian filesystem containing that image. Check
available space in the ChromeOS Files app.

There is no clean fix at the installer-script level; addressing it would
require changes to ChromeOS's storage service or booting from a conventional
physical or virtual disk instead of a loopback image.

## Security audit

This project was created to make the ChromeOS Flex loop-image setup easier to
inspect and review. The original `linuxloops` project is about 16,000 lines;
this repository narrows the scope to one 388-line installer, which is more
manageable to review. A smaller script is not, by itself, proof that software
is safe, and this review is not a formal security certification.

The following is a static review of this script:

- **Debian host changes:** The script requires root. It creates the output
  directory if needed, replaces the specified image and its `.grub.cfg` file,
  and uses a temporary `crosflex.*` directory beside the image while running.
  Its cleanup handler removes that temporary directory and detaches its loop
  devices on normal exit or handled signals. It does not install a background
  service, SSH key, scheduled task, or change host configuration by itself.
  Adding the generated GRUB snippet and running `update-grub`, as described
  above, are separate, explicit commands.
- **Network and download verification:** The script fetches recovery metadata
  from Google's `dl.google.com` recovery endpoint, then downloads the recovery
  archive at the URL in that metadata. It compares the archive's SHA-1 digest
  to the digest in the metadata. SHA-1 is not a modern collision-resistant
  signature; this check detects ordinary corruption but does not independently
  authenticate the metadata or provide a cryptographic signature of the
  download.
- **Changes inside the image:** The script creates and edits the image's
  partitions, then builds an initramfs that mounts the host filesystem and
  image at boot. It installs a replacement `chromeos_startup` to adapt startup
  to the loop-backed disk, and wraps `chroot` so ChromeOS updates can copy the
  kernel, firmware, and modules into the image. The generated startup script
  mounts `/home/chronos` as part of normal ChromeOS startup; static review
  found no code in this installer that reads or sends Google credentials.
  Normal ChromeOS services and network activity still apply after boot.
- **Boot and trust trade-offs:** The generated GRUB entry sets
  `loadpin.enabled=0` and `loadpin.enforce=0` to support this loop-image boot
  design. The startup script also remounts `/usr/local` with `suid,dev,exec`
  for compatibility with the developer directory; this intentionally permits
  executable files, setuid programs, and device nodes there. Secure Boot must
  be disabled to boot this setup. These choices weaken protections compared
  with a standard ChromeOS installation. Anyone with root access to the Debian
  host, or physical access to an unencrypted disk, may be able to read or
  modify the image. Do not treat this configuration as equivalent to a
  verified, locked-down ChromeOS installation.

This review did not find code in the installer for a backdoor, credential
theft, or unauthorized access to the Debian host. That is a bounded static
code review, not a guarantee against vulnerabilities in dependencies, the
downloaded recovery image, or future changes. Review the script before running
it as root, and keep backups of any existing output files.

## License

Licensed under the GNU General Public License, version 3 or (at your option)
any later version. See [LICENSE](./LICENSE).
