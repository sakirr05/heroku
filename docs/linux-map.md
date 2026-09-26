# Linux map (Filesystem Hierarchy Standard)

One line per directory. See also: `man hier`.

| Dir | What lives there |
|---|---|
| `/` | Root of the whole filesystem; every path starts here |
| `/etc` | System-wide config files, edited by humans (e.g. `/etc/hostname`, `/etc/pacman.conf`) |
| `/var` | Variable data that grows/changes: logs, caches, databases |
| `/var/log` | Log files (nginx, pacman.log); first place to check when a disk fills up |
| `/usr/bin` | Installed programs (`ls`, `git`, `python`); on Arch `/bin` is a symlink here |
| `/home` | Personal folder for each normal user (`/home/sakirr`) |
| `/root` | Home folder of the root (admin) user; normal users get "permission denied" |
| `/tmp` | Temporary files; on Arch it lives in RAM (tmpfs) and is wiped on reboot |
| `/boot` | Kernel (`vmlinuz-linux`) + bootloader files needed to start the machine |
| `/dev` | Device files: disks (`/dev/nvme0n1`, `/dev/vda`), `/dev/null` (black hole) |
| `/proc` | Virtual, made live by the kernel: processes (`/proc/<pid>`), `/proc/meminfo`, `/proc/loadavg` |
| `/sys` | Virtual: kernel's view of hardware and drivers |

## Key ideas
- `/etc` = recipe book (config, rarely changes); `/var` = dirty-dish pile (keeps growing).
- `/proc` and `/sys` are not on disk; reading them asks the kernel for live data.
- Linux has no recycle bin: `rm` is permanent.
