# heroky: Learning Log

## Day 1: 2026-09-26: Project home
Progress: 2%
New commands: pwd, mkdir -p, touch, ls -la, cat
Bonus commands: git commit --amend, git branch -m, git config --global init.defaultBranch
Already known: cd, nano, git init/add/status/commit/log/config
Concepts: paths (absolute vs relative), dotfiles, git repo & commit, .gitignore, git ignores empty dirs (.gitkeep)
What broke and how I fixed it: stray chars in docs/ dirname -> mv docs* docs; pasted notes into files -> cleaned with nano Ctrl+K; branch was master -> git branch -m master main. Final README fix + this log entry done by Claude (rule exception).
Status: complete

## Day 2: 2026-09-26: Reading the system
Progress: 4%
New commands: man, less, head -n, tail -n, file
Bonus commands: cd -, cd (no args = go home), ~ (home shortcut)
Concepts: FHS, /etc vs /var, virtual filesystems (/proc, /sys), device files (/dev), man pages, absolute vs relative paths (practised)
What broke and how I fixed it: got lost at / (cd sakirr, cd os failed: relative paths resolve from current dir) -> pwd + ls to diagnose, cd ~/os/heroku to return; cd /root -> permission denied (root user's home). Quiz 9.5/10: /root answer still shaky, re-test in warm-up. docs/linux-map.md written by Claude (hybrid mode).
Status: complete

## Day 3: 2026-09-27: Finding things
Progress: 6%
New commands: find, grep, wc -l, | (pipe), > / >> / 2> (redirection)
Bonus commands: none
Concepts: stdin/stdout/stderr (0/1/2), pipes, redirection, /dev/null, quoting wildcards, grep anchors ($), non-zero exit on hidden errors
What broke and how I fixed it: find ~ was slow -> Ctrl+C and reran; -not -path "./.git*" still showed .claude (filters match exactly what you write). docs/find-cheatsheet.md written by Claude from my real output (hybrid mode). Warm-up + concept questions (>, >>, 2>/dev/null, find vs grep, /root) carried to Day 4 warm-up.
Status: complete

## Day 4: 2026-09-29: First script, PATH and .zshrc
Progress: 8%
New commands: chmod +x, which, export, alias, source
Bonus commands: echo, cp, $path (zsh array form of PATH)
Concepts: script + shebang, executable bit, environment variables ($USER $HOME $HOSTNAME $0), PATH lookup, ./ = current dir, ~/.zshrc, aliases, exit codes 126 (not executable) / 127 (command not found)
What broke and how I fixed it: ./bin/hello -> permission denied (126) -> chmod +x; hello from /tmp -> command not found (127) -> PATH in ~/.zshrc + source; stray ' opened a quote> prompt -> Ctrl+C. Also wrote my own /tmp/myscript.sh (shebang must be line 1). bin/hello written by Claude (hybrid mode). Warm-ups deferred to Day 11.
Status: complete
