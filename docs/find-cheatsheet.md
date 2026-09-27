# find / grep cheatsheet

10 real searches I ran on my Arch laptop (Day 3).

## find: search by NAME, type, size, age

| # | Command | What I learned |
|---|---|---|
| 1 | `find . -name ".gitkeep"` | Found all 7 placeholders in the repo. Quote the pattern. |
| 2 | `find . -type d -not -path "./.git*"` | Lists folders only (`-type d`). `.claude` still showed: a filter only excludes exactly what it matches. |
| 3 | `find /etc -name "*.conf" 2>/dev/null \| head -n 10` | Config files (sudo.conf, resolv.conf, sshd_config.d/...). `2>/dev/null` hides "Permission denied". |
| 4 | `find /var/log -type f -size +1M 2>/dev/null` | Biggest logs are systemd journal files in `/var/log/journal/` (`.journal~` = archived). |
| 5 | `find ~ -type f -mtime -1 2>/dev/null \| wc -l` | 6675 files changed in the last day (mostly caches). Searching all of `~` is slow; Ctrl+C stops it. |

## grep: search INSIDE files

| # | Command | What I learned |
|---|---|---|
| 6 | `grep -n "heroky" README.md CLAUDE.md` | `-n` shows file:line. Several files at once is fine. |
| 7 | `grep -i "color" /etc/pacman.conf` | `-i` ignores case. Result `#Color` = commented out (disabled). |
| 8 | `grep "sh$" /etc/passwd` | `$` = end of line. Users with a shell: root, sakirr (zsh), postgres. |
| 9 | `grep -c "Done when" CLAUDE.md` | `-c` counts matching LINES: 51 (50 days + 1 in the intro). |

## Pipes + redirection

| # | Command | What I learned |
|---|---|---|
| 10 | `find /etc -name "*.conf" 2>/dev/null > /tmp/confs.txt`<br>`wc -l /tmp/confs.txt`<br>`tail -n 3 /tmp/confs.txt` | 127 .conf files saved to a file. `>` overwrites, `>>` appends. The prompt showed `1 err`: find still exits non-zero on hidden permission errors. |

## Rules to remember
- `find` = file **names/attributes**; `grep` = file **contents**.
- Streams: 0 stdin, 1 stdout, 2 stderr. `|` only carries stdout.
- `>` wipes the file first. Use `>>` to add to a log.
- `2>/dev/null` throws errors away (the black hole from Day 2).
- Always quote wildcards in `find -name "*.conf"`.
