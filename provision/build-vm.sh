#!/usr/bin/env bash
#
# build-vm.sh - create a lab VM and install Arch Linux into it, unattended.
#
# This is the scripted form of a by-hand Arch install. Instead of booting the
# install ISO and typing at a console, we attach the VM's qcow2 disk to the
# host as a block device (qemu-nbd), partition it, pacstrap into it, configure
# it with arch-chroot, then boot the finished disk with virt-install --import.
#
# Same commands as the manual install - sfdisk, mkfs, pacstrap, genfstab,
# arch-chroot, bootctl - just driven by a script so the lab is reproducible.
#
# Usage: sudo ./provision/build-vm.sh NAME [--role platform|backup] [--force]
#
set -euo pipefail

# ---------------------------------------------------------------- parameters

VM_NAME="${1:-}"
ROLE="platform"
FORCE=0

shift || true
while [ $# -gt 0 ]; do
    case "$1" in
        --role)  ROLE="${2:?--role needs a value}"; shift 2 ;;
        --force) FORCE=1; shift ;;
        *)       echo "unknown option: $1" >&2; exit 2 ;;
    esac
done

: "${VM_NAME:?usage: sudo $0 NAME [--role platform|backup] [--force]}"

IMAGE_DIR="${IMAGE_DIR:-/home/vms}"
ROOT_DISK="$IMAGE_DIR/${VM_NAME}.qcow2"
SRV_DISK="$IMAGE_DIR/${VM_NAME}-srv.qcow2"
ROOT_SIZE="${ROOT_SIZE:-9G}"
SRV_SIZE="${SRV_SIZE:-2G}"
RAM_MB="${RAM_MB:-3072}"
VCPUS="${VCPUS:-4}"

ADMIN_USER="${ADMIN_USER:-naman}"
TIMEZONE="${TIMEZONE:-Asia/Kolkata}"
HOST_USER="${HOST_USER:-sakirr}"
PUBKEY_FILE="${PUBKEY_FILE:-/home/$HOST_USER/.ssh/heroky_lab_ed25519.pub}"
SECRET_DIR="${SECRET_DIR:-/home/$HOST_USER/.heroky-lab-secrets}"

# A backup server needs far less than the platform server.
PKGS_BASE=(base linux linux-firmware intel-ucode openssh sudo vim inetutils)
PKGS_PLATFORM=(git python python-pip nodejs npm nginx lsof bind cronie zstd rsync)
PKGS_BACKUP=(zstd rsync)

case "$ROLE" in
    platform) PACKAGES=("${PKGS_BASE[@]}" "${PKGS_PLATFORM[@]}") ;;
    backup)   PACKAGES=("${PKGS_BASE[@]}" "${PKGS_BACKUP[@]}") ;;
    *) echo "role must be 'platform' or 'backup'" >&2; exit 2 ;;
esac

# ------------------------------------------------------------------ helpers

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m warn\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m!!!\033[0m %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "must run as root (use sudo)"
[ -f "$PUBKEY_FILE" ] || die "ssh public key not found: $PUBKEY_FILE"

MNT=""
NBD_ROOT=""
NBD_SRV=""

cleanup() {
    set +e
    sync
    if [ -n "$MNT" ] && mountpoint -q "$MNT"; then
        umount -R "$MNT" 2>/dev/null || { sleep 2; umount -R "$MNT" 2>/dev/null; } \
            || umount -Rl "$MNT" 2>/dev/null
    fi
    [ -n "$MNT" ] && rmdir "$MNT" 2>/dev/null
    [ -n "$NBD_ROOT" ] && qemu-nbd --disconnect "$NBD_ROOT" >/dev/null 2>&1
    [ -n "$NBD_SRV" ] && qemu-nbd --disconnect "$NBD_SRV" >/dev/null 2>&1
    set -e
}
trap cleanup EXIT

# Find an nbd device that nothing is using. /sys/block/nbdN/pid exists only
# while a device is connected, which makes it a reliable free/busy test.
pick_nbd() {
    local i
    for i in $(seq 0 15); do
        if [ -b "/dev/nbd$i" ] && [ ! -e "/sys/block/nbd$i/pid" ]; then
            echo "/dev/nbd$i"
            return 0
        fi
    done
    die "no free /dev/nbd* device (is the nbd module loaded?)"
}

# Partition device nodes appear asynchronously; wait for them.
wait_for_part() {
    local part="$1" i
    for i in $(seq 1 50); do
        [ -b "$part" ] && return 0
        sleep 0.2
    done
    die "partition $part never appeared"
}

# -------------------------------------------------------------- preparation

log "preparing to build VM '$VM_NAME' (role: $ROLE)"

modprobe nbd max_part=8 2>/dev/null || true
[ -b /dev/nbd0 ] || die "nbd module not available"

if virsh dominfo "$VM_NAME" >/dev/null 2>&1; then
    if [ "$FORCE" -eq 1 ]; then
        log "removing existing domain $VM_NAME"
        virsh destroy "$VM_NAME" >/dev/null 2>&1 || true
        virsh undefine "$VM_NAME" --nvram --remove-all-storage >/dev/null 2>&1 \
            || virsh undefine "$VM_NAME" --nvram >/dev/null 2>&1 || true
    else
        die "domain $VM_NAME already exists (use --force to rebuild)"
    fi
fi

mkdir -p "$IMAGE_DIR"
rm -f "$ROOT_DISK" "$SRV_DISK"

log "creating disks: root $ROOT_SIZE, srv $SRV_SIZE"
qemu-img create -f qcow2 "$ROOT_DISK" "$ROOT_SIZE" >/dev/null
qemu-img create -f qcow2 "$SRV_DISK" "$SRV_SIZE" >/dev/null

NBD_ROOT="$(pick_nbd)"
qemu-nbd --connect="$NBD_ROOT" "$ROOT_DISK"
NBD_SRV="$(pick_nbd)"
qemu-nbd --connect="$NBD_SRV" "$SRV_DISK"
log "attached $ROOT_DISK -> $NBD_ROOT, $SRV_DISK -> $NBD_SRV"

# ------------------------------------------------------------- partitioning

# GPT with a 512M EFI System Partition and the rest as the Linux root.
log "partitioning $NBD_ROOT"
sfdisk --quiet --wipe always "$NBD_ROOT" <<'PARTS'
label: gpt
size=512M, type=uefi, name="ESP"
type=linux, name="root"
PARTS

log "partitioning $NBD_SRV"
sfdisk --quiet --wipe always "$NBD_SRV" <<'PARTS'
label: gpt
type=linux, name="srv"
PARTS

udevadm settle || true
wait_for_part "${NBD_ROOT}p1"
wait_for_part "${NBD_ROOT}p2"
wait_for_part "${NBD_SRV}p1"

log "making filesystems"
mkfs.fat -F32 -n ESP "${NBD_ROOT}p1" >/dev/null
mkfs.ext4 -q -F -L "${VM_NAME}root" "${NBD_ROOT}p2"
mkfs.ext4 -q -F -L srv "${NBD_SRV}p1"

ROOT_UUID="$(blkid -s UUID -o value "${NBD_ROOT}p2")"
SRV_UUID="$(blkid -s UUID -o value "${NBD_SRV}p1")"
[ -n "$ROOT_UUID" ] || die "could not read root UUID"

# ------------------------------------------------------------------ install

MNT="$(mktemp -d /tmp/heroky-build-XXXXXX)"
mount "${NBD_ROOT}p2" "$MNT"
mkdir -p "$MNT/boot"
mount "${NBD_ROOT}p1" "$MNT/boot"
mkdir -p "$MNT/srv"

log "pacstrap: ${PACKAGES[*]}"
# -K initialises a fresh pacman keyring inside the new root.
pacstrap -K "$MNT" "${PACKAGES[@]}"

log "generating fstab"
genfstab -U "$MNT" >> "$MNT/etc/fstab"
printf 'UUID=%s\t/srv\text4\tdefaults\t0 2\n' "$SRV_UUID" >> "$MNT/etc/fstab"

# --------------------------------------------------------------- configure

randpw() { head -c 64 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | cut -c1-20; }
ROOT_PW="$(randpw)"
ADMIN_PW="$(randpw)"

# Values go in a file rather than being interpolated into the script, so no
# password or key ever needs shell quoting.
cat > "$MNT/root/configure.env" <<ENVEOF
VM_NAME=$VM_NAME
ADMIN_USER=$ADMIN_USER
TIMEZONE=$TIMEZONE
ROOT_UUID=$ROOT_UUID
ROOT_PW=$ROOT_PW
ADMIN_PW=$ADMIN_PW
ENVEOF
chmod 600 "$MNT/root/configure.env"
install -m 600 "$PUBKEY_FILE" "$MNT/root/authorized_key.pub"

cat > "$MNT/root/configure.sh" <<'CONFEOF'
#!/usr/bin/env bash
set -euo pipefail
# shellcheck disable=SC1091
. /root/configure.env

# --- time, locale, hostname ------------------------------------------------
ln -sf "/usr/share/zoneinfo/$TIMEZONE" /etc/localtime
hwclock --systohc 2>/dev/null || true

sed -i 's/^#en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen
locale-gen
echo 'LANG=en_US.UTF-8' > /etc/locale.conf

echo "$VM_NAME" > /etc/hostname
cat > /etc/hosts <<HOSTS
127.0.0.1	localhost
::1		localhost
127.0.1.1	$VM_NAME.lab	$VM_NAME
HOSTS

# --- initramfs -------------------------------------------------------------
mkinitcpio -P

# --- accounts --------------------------------------------------------------
echo "root:$ROOT_PW" | chpasswd

if ! id "$ADMIN_USER" >/dev/null 2>&1; then
    useradd -m -G wheel -s /bin/bash "$ADMIN_USER"
fi
echo "$ADMIN_USER:$ADMIN_PW" | chpasswd

install -d -m 700 -o "$ADMIN_USER" -g "$ADMIN_USER" "/home/$ADMIN_USER/.ssh"
install -m 600 -o "$ADMIN_USER" -g "$ADMIN_USER" \
    /root/authorized_key.pub "/home/$ADMIN_USER/.ssh/authorized_keys"

# Lab-only: the admin user sudoes without a password so the host can drive
# this VM non-interactively. A production host would require the password.
echo '%wheel ALL=(ALL:ALL) NOPASSWD: ALL' > /etc/sudoers.d/10-wheel
chmod 440 /etc/sudoers.d/10-wheel
visudo -c -q

# --- ssh hardening (roadmap day 10) ---------------------------------------
mkdir -p /etc/ssh/sshd_config.d
cat > /etc/ssh/sshd_config.d/10-heroky.conf <<SSHD
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
SSHD

# --- networking ------------------------------------------------------------
cat > /etc/systemd/network/20-wired.network <<NET
[Match]
Name=en*

[Network]
DHCP=yes
NET

systemctl enable sshd systemd-networkd systemd-resolved >/dev/null
systemctl enable serial-getty@ttyS0.service >/dev/null

# --- bootloader: systemd-boot ---------------------------------------------
# --no-variables because we are in a chroot on the host; we must not touch
# the host's EFI boot variables. The VM's firmware finds the default loader
# path on the ESP by itself.
bootctl install --esp-path=/boot --no-variables

cat > /boot/loader/loader.conf <<LOADER
default arch.conf
timeout 1
console-mode max
editor no
LOADER

UCODE=""
[ -f /boot/intel-ucode.img ] && UCODE="initrd /intel-ucode.img"

cat > /boot/loader/entries/arch.conf <<ENTRY
title   Arch Linux ($VM_NAME)
linux   /vmlinuz-linux
$UCODE
initrd  /initramfs-linux.img
options root=UUID=$ROOT_UUID rw console=tty0 console=ttyS0,115200
ENTRY

rm -f /root/configure.env /root/authorized_key.pub
CONFEOF

chmod +x "$MNT/root/configure.sh"

log "configuring the new system with arch-chroot"
arch-chroot "$MNT" /root/configure.sh
rm -f "$MNT/root/configure.sh"

# Point resolv.conf at systemd-resolved's stub. Done here rather than in the
# chroot because arch-chroot bind-mounts the host's resolv.conf over it.
rm -f "$MNT/etc/resolv.conf"
ln -s /run/systemd/resolve/stub-resolv.conf "$MNT/etc/resolv.conf"

# ------------------------------------------------------------------- secrets

install -d -m 700 -o "$HOST_USER" -g "$HOST_USER" "$SECRET_DIR"
cat > "$SECRET_DIR/${VM_NAME}.creds" <<CREDS
# generated by build-vm.sh - never commit this file
vm=$VM_NAME
root_password=$ROOT_PW
${ADMIN_USER}_password=$ADMIN_PW
root_uuid=$ROOT_UUID
srv_uuid=$SRV_UUID
CREDS
chmod 600 "$SECRET_DIR/${VM_NAME}.creds"
chown "$HOST_USER:$HOST_USER" "$SECRET_DIR/${VM_NAME}.creds"

log "unmounting"
umount -R "$MNT"
rmdir "$MNT"
MNT=""
# `|| true`: qemu-nbd --disconnect returns non-zero when the kernel has
# already torn the device down, and under `set -e` that aborted the script
# here - after a perfectly good install, and before the domain was defined.
# The symptom looked like virt-install failing, because the trap cleaned up
# silently and the next log line never printed.
qemu-nbd --disconnect "$NBD_ROOT" >/dev/null 2>&1 || true
qemu-nbd --disconnect "$NBD_SRV" >/dev/null 2>&1 || true
NBD_ROOT=""
NBD_SRV=""

# --------------------------------------------------------------- define VM

log "defining and starting the domain"
virt-install --version >/dev/null 2>&1 || die "virt-install missing"

# qemu-nbd --disconnect returns before the kernel has finished releasing the
# image, and libvirt then refuses to open a file it sees as still in use.
# Settle, then retry once: this failed on the first run of both VMs and
# succeeded immediately when re-run by hand.
sync
sleep 3

define_domain() {
    virt-install \
    --name "$VM_NAME" \
    --memory "$RAM_MB" \
    --vcpus "$VCPUS" \
    --cpu host-passthrough \
    --osinfo archlinux \
    --boot uefi \
    --disk "path=$ROOT_DISK,format=qcow2,bus=virtio" \
    --disk "path=$SRV_DISK,format=qcow2,bus=virtio" \
    --network network=default,model=virtio \
    --graphics none \
    --console pty,target_type=serial \
    --import \
    --noautoconsole
}

if ! define_domain; then
    warn "virt-install failed; settling and retrying once"
    sleep 5
    define_domain || die "virt-install failed twice"
fi

# Survive a reboot of the HOST. Without this the lab silently stays down
# after the laptop restarts, which looks exactly like a platform failure
# and is not one.
virsh autostart "$VM_NAME" >/dev/null 2>&1 || warn "could not set autostart"

log "$VM_NAME defined. Waiting for it to pick up a DHCP lease..."
IP=""
for _ in $(seq 1 60); do
    IP="$(virsh -q domifaddr "$VM_NAME" --source lease 2>/dev/null \
          | awk 'NR==1 {sub(/\/.*/,"",$4); print $4}')"
    [ -n "$IP" ] && break
    sleep 2
done

if [ -n "$IP" ]; then
    log "$VM_NAME is at $IP"
    echo "$IP" > "$SECRET_DIR/${VM_NAME}.ip"
    chown "$HOST_USER:$HOST_USER" "$SECRET_DIR/${VM_NAME}.ip"
else
    warn "no lease seen yet; check 'virsh console $VM_NAME'"
fi

log "done. Next: add an ssh alias and run provision/${VM_NAME}.sh"
