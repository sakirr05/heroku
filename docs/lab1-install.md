# Installing Arch into lab1, unattended

`provision/build-vm.sh` creates the VM and installs Arch into it with no
console interaction. It is the by-hand install, scripted — the same
`sfdisk`, `mkfs`, `pacstrap`, `genfstab`, `arch-chroot` and `bootctl` you
would type at the ISO prompt.

The trick is that **the install never happens inside the VM**. The disk
image is attached to the host as a block device, installed into there, and
only then booted. No serial console, no `archinstall`, no cloud image.

```
qemu-img create    →  qemu-nbd --connect  →  /dev/nbd0
                                              │
sfdisk, mkfs, mount, pacstrap, arch-chroot ───┤
                                              │
qemu-nbd --disconnect  →  virt-install --import  →  a booting VM
```

## Step by step

### 1. The disks

```bash
qemu-img create -f qcow2 /home/vms/lab1.qcow2 9G
qemu-img create -f qcow2 /home/vms/lab1-srv.qcow2 2G
```

qcow2 rather than raw, because `virsh snapshot-create-as` needs it. qcow2 is
**sparse**: the file starts tiny and grows as blocks are written. That is
convenient and it is also how I later filled the host disk — see incident 13.

A second disk because `/srv` holds every app and all the backups. On its own
filesystem, an app that fills it cannot take the root filesystem with it.

### 2. Attach the image to the host

```bash
modprobe nbd max_part=8
qemu-nbd --connect=/dev/nbd0 /home/vms/lab1.qcow2
```

`qemu-nbd` exposes a disk image as a network block device, so the host sees
`/dev/nbd0` with partitions at `/dev/nbd0p1`. `max_part=8` is what makes the
partition nodes appear at all.

The script picks a free device by testing for `/sys/block/nbdN/pid`, which
exists only while a device is connected.

### 3. Partition

```bash
sfdisk --wipe always /dev/nbd0 <<'PARTS'
label: gpt
size=512M, type=uefi, name="ESP"
type=linux, name="root"
PARTS
```

GPT, because UEFI. A 512 MB EFI System Partition holds the bootloader, the
kernel and the initramfs; the rest is root.

`type=uefi` is sfdisk's alias for the EFI System Partition GUID. Getting the
type wrong leaves a partition the firmware will not look at.

### 4. Filesystems

```bash
mkfs.fat -F32 -n ESP /dev/nbd0p1
mkfs.ext4 -L lab1root /dev/nbd0p2
```

FAT32 on the ESP is not a preference — UEFI firmware can only read FAT.

### 5. Install the base system

```bash
mount /dev/nbd0p2 /mnt
mkdir -p /mnt/boot && mount /dev/nbd0p1 /mnt/boot

pacstrap -K /mnt base linux linux-firmware intel-ucode openssh sudo vim \
    git python python-pip nodejs npm nginx lsof bind cronie zstd rsync
```

`pacstrap` installs packages into a directory rather than into `/`. `-K`
initialises a fresh pacman keyring inside the new root, so the guest can
verify package signatures on its own later.

Mounting the ESP at `/mnt/boot` **before** pacstrap matters: the kernel and
the initramfs are written there during installation, and systemd-boot can
only load what is on the ESP.

### 6. fstab

```bash
genfstab -U /mnt >> /mnt/etc/fstab
printf 'UUID=%s\t/srv\text4\tdefaults\t0 2\n' "$SRV_UUID" >> /mnt/etc/fstab
```

`-U` writes UUIDs instead of device names. `/dev/vdb1` is assigned in
discovery order and can change between boots; a UUID is a property of the
filesystem. Incident 11 is what happens when `/srv` quietly stops mounting.

### 7. Configure, inside the chroot

```bash
arch-chroot /mnt /root/configure.sh
```

`arch-chroot` is `chroot` plus the bind mounts a real system needs —
`/proc`, `/sys`, `/dev`, and the host's `/etc/resolv.conf` so pacman can
resolve names. Inside it:

- timezone, locale, `/etc/hostname`, `/etc/hosts`
- `mkinitcpio -P`
- an admin user in `wheel`, with the lab public key in `authorized_keys`
- `/etc/sudoers.d/10-wheel`, validated with `visudo -c` before it counts
- sshd hardening: `PermitRootLogin no`, `PasswordAuthentication no`
- `systemd-networkd` with a DHCP `.network` unit, plus `systemd-resolved`
- `serial-getty@ttyS0` so `virsh console` works when something goes wrong

**The one thing that cannot be done inside the chroot** is the
`resolv.conf` symlink: `arch-chroot` bind-mounts the host's file over it, so
`ln -sf` fails with `Device or resource busy`. It is created from the host
after the chroot exits.

### 8. Bootloader

```bash
bootctl install --esp-path=/boot --no-variables
```

systemd-boot rather than GRUB: fewer moving parts on UEFI, and the loader
entry is a six-line text file.

`--no-variables` is essential. Normally `bootctl` writes an EFI boot variable
to NVRAM — but we are in a chroot **on the host**, and that would write to
the host's firmware. The VM's firmware finds the default loader path on the
ESP without any variable.

```
title   Arch Linux (lab1)
linux   /vmlinuz-linux
initrd  /intel-ucode.img
initrd  /initramfs-linux.img
options root=UUID=dd82e47f-... rw console=tty0 console=ttyS0,115200
```

The microcode initrd must come **first**; the kernel applies the updates
before unpacking the main initramfs.

### 9. Detach and boot

```bash
umount -R /mnt
qemu-nbd --disconnect /dev/nbd0

virt-install --name lab1 --memory 3072 --vcpus 4 --cpu host-passthrough \
    --osinfo archlinux --boot uefi \
    --disk path=/home/vms/lab1.qcow2,format=qcow2,bus=virtio \
    --disk path=/home/vms/lab1-srv.qcow2,format=qcow2,bus=virtio \
    --network network=default,model=virtio \
    --graphics none --console pty,target_type=serial \
    --import --noautoconsole
```

`--import` means "this disk is already installed, just boot it".

**A race worth knowing about:** `qemu-nbd --disconnect` returns before the
kernel has finished releasing the image, and libvirt then refuses to open a
file it still sees as in use. This failed on the first run of both VMs and
succeeded immediately when re-run by hand. The script now syncs, waits, and
retries once.

## Result

```console
$ ssh lab1 hostnamectl
 Static hostname: lab1
       Icon name: computer-vm
         Chassis: vm

$ ssh root@lab1
root@lab1: Permission denied (publickey).

$ ssh lab1 'findmnt /srv'
TARGET SOURCE    FSTYPE OPTIONS
/srv   /dev/vdb1 ext4   rw,relatime
```

Total time, from nothing to a booted, hardened, SSH-reachable Arch VM:
about four minutes, most of it package downloads.

## Two things later work depends on

**The nvram had to be converted to qcow2.** Internal snapshots of a VM with
pflash firmware are refused while the nvram is raw:

```
error: Operation not supported: internal snapshots of a VM with pflash based
firmware require QCOW2 nvram format
```

Fixed by `qemu-img convert -O qcow2` on the nvram file and updating
`<nvram format='qcow2'>` in the domain XML. Without it, every snapshot
requires shutting the VM down first.

**Snapshots are not free.** Each internal qcow2 snapshot retains the blocks
the guest has since diverged from, so they grow quietly. Three of them,
plus a second VM, is what filled the host disk in incident 13.
