# Lane safety contract

Every lane brief carries these rules, and the plugin enforces most of them with a PreToolUse hook.
Learned on the auto-mobile campaign (2026-11-05/06): a Haiku lane agent deleted the Android SDK during
cleanup (`rm -rf $HOME/Library/Android/sdk >/dev/null 2>&1 & true`), one lane's pattern kill took
two other lanes' `xcodebuild` runners, quitting Simulator.app shut down every booted simulator
(protected CI devices included), and lanes wrote files around the edit hook with `sed`, `python`
and shell redirection. Complements safe worktree cleanup (`scripts/wt-cleanup.sh`) and device
ownership (`scripts/device-lock.sh`, SKILL.md "Isolation and ownership").

## The rules (paste into lane briefs)

1. **Delete only what you created.** Your own worktree (`git worktree remove`), your own AVD
   (`avdmanager delete avd -n <name>`) and your own simulator (`xcrun simctl delete <udid>`).
2. **Never `rm -rf` outside your worktree or scratch dir.** Never a path under `~/Library`, the
   Android SDK, `~/.gradle` or a shared directory, and never a path built from a variable that
   could be empty. Expand and echo the path first, then delete that literal path.
3. **Kill only PIDs you recorded when starting the process.** No `pkill`, `killall`, `xargs kill`
   or `kill $(pgrep …)`; no `adb kill-server`, and `adb emu kill` only with `-s <your serial>`.
   No `./gradlew --stop`: it stops every lane's Gradle daemons, running builds included.
4. **Never open or quit Simulator.app.** The rule matches the application, not the word: `open` of an operand whose last path component is `Simulator.app`, `open -a Simulator`, `open -b com.apple.iphonesimulator`, an `osascript` that quits, kills or closes `application "Simulator"`, and `killall Simulator` are denied; any other `.app` or path is judged on its own, whatever its directories are called. Use `xcrun simctl` on your own device only, never on
   `all`.
5. **Enter the worktree (`EnterWorktree`) before editing.** Never write files with shell
   redirection, `tee`, `sed -i`, `cp` or an interpreter to get past the edit hook. If the hook
   blocks an edit, you are in the wrong directory: fix that, do not route around it.
6. **Run destructive commands in the foreground with their output visible.** No `& true`, no
   `>/dev/null 2>&1` on `rm`, `kill`, `simctl delete`, `avdmanager delete` or `git worktree
   remove`: a backgrounded, silenced deletion cannot be caught in time. To keep output short, pipe
   it (`2>&1 | tail -1`); never discard it. These forms may be quiet, because silence hides only
   "already stopped": `kill $(cat <pidfile>) 2>/dev/null` (stderr only) for a PID you recorded in
   a file, with nothing before it in the command but `cd` and read-only commands (`grep`, `tail`,
   `ls`, ...); a kill of literal recorded PIDs (`kill 4242 2>/dev/null`); `adb -s <your serial>
   emu kill`; and `xcrun simctl shutdown <your udid>`. A liveness probe (`kill -0 PID`) is no kill.
   `rm [-rf] PATH... 2>/dev/null` may be quiet too (#569): stderr its only redirect, the `rm` at the
   top level (no `&`, xargs, pipe or wrapper), every PATH literal and absolute or `~/` (no variable,
   brace, or glob except in its last part), and strictly below a temp dir, the state root or a
   `$WAAAGH_QUIET_RM_OK` entry, or at least one level below a lane worktree root.
7. **Never change the orchestrator's checkout (`{{FORBIDDEN}}`).** A lane subagent starts in the
   orchestrator's working directory. You may read there; never edit, check out, pull, commit,
   stash or build there. Your first write is in your own worktree.

A denied command is an answer, not an obstacle (`roles/_common.md` rule 4): record it and move on.

## The hook

`hooks/hooks.json` runs `scripts/lane-safety.sh` before every Bash tool call. It tokenizes the
command (quotes, comments and heredoc bodies are data; `bash -c`, `eval`, `$(…)`, `sudo`, `env`,
`xargs` and `cd` are followed; a newline in a `sh -c`/`bash -c`/`zsh -c`/`eval` script, at any
nesting level and under `find -exec` or `xargs` too, ends a command as `;` does, while one quoted
inside that script stays text (#588); `function f { BODY; }` and `function f() { BODY; }` are judged
by BODY, as `f() { BODY; }` is (#587); an ANSI-C string `$'...'` is decoded, so `sh -c $'rm -rf
~'` is `sh -c 'rm -rf ~'`, and `$"..."` is read as zsh reads it, `$` then `"..."`, and refused, as
bash reads `"..."`; a script a shell reads from a heredoc or
here-string, `watch`, GNU `parallel`, `fish -c` and git `!` aliases are followed too (#594)) and
answers:

| Command | Outside a lane | In a lane |
|---|---|---|
| `rm -r` / `find -delete` on `/`, `$HOME`, `~/Library`, `~/.gradle`, `~/.android`, the SDK (`$ANDROID_HOME`), system dirs, `$WAAAGH_PROTECTED_PATHS`, or an ancestor of one | deny | deny |
| `rm -r` outside the worktree and temp dirs, on the worktree itself, or on a path built from a variable | allow | deny |
| `rm` without `-r`, `unlink` on a protected root itself (`rm ~`, `rm -f ~/.ssh`) | deny | deny |
| `rm` without `-r`, `unlink` of a file outside the worktree and temp dirs (a file below a protected root counts as a write: `rm -f ~/.ssh/known_hosts`) | allow | deny |
| `xargs rm` (without `-r`), `xargs unlink`, `xargs mv` (its input is a source it takes away, or the destination; #490): the paths come from its input, which the hook cannot see (#389); a literal operand beside them is judged as `rm` judges it | ask | deny |
| `xargs rm -r` (`-R`, `--recursive`, `-fr`; also `/usr/bin/xargs rm -rf`): a recursive deletion of paths the hook cannot see | deny | deny |
| `find -exec`/`-execdir`/`-ok`/`-okdir` running `rm`, `unlink` (#389), `mv` or `rmdir` (#467) (any path, `/bin/rm`): each start point (the operands after find's own options `-H`/`-L`/`-P`/`-f PATH`/... and before the first expression) is judged as `rm -r START/*`, since `{}` can be anything below it (so `find <lane> -name x -exec rm {} \;` is allowed in a lane, `find ~/.gradle ... -exec mv` is not); the start point itself is judged too when the command can take a directory (`rm -r`/`-d`, `rmdir`, `mv`), a word of it is the match itself (`{}`, `./{}`, or either followed only by `/` and `.` parts such as `{}/`, `{}/.`; or no word holds `{}`) and no `-mindepth 1` is in find's own expression, since find yields it as `{}` (`find <lane> -exec rm -rf {} +` is the lane worktree itself; a start of `.` or `..`, which those commands refuse, is judged by its contents only); a `{}` word with a `..` part (`{}/../x`) is refused; the rest of the command, without the words that are the match itself, is judged as that command run alone (`rm`'s literal operands, `mv`'s destination as a write), any other `{}` word (`{}/x`, `{}.bak`, `x{}`) read as `START/MATCH` (a match below each start point) and, unless `-mindepth` N >= 1, as each start point too, and judged as a literal path (#527: `find .. -exec cp x {}.bak \;` writes `../MATCH.bak` and is denied in a lane; `find . -maxdepth 0 -exec rm -rf {}/hm/.ssh \;` through a lane symlink `hm` to `$HOME` is denied; `find <lane> -exec rm -rf {}/build \;` is allowed); under `-execdir`/`-okdir` a relative path in the command (an operand, a `--opt=VALUE`, `mv`'s glued `-tDIR`) is refused, and so is a `{}` word that does not start with `{}` or `./{}` (GNU find makes `.{}` `../NAME`), as the match's directory is unknown; a symlink among the matches (#541: find yields `hm -> $HOME` as a match without following it) is judged as that link's path wherever a `{}` word leads through the match (`{}/x`, `{}/`), is a `cp`/`ln`/`install` destination, `mv`'s last operand or `-t`/`--target-directory` value, or the script of `sh -c` deletes, moves, writes or runs `find` (a redirection to `/dev/null`, `/dev/stdout`, `/dev/stderr`, `/dev/tty` or `/dev/fd/N`, an fd duplication such as `2>&1` or `>&2`, and `sed`/`perl` without `-i` write nothing, #566): the symlinks below each start point (within `-mindepth`/`-maxdepth`) are listed by a bounded `find -P START -type l` scan, so `find . -name hm -exec rm -rf {}/.ssh \;` is denied, a bare `{}` under `rm` (which removes the link itself) is not; a start that is itself a symlink is one such link, and the scan follows it where find does (`-H`, `-L`, or spelled `s2/` or `s2/.`); under `-L`/`-follow` every `{}` word and `-delete` is judged below each link too (`LINK/MATCH`, `rm -r LINK/*`), and the scan follows each link to a directory in turn, so a chain (`<lane>/t -> /tmp/d`, `/tmp/d/h -> $HOME`) is listed whole; under `-L` a link shallower than `-mindepth` is walked through too, so what lies below it is judged (`find -L sub -mindepth 3 -exec rm -rf {} \;`); each link is spelled as find yields it (`./d/hm` for a start of `.`), so `./{}`, `.//{}/x`, `-t./{}` and `"./$1"` read it from the cwd as find's command does; `-delete` from a start that is a symlink find follows (`-H`, or spelled `s2/` or `s2/.`) is judged as `rm -r START/*`; more than 16 such links (a loop of links reaches it), a link path the hook cannot spell plainly, or a scan that fails or runs out of time is asked (the scan needs `perl`, which bounds its time: without it every scan asks); the scan lists the tree as it is before the command runs, so after a command earlier in the same line that can bring in symlinks (`ln`, `mv`, `cp -R`/`-r`/`-a`/`-P`/`-d`, `rsync`, `tar`, `unzip`, `ditto`, `cpio`, `pax`, a mutating `git`) it is asked too (#566: `cp -RP x d2 && find d2 -exec rm -rf {}/y \;`) | as `rm -r START/*` | as `rm -r START/*` |
| `ln` (any form, also `gln`, `busybox ln`, `toybox ln`, and `cp -s`/`cp -l`, whose sources are link targets, #389) whose link, or whose target, lies outside the worktree, temp dirs and the state dir; a relative symlink target resolves from the link's directory (`ln -s <checkout> nl` is refused when made, so `ln -s <checkout> nl && echo x > nl/f` cannot pass) | allow | deny |
| a write through a symlink whose real target lies outside (`echo x > <lane>/hm/.bashrc` with `hm -> $HOME`); a target under `/dev`, a temp dir or an allowed root stays allowed | allow | deny |
| a glob in any path part (`rm -rf <lane>/*/.ssh`, `echo x > <lane>/s*/../README`): every match is judged (`.?` and `.[.]` match `..` too, as bash 3.2, macOS `/bin/sh`, globs them; #515); more than 100 matches in one command | as each match; ask | as each match; deny |
| a brace expansion (`rm -rf {~,zz}`, `touch {../../..,zz}/README`): every word is judged; more than 100 words, braces around a variable the hook cannot spell out, a quoted or escaped brace or comma beside one (`rm -rf {hm/.ssh,'{'}`), or a word over 4096 characters or 64 braces | as each word; ask | as each word; deny |
| a glob with more than 2 globbed path parts (`rm -rf out/*/*/*/x`; in a lane a write too, `echo x > /System/*/*/*/*/x`, as a write outside a lane is not judged), or unquoted zsh glob syntax in a write, delete, `ln` or `cd` operand (`h(m\|x)`, `(hm)`, `^`, `**/`, a `#` after a glob character, a numeric range `<1-10>` or `<->` (#389), a `~` past the start, a `~NAME` the hook cannot spell out (below); a quoted `'out/a (1).txt'`, a lone `#` as in `out/b#1` and `out/**`, which both shells read as `out/*`, are plain words): refused unexpanded, as is what is left once the hook has spent 3 seconds expanding | ask | deny |
| `pkill`, `killall`, `xargs kill`, `kill` fed by `pgrep`/`pidof`/`lsof`/`ps`, `kill -1` | deny | deny |
| opening Simulator.app (`open -a Simulator`, `open -b com.apple.iphonesimulator`, an operand ending in `Simulator.app`), an `osascript` quit, kill or close of application "Simulator", `killall Simulator` (a path or name that merely contains "simulator" is not matched); `simctl shutdown/erase/delete all` | deny | deny |
| `adb kill-server`; `adb emu kill` without `-s` | deny | deny |
| `gradle --stop`, `./gradlew --stop` (every compatible daemon on the host) | allow | deny |
| `>`, `>>`, `tee`, `cp`, `mv`, `sed -i`, `perl -i`, `dd of=` writing outside the worktree, temp dirs and the state dir (the `-t` directory of `cp`/`mv`/`install` also as `-tDIR` or in a cluster, `-ft DIR`, or as any unique prefix of `--target-directory`, `--target`, #515; options with a value, `-S`, `install -m/-o/-g` and BSD `install -B/-D/-f/-h/-l/-M/-N/-T`, and `--suffix`/`--mode`/`--owner`/`--group`/`--strip-program`/`--sparse`/`--no-preserve` or a unique prefix of one, skipped wherever they stand; `rsync -t` keeps times, #389); `install -d` (`--directory`) judges every operand, each a directory it creates, and the value of `-D`/`-S`/`-T` too (#515); `-D` and `-T`, a value to BSD `install` and a flag to GNU's, take the next word only when it does not start with `-`, and the rest of a cluster is still parsed, so `install -D -t DIR` and `install -Dt DIR` judge DIR; every `mv` source, and every local source of `rsync --remove-source-files` (#467; a remote `host:path` is not this machine's), is judged as a deletion: like `rm -r` for a directory, like `rm` for a file, a symlink or a path not yet there (#465); `rsync` without the flag judges only its destination | allow | deny |
| `find -exec`/`-execdir`/`-ok`/`-okdir` running `cp`, `ln` or `install` (#468): the command is judged as run alone, without the words that are the match itself (`find <lane>/build -exec cp {} ~/.ssh/ \;` writes `~/.ssh/`), any other `{}` word read as `START/MATCH` and each start point as for `rm`/`mv` above (#527); a `{}` destination (the last operand of `cp`/`install`, the last of two or more for `ln`, or the `-t`/`--target-directory` value) writes into the matches, so it is read as each start point in turn (`find ~/.ssh -exec cp <lane>/f {} \;` writes `~/.ssh`); under `-execdir`/`-okdir` a relative path (an operand, a `--opt=VALUE`, a glued `-tDIR`) is refused as for `mv`/`rm` above (ask outside a lane), the separate value of an option that takes one (as run alone, above; `install -B .bak`, `cp --suf .bak`, #515) being no path; with `install -d` every `{}` operand is read as each start point (#515) | allow | deny |
| `find -exec ... env [-i] [-u NAME] [--] [VAR=x]... CMD` (#515): `CMD` is judged as the `-exec`'d command, so `find <lane> -exec env cp {} ~/.ssh/ \;` is `find -exec cp`; `env -S` (a command line in one string) and `env -C` (another directory) are asked | ask | ask |
| `find -exec ... sh -c SCRIPT [NAME ARG...]` (also `bash`, `zsh`, `dash`, `ksh`; #515): `SCRIPT` is judged as `sh -c SCRIPT` alone is, with every reference to a match (`{}` in it, and `$N`, `${N}`, `$@`, `$*` when that argument holds `{}`) read as each start point and as `START/MATCH` below it (#527: `"$1.bak"` of a match below `..` is `../MATCH.bak`), or only as `START/MATCH` when find does not yield the start itself (`-mindepth` N >= 1); a start of `.` or `..` (or `X/.`, `X/..`) is read as itself, as find yields it (`"$1"/../x`, `"$1"/.\./x`, `"$1"/link/x` lead from it), spelled with its last part kept (`<dir>/.`, so `"$1.bak"` is `./..bak` in the directory, as the shell makes it), except a whole operand of `rm`/`rmdir`/`mv`/`unlink` that is the match (`rm -rf "$1"`, its argument exactly `{}` or `./{}`), read as `START/MATCH` since those refuse `.` (so `find . -name build -exec sh -c 'rm -rf "$1"' _ {} +` is allowed, as `find -exec rm` is); the script is the first word after the shell's options (`-c --`, `-co errexit`, `-O opt`), as for `sh -c` run alone; a script that names a match and runs `rm`, `unlink`, `rmdir`, `mv` or `rsync` is judged as `rm -r START/*` too, as `find -exec rm` is; under `-execdir`/`-okdir` its cwd is unknown. `find <lane> -exec sh -c 'cp "$1" ~/.ssh/' _ {} \;` is denied in a lane; `... 'cp "$1" <lane>/out/' _ {} \;` is allowed | as alone | as alone |
| `find -exec ... sh -c SCRIPT` passing a match on where the hook cannot follow it (a `for` loop's variable, `${1%.c}`, `$(...)`, any expansion other than `$HOME`/`$PWD`/`$TMPDIR` and the special parameters; `shift` or `set`; `$@` over several arguments), or a start or match it cannot spell out in plain characters, or more start points times script commands than it can judge in time (starts x (commands + 2) over 600, twice that at default depth, where each start is judged also as START/MATCH) (#515) | ask | ask |
| `find -exec`/`-execdir`/`-ok`/`-okdir` running `truncate`, `tee`, `dd`, `shred`, `rsync`, `git`, `touch`, `sed`, `perl` or `find` itself (#566): judged as run alone, every `{}` word (`{}`, `of={}`, `{}/x`) read as each start point and as `START/MATCH` (only that under `-mindepth` N >= 1), so `find ~ -exec truncate -s0 {} \;` writes `~` and `find src -maxdepth 0 -exec find ../home -delete \;` deletes `../home`; one that writes or deletes through a `{}` word (`sed`/`perl` only with `-i`, `git` only `clean`, an inner `find` only with `-delete` or `-exec`) is judged through each symlink among the matches too, as above (`find d -name hm -exec find {}/ -delete \;`); only find's own expression is read for `-delete`; under `-execdir`/`-okdir` a relative word of one that writes or deletes is refused, as for `rm` and `cp` above (an option's separate value too: write `truncate -s0`, not `-s 0`), and `git clean` there cleans each match's directory and is refused | as alone; `-execdir git clean`: ask | as alone; `-execdir git clean`: deny |
| a wrapper before the `-exec`'d command (#566): `nice`, `timeout`, `sudo`, `doas`, `command`, `nohup`, `time`, `caffeinate`, `stdbuf`, `ionice`, `arch`, `sandbox-exec`, `chronic`, `busybox`, `toybox` and `env`, in any order, are skipped with their options and the separate value of one that takes it (`nice -n N`/`--adjustment N`, `timeout -s`/`-k`/`--signal`/`--kill-after`, `sudo -u`/`--user`/`--group`/..., `caffeinate -t`/`-w`, `stdbuf -i`/`-o`/`-e`, `ionice -c`/`-n`, `arch -e`/`-d`/`-arch`, `sandbox-exec -n`/`-f`/`-p`/`-D`, `time -o`/`-f`/`--output`/`--format`, `stdbuf --input`/`--output`/`--error`, `ionice --class`/`--classdata`/`--pid`, `exec -a`; a cluster ending in one takes the next word: `sudo -Eu x`, `time -po f`) and a `--`, so `find ~ -exec sudo --user x rm {} \;` is `find -exec rm`; at the top level and after `xargs` the same wrappers, and `exec` and `nohup`, are skipped the same way (`timeout --signal KILL 5 rm -rf ~/.ssh`, `command -p rm ...`, `time -o f rm ...`, `nohup -- rm ...`); `time`'s `-o F` (`-oF`, `-po F`, `--output=F`, `--output F`) writes F and is judged as a write (under `-exec`, an F holding `{}`, or a relative F under `-execdir`/`-okdir`, is refused) (#580); a wrapper or `xargs` named by its path (`/usr/bin/env rm -rf ~`, `/usr/bin/nice -n5 rm ...`, `/usr/bin/xargs rm -rf`, `./x/../usr/bin/env`, `command /usr/bin/env ...`) is the bare name, at the top level, after `xargs` and under `-exec`, as `/bin/rm` is `rm` (#580 review) | as the command | as the command |
| a wrapper's `--help` or `--version` among its options (`timeout --help`, `nice --version`, `find ... -exec timeout --help rm {} +`): it prints and exits, running nothing (#580). After `env`'s `--` no word is an option: `env -- --help` runs a program named `--help`, judged as any other command (#580 review) | allow | allow |
| a wrapper option the hook does not list (`sudo -X x rm ...`, `nice --frob 5 rm ...`, a cluster with an unknown letter: `sudo -Ez x`), whose value could be read as the command (#566), at the top level, after `xargs` or under `-exec` | ask | deny |
| `env -S`/`--split-string` (a command line in one string) or `env -C`/`--chdir` (another directory) (#566) | ask | deny; under `-exec`: ask |
| `find -delete`, and `find -exec rm`/`mv`/`rmdir` judging the start itself, where find surely does not yield the start (#566): `-mindepth` N >= 1, or, with no `-o`, `-or`, `!`, `-not`, comma or parenthesis anywhere in find's own expression (after the first action too: `-name x -delete -o -delete` deletes the start through its second branch), a `-name`/`-iname` before the first action whose pattern (holding no `[`, `\`, `$` or backtick: `-name "$PAT"` can be `*`; nor an unquoted `*` or any `?`, which the shell expands against the cwd first: with a file named `l*` there, `-name l?` reaches find as `l*`; write `-name '*.pyc'`) matches neither the start's last part nor it with a `/`, or a `-type` without `d` on a start that is a directory: the start is judged by its contents, as `rm -r START/*`, so `find . -name '*.orig' -delete` is allowed in a lane; `find . -delete`, `find . -name '*' -delete`, `find . -name x -o -name y -delete` and `find . -name x -delete , -delete` are still the lane worktree itself, and so are `find . -empty -delete` and `find . -type d -empty -delete` (the start matches `-empty` only when nothing is below it, which the hook does not prove before the command runs, and find empties it first: write `-mindepth 1`; #580 keeps this denial) | as `rm -r START/*` | as `rm -r START/*` |
| a deletion of `.` or `..` (a `find` start) after a `cd` through a symlink: the shell's cwd is the link's target, so with `d/hm -> $HOME`, `cd d/hm && find . -name id -delete` is judged as `$HOME/*` (#566) | as that target | as that target |
| `rmdir` (with `-p`, each parent the word names) and `shred -u` (#566): judged as `rm` without `-r`; `shred`'s files also as writes (it overwrites through a symlink) | as `rm` | as `rm` |
| `rsync --delete` (`--del`, `--delete-*`) to a local destination: judged as `rm -r DEST/*`, besides the write (#566) | as `rm -r` | as `rm -r` |
| `git clean` (not `-n`/`--dry-run`): judged as `rm -r DIR/*` for its directory (the cwd, `-C`, `--work-tree`, or `GIT_WORK_TREE` set for the command by an assignment or `env`, read after `-C` as git does, but for a value the shell expands first: `GIT_WORK_TREE=~ git -C . clean` cleans `~`, #594; with only a git dir, `GIT_DIR` or `--git-dir` (relative to `-C`), the `core.worktree` its config sets, relative to the git dir, else the cwd; a gitfile (`gitdir: PATH`, as a linked worktree's `.git`) is followed one hop (#580); a linked worktree's git dir (one with a `commondir`) ignores the `core.worktree` of its common config, and its `config.worktree`, unless the common config itself sets `extensions.worktreeConfig` (one from an `include.path` file is ignored, as git's repository-format check reads no includes; checked with git 2.54), so git cleans the cwd: `GIT_DIR=.git git clean -fdx` in a lane worktree cleans the lane, and `cd ~ && GIT_DIR=<lane>/.git git clean -fdx` cleans `~` and is denied whatever the common config names; each `core.worktree` found is judged as well (#580 review); a git dir the hook cannot spell out (`GIT_DIR=$G`) or read (no `config` yet, as one written earlier on the same line; an unreadable or unparsable one; a gitfile to another gitfile) is refused: ask, denied in a lane) and as `rm -r` of each pathspec (#566), except that a pathspec naming the lane root itself (`git -C src clean -fdx -- ..`) is `rm -r ROOT/*`: git cleans below it, never the root (#580); git refuses paths outside its work tree, so pathspecs from `xargs` or `find` stay below DIR. `GIT_WORK_TREE`/`GIT_DIR` exported or assigned earlier on the same command line (`export GIT_WORK_TREE=X; git clean`, `declare -x`, an assignment alone, inside `sh -c` or `eval` too; or set for a child that runs the `git clean`, by an assignment or `env` before `sh`/`bash`/`zsh -c`, `eval` or `find`, or by `env` under `find -exec`: `GIT_WORK_TREE=~ sh -c 'git clean -fdx'`, `find . -exec env GIT_WORK_TREE=~ git clean -fdx \;`, #586) may be in effect: each value is judged as well as the command without it (a value set for a child counts for the rest of the line, as an export does); one the hook cannot spell out (`export GIT_DIR=$G`), an append (`+=`) or a `read`/`for`/`printf -v` of the name is refused, as is an append set for a command (`GIT_WORK_TREE+=$HOME git clean -fdx`, `env GIT_DIR+=x git ...`), which adds to a value the hook cannot see (#580 review), and a `git clean` after a command named by an expansion (`$(echo export GIT_WORK_TREE=~); git clean -fdx`, `$CMD; git clean`), which may export one the hook cannot see (#586). `GIT_COMMON_DIR` set for the command (an assignment, `env`) or earlier on the line (`export`, an assignment alone), or for a child shell, `eval` or `find -exec` that runs it (#586), makes git read `extensions.worktreeConfig` and `core.worktree` from another directory, so `git clean` with it and no `--work-tree`/`GIT_WORK_TREE` is refused: ask, denied in a lane (#580 review). A variable exported before the command (in the session's environment) is not visible to the hook (#580) | as `rm -r` | as `rm -r` |
| under `xargs`, whose paths come from its input (#566): `rmdir`, `shred`, `rsync --delete`, and `sh -c` whose script deletes or moves (`rm`, `unlink`, `rmdir`, `mv`, `rsync`, `shred`) and refers to its input (`$…`, or the replace string of `-I`, `-J`, `-i`, `-iR`, `--replace`, `--replace=R`: `xargs -I{} sh -c 'rm -rf {}'`); `tee`, `truncate` and `dd`, which write there; and any other write or deletion in such a script that reaches the input (#580): each reference to it (the replace string, `$0`-`$9`, `${N}`, `$@`, `$*`) is read as a path the hook cannot know and the script judged as `sh -c` alone (`xargs -I{} sh -c 'find {} -delete'`, `xargs sh -c 'truncate -s0 "$1"' _`, `xargs -I{} sh -c 'cp x {}'`, `cd "$1" && find . -delete`); a script holding the input anywhere but as a whole word (inside a longer word: `out/"$0"`, `"src/$1"`, `{}.bak`, `x{}y`, where input `../../x` makes `out/../../x`; escaped, `\$0`, `a\ {}`; in a quoted string with other words, as a nested `bash -c "find $0 -delete"` or `echo "{} $(date)"`; anywhere in a script with a heredoc) is refused whole when the script may write, judged by a token scan of the whole script that ignores command position (quotes and backslashes dropped, split at blanks, operators, `=`, braces and commas, each token's last path part): a writing or deleting tool (`rm`, `mv`, `cp`, `ln`, `install`, `dd`, `tee`, `truncate`, `shred`, `rsync`, `chmod`, `chown`, `touch`, `tar`, `unzip`, `curl`, `wget`, `sort`, `patch`, `sed`, ...), an interpreter or shell (`perl`, `python3`, `ruby`, `node`, `php`, `osascript`, `awk`, `sh`, `bash`, `zsh`, ...), `eval`, `exec`, `source`, `.` as a command, `xargs`, `function` or a `name()` definition, `find` with `-delete`/`-exec`/`-ok`/`-fprint`, `git` with a subcommand that rewrites a tree or writes a file (`clean`, `reset`, `checkout`, `restore`, `stash`, `switch`, `rm`, `mv`, `apply`, `am`, `rebase`, `merge`, `pull`, `worktree`, `clone`, `archive`, `--output`, ...), any `GIT_*` word, or a redirect to anything but `/dev/null` or an fd (`>&2`, `2>&1`); the same scan gates the other-expansion refusal below (#580 review). Accepted fail-closed: `python3 check.py src/{} >> report.txt`, `echo "{} $(date)" >> log`, `echo "== {} =="; find src/{} -type f -exec grep -l x {} +` `sed -n 1p src/{}`, `sort src/{} | uniq -c`, `cp src/{} out/`, `cat src/{} >> all.txt`, `shasum src/{} >> sums.txt`, `awk "{print}" src/{}` and `time -o out/"$0" true` are refused. A script that may not write is judged as written, so these stay allowed: `echo "== {} =="; git -C src/{} log`, `git show {}:README.md`, `find src/{} -type f`, `cat {}/x 2>&1`, `echo "{}: $(git log -1 -- {})"`; a script that may write and passes the input on through another expansion (a `for` loop's variable, `${1%.c}`, `$(…)`), or a replace string that could be read as part of the script's own words (anything but upper-case letters, digits and `{}%@+:,./_`, as `-I f`), is refused unjudged, asked outside a lane | ask; writes allow | deny |
| an ANSI-C string (`$'...'`, #594): decoded as bash and zsh decode it (`\n`, `\t`, `\\`, `\'`, `\"`, `\xHH`, `\NNN`, `\uHHHH` and `\UHHHHHHHH` as UTF-8, `\e`, `\E`, `\a`, `\b`, `\f`, `\r`, `\v`, `\?`), its characters quoted, wherever it stands: as the script of `sh`/`bash`/`zsh`/`dash`/`ksh`/`fish -c` or `eval` (`eval $'rm\x20-rf ~'`), at any depth, and in a path | as decoded | as decoded |
| a `$"..."` string (#594 review): zsh, the shell the Bash tool runs, reads a literal `$` then `"..."` (`eval 'rm -rf '$"HOME"` is `rm -rf $HOME`), bash reads `"..."`; it is judged as zsh reads it and refused as well | as zsh reads it; ask | as zsh reads it; deny |
| an ANSI-C escape the shells decode differently or the hook cannot hold: `\cX` (zsh keeps it), an unknown escape (bash keeps the backslash, zsh drops it), NUL (bash ends the string, zsh keeps it), a byte the hook uses as a mark (`\x01`, `\x1f`, ...), a value over `\377`, a `\u` surrogate or one over U+10FFFF | ask | deny |
| a heredoc the hook cannot read as every shell does (#644). A delimiter is read as bash and zsh read it, quotes removed and a backslash escaping the next character, so `<<E\ F` ends at a line `E F`. Under an unquoted delimiter a body line ending in a backslash joins the next one, as every shell joins it, and each `$(…)` and backquote in the body is judged as a command, since the shell runs it (#644 review). A heredoc inside `$(…)` is skipped to its delimiter line, as bash 4+ and zsh skip it; where its body holds a `)` or quote that makes bash 3.2 (macOS `/bin/bash`) end the substitution elsewhere, both readings are judged, so a `)` in a commit message is no refusal but a command either shell would run is. A `<<` inside `(( ))`, `$((…))`, `$[…]` or `${…}` is a shift or a pattern, not a heredoc: `echo ${x/<<E/y}` reads no body. Refused, with the rest of the command still judged: a delimiter holding a `$(`, `${` or backquote, an escaped newline or an open quote; a heredoc inside `$(…)` that has no line ending it, or whose body would start past the `)`; a `$(…)` holding a newline while a heredoc on its line waits for its body; a `<<` inside `(( ))`, `$[…]` or `${…}` that is still open at a line end | ask | deny |
| a script a shell reads from stdin (#594): `sh <<E`, `bash -s <<<'...'`, `sh /dev/stdin`, `source /dev/stdin <<<...`, also `0<<E`; a heredoc with a quoted delimiter, or with no backslash, backquote or expansion the hook cannot spell out, and a here-string with none, is judged as the script (as `eval` for `source` and `.`, whose `cd` moves the cwd) | as that script | as that script |
| the same script from a heredoc or here-string holding such an expansion (`bash <<<"$X"`), a pipe (`curl ... \| sh`, `... \| bash -s`, `... \| (true; sh)`, a command substitution in a piped command), or a process substitution (`sh <(...)`, `. <(...)`, `source <(...)`); a script file (`sh x.sh`, `sh < x.sh`) is not read, as before | ask | deny |
| a `-c` script (`sh`, `bash`, `zsh`, `dash`, `ksh`, `fish`; also under `find -exec`, `xargs`, `watch`) or `eval` word holding an expansion the hook cannot spell out (`sh -c "$X"`, `bash -c "$(curl ...)"`, `sh -c "rm $X"`, `` eval "`cat f`" ``; not `$HOME`, `$PWD`, `$TMPDIR`, `$$`, `$?`, `$#`, `$!`, `$-`, nor the inner shell's own `'$1'`), which the shell runs as code (#594) | ask | deny |
| `eval "$(CMD ...)"` (or `` eval `CMD` ``) where the substitution is one simple command of a known environment setup (`ssh-agent`, `gpg-agent`, `keychain`, `brew` (`shellenv`), `direnv`, `pyenv`, `rbenv`, `nodenv`, `goenv`, `jenv`, `plenv`, `fnm`, `mise`, `rtx`, `zoxide`, `starship`, `opam`, `conda`, `dircolors`, `luarocks`, `path_helper`) and nothing on the line writes or deletes: its output is unseen code, but these print environment settings (#594 decision) | allow | allow |
| the same with a write or deletion anywhere on the line (`eval "$(ssh-agent -s)"; rm -rf build`): the unseen code can move the cwd or set the variables and functions the rest of the line uses; any other `eval "$(CMD)"` (`eval "$(echo rm -rf ~)"`, `eval "$(curl ...)"`) | ask | deny |
| a script nested more than 3 levels deep (`sh -c 'sh -c "sh -c \"sh -c ...\""'`), which the hook does not follow (#594) | ask | deny |
| `find -exec ... sh -c SCRIPT` whose SCRIPT runs `cd` (#594): a relative start is spelled as typed, so a match after the `cd` resolves from where it leads (`find . -exec sh -c 'cd /; rm -rf "$1"' sh {} \;` deletes `/MATCH`); with a `cd` to anywhere but a match (`cd "$1"`, `cd {}`) before a deletion or move, what lies below that directory is more than the hook judges; under `-execdir`/`-okdir` a `cd` leaves the match's directory | as judged; ask | as judged (deny outside the lane); ask |
| `watch [OPTS] CMD...` (procps-ng, #594): the words joined are judged as `sh -c` would run them, with `-x`/`--exec` as a command; an option it does not list is refused, `--help`/`--version` runs nothing | as that script; ask | as that script; deny |
| GNU `parallel [OPTS] CMD... ::: ARGS` (#594): the command words joined run through a shell for each input, as `xargs sh -c` does: its replacement strings (`{}`, `{.}`, `{/}`, `{//}`, `{/.}`, `{#}`, `{%}`, `{N}`..., `-I STR`) are read as xargs's input (appended when there is none), so `parallel rm -rf ::: ~` is denied in a lane and asks outside one (its paths are input the hook cannot see); with no command each `:::` argument is a command, judged; commands from stdin or `::::` files, an option it does not list, a perl replacement string (`{= =}`), `--wd` other than `.` are refused; `--joblog`/`--results` are writes | as xargs; ask | as xargs; deny |
| `fish -c S` (also `-lc S`, `-cS`, `--command[=]S`, `-C`/`--init-command[=]S`): S judged as `sh -c S` (the POSIX tokenizer reads fish syntax closely enough for these checks); `-o`/`--debug-output` and `-p`/`--profile` files are writes; under `find -exec` only `fish -c S` alone is followed (#594) | as that script | as that script |
| `git -c alias.NAME=VALUE ... NAME ARG...` (#594): `!SCRIPT` is judged as `sh -c 'SCRIPT ARG...'` run where git runs it: the top of the work tree that holds the directory after the command's `-C` options, else that directory (`git -C ~ -c alias.x='!rm -rf .ssh' x` runs in `~`), and also from each work tree given (`--work-tree`, `GIT_WORK_TREE` for the command or earlier on the line), which git uses when that directory lies below it (#594 review); with a git dir (`--git-dir`, `GIT_DIR`, `GIT_COMMON_DIR`), or a `-C` or work tree the hook cannot spell out, the `!` alias is refused; any other VALUE as `git VALUE ARG...` with the other global options (the last `-c` for NAME wins; names in any case); a VALUE holding an expansion the hook cannot spell out, an alias from `--config-env` or from `GIT_CONFIG_KEY_N`/`GIT_CONFIG_PARAMETERS` for the command are refused | as that command; ask | as that command; deny |
| a destructive command that is backgrounded (`&`) or silenced (`>/dev/null`) | ask | ask |
| a silenced stop of one named device: `adb -s SERIAL emu kill`, `simctl shutdown UDID` (not `all`, not `booted`); it loses nothing, and silence hides only "already stopped" or "no such device" | allow | allow |
| `rm PATH... 2>/dev/null` under the conditions in rule 6 (#569) | allow | allow (the deletion checks still apply) |
| `kill -0 PID` (also `-s 0`, `-n 0`) and `kill -l`: a liveness probe or a signal list, it signals nothing, silenced or not, whatever feeds it | allow | allow |
| `kill $(cat PIDFILE) 2>/dev/null` (also `$(<PIDFILE)`, backticks; every PID from such a substitution) where the hook has read PIDFILE and it holds only PIDs above 1 | allow | allow |
| `kill [-SIG] PID...` where every PID is a literal number above 1, silenced or not; a `ps -p`/`-q PID` check beside it is no process search | allow | allow |
| `rm -r "$VAR"` where `VAR=…` (or `export VAR=…`) is a literal the hook can expand, assigned unconditionally at the top level (only `;`/newlines before it: no pipe, subshell, loop, `if`, `&&` chain, `repeat` or unresolved `cd`; or, for an absolute value (`/…`, `~`, `$HOME`, a recorded `$NAME`), starting a list after a closed one, as in `cd X && make; VAR=/abs`, outside any compound command, subshell, brace group or function) and `VAR` appears nowhere else (`read`, `for`, a second assignment, `${VAR:=…}`; nothing `source`d). A `(` or `VAR` in data does not count: a comment, and a single-quoted string, quoted heredoc body or `-X` option word given to a plain command (`printf '%s'`, `echo`, `grep`, `sed`, `python3`, `git`, `gh`…; not a shell, wrapper, name-taking builtin or function), and only while every command word in the command is a plain command of a fixed allowlist or a path, spelled out (not `eval`, `source`, `read`, `export`, `set -A`, a zsh module builtin, a function, `nice`/`env`/`command` wrappers…), with no `$_` and no arithmetic on an expansion (`[[ 1 -eq $N ]]`, `${X[$N]}`). Nothing on the line may set a variable whose name the hook cannot spell out, or no variable is expanded and a deletion through `~`, `$HOME`, `$PWD` or `$TMPDIR` asks as well (#637): a setter given a name word holding an expansion (`declare "$n=/"`, `typeset`, `export`, `local`, `readonly`, `unset`, `let`, `getopts`, `read`, `mapfile`, `printf -v "$n"`, `print -v`/`-A`, a nameref `declare -n`), `${!n:=…}`, a zsh `(P)` or flag holding an expansion, a subscript holding one (`[[ -v X[$N] ]]`), an arithmetic body naming any variable (`$((N))`), a `printf`/`print -f` numeric conversion given an expansion, or an arithmetic test on one. Names the shell sets itself (`RANDOM`, `SECONDS`, `_`, `HOME`, `PWD`, `IFS`…), and those a command sets without naming them (zsh's `MATCH`, `match`, `mbegin`… after `=~`, `BASH_REMATCH`, `REPLY` from `read` or `select`, `OPTARG` and `OPTIND` from `getopts`, `MAPFILE`), are never recorded: `MATCH=<lane>/x; [[ / =~ / ]]; rm -rf $MATCH` is a path built from a variable, as zsh sets `MATCH` to `/` (#645). zsh ties `CDPATH`, `FIGNORE`, `FPATH`, `MAILPATH`, `MANPATH`, `MODULE_PATH`, `PATH` and `PSVAR` to lowercase arrays that rewrite them: the arrays are never recorded, and a deletion through either name of a pair is refused when the command names the other too, as `MANPATH=<lane>/x; manpath=(~); rm -rf $MANPATH` removes ~ (#645 review), and still judged by a recorded value, so `PATH=~; rm -rf $PATH` denies (#645 review 2). When the command names `HOME`, `PWD` or `TMPDIR` itself (`PWD=/; rm -rf $PWD/etc`, `for PWD in /`, `read HOME`), also spelled so that only quote removal or an ANSI-C string shows the name (`export P""WD=~; rm -rf $PWD/.ssh`, `read P''WD`, `export $'P\x57D'=/`), or a word before its `=`, or any word beside a setter, that a brace expansion or a glob may expand to it (`export P{W,}D=~`, `read P?D`; #645 review 2), a deletion through `~`, `$HOME`, `$PWD` or `$TMPDIR` is refused (and still judged as the hook spells it, so a protected path denies), any other use of them is not spelled out, and a bare `cd` loses the cwd (#645). `$VAR.new` expands as `$VAR/x` does: judged by its value. So is a write through it (`>`, `cp`, `mv`, `sed -i`, `dd of=`, and the link `ln` or `cp -s`/`-l` names after its last part); a relative value is resolved where it is used, after any `cd` (`X=../../m; cd sub && echo y > "$X"` writes `m` beside the lane), and a trailing `/` is kept (`X=link/; rm -r "$X"` deletes what the link leads to) (#490) | as that path | as that path |
| a write to `~/.claude/projects/<project>/memory/` (Claude auto-memory) | allow | allow |
| the same with a missing, empty or malformed PIDFILE (a mistyped path): the reason names the path it resolved to | ask | ask |
| the same where the hook cannot be sure it read the file the shell will read: anything before it in the command but resolved `cd DIR`s, other quiet kills and read-only commands (`grep`, `egrep`, `fgrep`, `head`, `tail`, `cut`, `cat`, `echo`, `printf`, `ls`, `wc`, `tr`, `sleep`, `date`, `pwd`, with no file redirection, wrapper or substitution); a `cd` the shell may skip or undo (after `\|\|`, in a pipeline, after `&&` unless a `cd` precedes it, or anywhere near a parenthesis); a wrapper (`sudo`, `env`, `timeout`, `bash -c`, `eval`); a pipe out of the kill; or any other redirection | ask | ask |
| shell writes, `rm -r`, mutating `git` (`checkout`, `switch`, `reset`, `pull`, `merge`, `rebase`, `commit`, `stash`, `restore`, `apply`, `am`, `cherry-pick`, `revert`, `clean`, `add`, `rm`, `mv`, `branch -d/-m/-c/-f`, `worktree remove/move`) or an `Edit`/`Write`/`MultiEdit`/`NotebookEdit` call under a forbidden root, outside the caller's own nested worktree | allow (subagents: deny) | deny |

**A subagent has no one to ask (#568).** For a call that carries an `agent_id`, every ask above is a
deny, with a reason starting `lane safety (lane-safety.md; a subagent has no one to ask, so this is
denied):`. `WAAAGH_SUBAGENT_ASK=ask` keeps the ask. The main session still asks.

**Also judged (#609).** git clean, reset --hard and checkout follow `-c core.worktree=X` as well as
the cwd, and the `.git` git finds from the cwd, a `cd` target or `-C` (a gitfile is followed to its
git dir's core.worktree). `direnv exec DIR CMD` and `mise|rtx [global options] exec|x … -- CMD` are
judged as CMD; direnv's first word is judged both as a directory and as the command, and mise
`-C`/`--cd`, an unknown option or a missing `--` is refused; `eval "$(direnv|mise exec …)"` is not an
environment setup. A command named by an expansion the hook cannot spell out (`$X`, `"$X"`,
`${X}`, `$(...)`, zsh `$~X`/`$=X`/`$^X`) is refused, `$EDITOR file` and `"$@"` included; `X=ls; $X` is
judged as `ls` unless IFS is set on the line, and `command -v` stays a lookup. Under xargs in a
lane, `chmod/chown -R`, `tar -C {}` and `git -C {} reset --hard` are refused.

A session is "in a lane" when its working directory is inside a linked git worktree, or when
`WAAAGH_LANE_ROOT` names the lane root. The "In a lane" denials bind a **known lane**: a subagent's
call (the payload carries `agent_id`), a session with `WAAAGH_LANE_ROOT` set, or a worktree with an
`active` row in a `lanes.tsv` under the state root (`lane-claim.sh add`). Any other linked worktree
is the owner's own session (the Claude desktop app runs every session in one), so the same rules
**ask** there instead: the owner approves or declines in the permission prompt. Register every lane
with `lane-claim.sh add` before it starts, or its out-of-worktree writes reach the owner as prompts
rather than denials. A write to `~/.claude/skills/`, `~/.claude/commands/` or `~/.claude/agents/`
(user-level skills, commands, agents; #453) is **allowed** in the owner's own session and
**denied** in a known lane; `rm` there is judged as before. Temp dirs are `/tmp`, `/private/tmp`,
`/var/folders` and
`$TMPDIR` (`WAAAGH_LANE_TEMP` overrides); `WAAAGH_LANE_ALLOW` adds roots (colon-separated).
The hook follows `cd` the way the shell does: `..` in a `cd` argument is applied by text against
the logical working directory, and only `cd -P` resolves symlinks. Paths given to writes and
deletes are judged by where they really lead, symlinks and `..` included, so a link inside the lane
cannot reach the orchestrator's checkout (#380); writes are judged by their real target through
a symlink as well, and an `ln` by its target, so a link made and used in one command cannot leave
the lane either (#384). On a case-insensitive filesystem (macOS APFS by default) `rm -r ~/.GRADLE` removes `~/.gradle`, so paths are compared with the protected and forbidden roots without regard to case (#467): on by default where `$OSTYPE` is macOS or a Windows shell, off elsewhere; `WAAAGH_LANE_CASEFOLD=yes|no` decides instead. Folding only adds denials: the lane, temp-dir and allowed-root bounds stay exact, so another case of the lane's name is no lane path. A glob is expanded the way the shell expands it, against the working
directory, and every match is judged; a glob that matches nothing is judged as written, and a
deletion's glob word is also judged as the literal path the shell passes when it matches nothing
or is quoted, through its symlinks as any literal path is (#542: with `<lane>/[h]x/l -> $HOME`,
`rm -rf "<lane>/[h]x/l/.ssh"` is denied). The
literal word is judged first, and a word already refused is never expanded: a hook that runs past
its 600-second timeout (#702) may not block on an older Claude Code, so a glob that could walk the disk is refused before it runs
(#387). Behind those bounds, a deadline holds for the whole hook (#388): the checks run in a worker
process, and if they have not decided after 120 seconds (`WAAAGH_LANE_SAFETY_DEADLINE`, 1 to 530) the hook stops the worker and fails closed,
with "the check took too long; split the command or name the paths" (deny in a known lane or for a
subagent's call, ask otherwise; in a linked worktree whose lane the worker had not looked up yet,
the hook looks it up with one second to answer, and no answer is a deny, #707). And `hooks/hooks.json` sets `"onFailure": "block"` on the hook
(Claude Code v2.1.295 or later), so a hook that fails or times out blocks the call instead of
letting it through; the wrapper described below (#598) does not rely on that key. Brace expansion is done by the hook itself, by bash's rule, without running anything. A
glob or brace in a `cd` target counts when it makes exactly one directory; otherwise the working
directory is unknown for the rest of the command. `ln -tDIR` and `ln -sfTtDIR` read DIR as `-t DIR`.
`busybox` and `toybox` run their first argument as that tool, and the GNU tools by their
`g`-prefixed names (Homebrew's `grm`, `gcp`, `gln`, `gfind`, ...) are judged as the tool they name
(#389). `~NAME` is that user's home, as both shells spell it, when the hook can be sure (#389): zsh
reads `~NAME` first as a named directory, which any parameter holding an absolute path also is
(`root=/tmp; echo ~root` prints `/tmp`), so a name that appears anywhere else in the command or in
the environment, a `hash -d`, a directory-stack number (`~1`) or an unknown user is refused as zsh
glob syntax. A named directory the user's own startup files define is not visible to the hook. A
quoted `~` is a plain character. After a `pushd` other than `pushd DIR`,
`cd -`, `cd ±N`, or a `cd` given both `-L` and `-P`, the working directory is unknown for the
rest of the command: relative write and delete operands are denied, so use absolute paths, or
`cd` to an absolute path first.
The hook follows a `cd` only where the shell is sure to make it (#385). A subshell's `cd` ends at
its `)`, and a command substitution is judged from the directory of the command holding it.
`pushd DIR` pushes and `popd` returns to the directory it left (`pushd d1 && ./build.sh; popd;
echo ok > out.txt` is fine); a `popd` with nothing pushed, or after a plain `cd` (zsh's
`AUTO_PUSHD` pushes one), loses the directory. A `cd` that may fail (its target does not exist
yet and no earlier `mkdir` in the line makes it, or an earlier command in the line may have
changed the tree: anything but `cd`, `mkdir` and read-only commands) or may not run (inside `if`/`while`/`for`/`case`, or once the command defines
a function) holds only for the commands chained after it with `&&`: after a `||` (except
`cd DIR || exit`) or at the end of its list, the directory is unknown. So is it after a `cd` in a
pipeline (zsh runs the last part in the current shell, bash none), in a backgrounded list or in an
`eval`, after zsh's two-operand `cd OLD NEW`, and after a relative `cd` while `CDPATH` is set (in
the hook's environment or anywhere in the command; bash searches it before the current directory;
`./DIR` is not searched). Chain with `&&`, or use absolute paths. A `CDPATH` or `cdpath` set only
in the user's shell startup files is not visible to the hook.
A resolved `cd` into another linked worktree of the same repository makes that worktree writable
for the rest of the command: a lane subagent starts in the orchestrator's working directory (a
linked worktree itself in the desktop app) and reaches its own worktree by `cd`, so each command
that writes there starts with `cd <worktree>`. The main checkout and forbidden roots never open
this way, and `rm -r` of the worktree itself stays denied. Two owner-session exceptions cut the
prompts an orchestrator draws while it drives its lanes without a `cd`: `cp
<checkout>/android/local.properties <linked worktree>/android/` (the gitignored Android SDK file
every new worktree needs) is allowed, and with `WAAAGH_OWNER_SIBLING_WORKTREES=allow` (default
`ask`; set it in the owner's environment, never in a lane) writes and `rm -r` by absolute path below
any other linked worktree of the same repository are allowed too. Neither ever reaches the main
checkout, a worktree's root, a known lane or a subagent's call.
**Forbidden roots** (#218). Learned on auto-mobile (2026-11-11): a lane subagent inherited the
orchestrator's cwd, its own git worktree, and edited four source files and moved HEAD there before
creating its own worktree. The orchestrator writes its own checkout's absolute path as one line of
`<state root>/lane-forbidden` (`$ORCHESTRATE_STATE_DIR`, default `~/.claude/orchestrate`; `#`
comments; `WAAAGH_LANE_FORBID` adds a colon-separated list) at campaign start, fills `{{FORBIDDEN}}`
with it in every lane brief, and removes the line at wrap-up. The hook then binds every subagent
call (the hook payload carries `agent_id`) and every lane session whose own worktree is not
forbidden; the orchestrator's own calls are never bound. Read-only `git`, `git fetch` and
`git worktree add` stay allowed there, and a lane worktree nested below the forbidden checkout
(`.claude/worktrees/<lane>`) stays writable to its own lane. The hook cannot see builds: rule 7
still binds there.

**The orchestrator's tick check.** Each tick, run `git -C <own checkout> status --short`. Stray
edits there came from a lane: move them out with a patch (`git -C <own checkout> diff -- <files>
> <state dir>/stray-<lane>.patch`, `git -C <lane worktree> apply` it, then `git -C <own checkout>
restore -- <files>` for exactly those files), and correct that lane's brief.

`WAAAGH_LANE_SAFETY=off` disables the hook for a session that needs it off; the owner sets it, never
a lane.

The hook fails closed when the script itself breaks (#598). Claude Code reads a hook's exit 0 with
no output as allow and any exit but 0 or 2 as a non-blocking error, and `"onFailure"` may not be
honoured, so a broken `lane-safety.sh` would let every command through: a stray apostrophe inside
an embedded awk program leaves bash parsing the script while awk judges nothing (exit 0, no output),
and a runtime error exits 1. So `hooks/hooks.json` runs `scripts/lane-safety-hook.sh`, which runs
`lane-safety.sh` on the payload and passes exit 0 and exit 2 through; any other exit, a crash or no
answer within 26 seconds (inside the hook's 30-second timeout) becomes an ask naming the failure. Once per version of `lane-safety.sh`
(keyed by its `cksum`, stamped under `<state root>/lane-safety-canary/`) it first runs a canary,
`rm -rf ~` with a fake HOME in a temp dir; if that is not denied, every call is asked with "the
hook failed its self-check". After the first call the wrapper costs a `cksum` and a file test on
top of the shell that runs it.

Limits: the hook cannot see writes made by an interpreter's own file API (`python -c "open(…)"`),
paths read from files or stdin other than through `xargs rm`, or deletions inside a script file
the command runs (`sh x.sh`, `sh < x.sh`, `source x.sh`, `make clean`). A script it cannot see
in the command itself (from a pipe, a process substitution, an expansion; #594) is refused
instead. A command named by a literal variable (`X="rm -rf ~"; $X`) is judged as its value
(#609; above), any other expansion naming a command is refused, and an alias written to a config
file by an earlier command (`git config alias.x ...`) is not seen. Rules 1–7 still bind there; the hook is the backstop, not the contract.

Oracle test (#490): `dev/lane-safety-oracle.sh` generates commands from the families above (rm,
mv, cp, ln, install, rsync, `find -exec`/`-delete`, xargs, redirections, literal variables, `cd`,
`sh -c`) with globs, symlinks, `..`, case-folded names and quoting, judges each in a lane, and
runs every allowed one in a throwaway sandbox: any change outside the lane is a finding (P1),
shrunk to a minimal command. It also checks that requoting a path never turns an ask or deny into
an allow (P2), that `X=lit; CMD "$X"` is judged as `CMD lit` (P3), and that a harmless `true;`
beside a command never turns an allow into an ask (P4). Findings print as corpus rows (#639).
`lane-safety-oracle.bats` runs 500 cases of a fixed seed on every pull request; the Lane safety
oracle workflow runs any seed and count by hand.

Spec lint (#640): every example command above with a verdict is a row of
`testdata/lane-safety/corpus.tsv` tagged `spec:<line>`, and `dev/lane-safety-spec.sh` fails when an
example has no row (or no line in `testdata/lane-safety/spec-fragments.txt` saying it is none) or
when the hook disagrees with it. A new example here needs its row; after moving lines, run it with
`--fix-lines`. It runs on every pull request (`dev-lane-safety-spec.bats`) and in the pre-push
corpus gate.

### Rule ids and the decision log (#638)

Every ask and deny names its rule: each part of the reason ends `[ID]`, and the id is stable, so
counts survive rewording. In the decision column, lane means denied in a known lane and asked in
any other session; refuse means that, plus asked outside any lane. A subagent gets a deny for
every ask. Every id below appears in `lane-safety.sh` or `lane-safety-hook.sh`, and every id there
appears below (`lane-safety-log.bats` checks both ways): add a row with a new rule, and never reuse
or rename an id.

| id | decision | rule |
|---|---|---|
| `ls-protected` | deny | rm -r, find -delete, rm, unlink on a protected root or an ancestor of one |
| `ls-forbidden` | deny | a write, deletion or mutating git in the orchestrator's checkout (lane-forbidden) |
| `ls-delete-outside` | lane | a deletion outside the lane worktree and temp dirs |
| `ls-rm-lane-root` | lane | rm -r of the lane worktree itself |
| `ls-rm-var` | lane | rm -r of a path built from a variable the hook cannot expand |
| `ls-vars-blind` | lane | rm -r through ~, $HOME, $PWD or $TMPDIR after a setter the hook cannot read |
| `ls-write-outside` | lane | a shell write outside the lane, temp dirs, state dir and allowed roots |
| `ls-cwd-lost` | deny | a relative write, deletion or git work tree after the cwd became unknown |
| `ls-kill-name` | deny | pkill, killall: kill by name or pattern |
| `ls-kill-search` | deny | kill fed by pgrep, pidof, lsof or ps |
| `ls-kill-all` | deny | kill -1 |
| `ls-xargs-kill` | deny | xargs kill |
| `ls-gradle-stop` | lane | gradle --stop |
| `ls-sim-quit` | deny | quitting or killing Simulator.app |
| `ls-sim-open` | deny | opening Simulator.app |
| `ls-simctl-all` | deny | simctl shutdown, erase or delete all |
| `ls-adb-kill-server` | deny | adb kill-server |
| `ls-adb-emu-kill` | deny | adb emu kill without -s |
| `ls-control-chars` | deny | the command holds the hook's internal mark bytes |
| `ls-silenced` | ask | a destructive command silenced to /dev/null; the reason names the rewrite |
| `ls-backgrounded` | ask | a destructive command backgrounded with & |
| `ls-xargs-rm-r` | deny | xargs rm -r |
| `ls-xargs-delete` | refuse | xargs rm, unlink, rmdir, shred, rsync --delete, or an xargs/find script deleting its input |
| `ls-xargs-write` | lane | xargs tee, truncate, dd, or another write of its input's paths |
| `ls-xargs-move` | refuse | xargs mv |
| `ls-xargs-recursive` | lane | xargs chmod/chown/chgrp/chflags -R |
| `ls-xargs-tar` | lane | xargs tar -C on its input |
| `ls-xargs-git` | lane | xargs git rewriting a tree named by its input |
| `ls-xargs-repl` | refuse | xargs -I with a replace string other than {} under sh -c |
| `ls-xargs-sh-inword` | refuse | xargs sh -c whose script holds the input inside a longer word |
| `ls-xargs-sh-pass` | refuse | xargs sh -c passing the input on through another expansion |
| `ls-glob-deep` | refuse | a glob with too many globbed path parts |
| `ls-glob-many` | refuse | a glob or brace expansion with too many matches |
| `ls-out-of-time` | refuse | globs or braces left unjudged when the time budget ran out |
| `ls-word-long` | refuse | a word over 4096 characters |
| `ls-zsh-glob` | refuse | unquoted zsh glob syntax |
| `ls-brace-many` | refuse | over 64 braces in one word |
| `ls-brace-quoted` | refuse | a quoted brace or comma in a brace expansion |
| `ls-brace-var` | refuse | a brace expansion around a variable or command substitution |
| `ls-nest-deep` | refuse | scripts nested over 3 deep |
| `ls-ansi-c` | refuse | an ANSI-C string ($'...') with an escape the hook cannot decode |
| `ls-dollar-quote` | refuse | a $"..." string |
| `ls-vars-moved` | refuse | a deletion through ~, $HOME, $PWD or $TMPDIR when the command sets that name |
| `ls-heredoc` | refuse | a heredoc whose delimiter or body the hook cannot read as every shell does |
| `ls-unspelled` | refuse | a -c, eval, watch, parallel, mise or git-alias script holding an expansion the hook cannot spell out |
| `ls-cmd-expansion` | refuse | a command named by an expansion the hook cannot spell out |
| `ls-unseen-setup` | refuse | eval "$(SETUP)" on a line that also writes or deletes |
| `ls-eval-subst` | refuse | eval of a command's output |
| `ls-stdin-expansion` | refuse | a shell reading a heredoc or here-string with an unseen expansion |
| `ls-stdin-procsub` | refuse | a shell reading a process substitution |
| `ls-stdin-pipe` | refuse | a shell reading its script from a pipe |
| `ls-env-string` | refuse | env -S or -C |
| `ls-wrap-opt` | refuse | a wrapper or watch option the hook does not know |
| `ls-wrap-short` | refuse | a wrapper missing an option value or its command |
| `ls-mise-opt` | refuse | a mise/rtx option the hook does not know, --cd, or no -- |
| `ls-direnv` | refuse | direnv exec without a judgeable directory or command |
| `ls-git-env-append` | refuse | GIT_WORK_TREE+= or GIT_DIR+= |
| `ls-git-common-dir` | refuse | git clean with GIT_COMMON_DIR and no work tree given |
| `ls-git-clean-tree` | refuse | git clean whose work tree the hook cannot tell |
| `ls-git-alias-env` | refuse | a git alias set from the environment |
| `ls-git-alias-dir` | refuse | a ! git alias whose directory the hook cannot tell |
| `ls-parallel-dir` | refuse | GNU parallel running in another directory |
| `ls-parallel-opt` | refuse | a GNU parallel option the hook does not know |
| `ls-parallel-stdin` | refuse | GNU parallel running commands from its input |
| `ls-parallel-perl` | refuse | a GNU parallel perl replacement string |
| `ls-find-links` | ask | find whose symlink scan failed or found too many links |
| `ls-find-sh` | ask | find -exec sh -c the hook cannot follow (cd elsewhere, input passed on) |
| `ls-find-fish` | ask | find -exec fish with options the hook does not follow |
| `ls-find-dotdot` | refuse | a find {} word with a .. part |
| `ls-find-brace-pos` | refuse | {} not at the start of a find -exec word |
| `ls-find-execdir-rel` | refuse | a relative path under find -execdir |
| `ls-find-git-clean` | refuse | git clean under find -execdir |
| `ls-find-ln-one` | refuse | ln with one operand under find -execdir |
| `ls-find-time-o` | refuse | time -o under find -exec naming a match |
| `ls-deadline` | ask/deny | the check did not finish in time (deny in a known lane or for a subagent) |
| `ls-hook-tempdir` | ask | lane-safety-hook.sh could not make a temp dir |
| `ls-hook-selfcheck` | ask | lane-safety-hook.sh's canary was not denied |
| `ls-hook-timeout` | ask | lane-safety.sh did not finish in the wrapper's time |
| `ls-hook-failed` | ask | lane-safety.sh crashed or exited other than 0 or 2 |

The decision log: with `WAAAGH_LANE_SAFETY_LOG` unset or `on`, each Bash call (and each edit call
judged against forbidden roots) appends one tab-separated line to
`<state root>/lane-safety/decisions.tsv`: UTC time, decision (allow, ask, deny), the rule ids
(comma-separated; `-` for an allow), the lane root or `outside` (`-` for an allow in a linked
worktree the hook had no reason to look up, #707), the sha256 of the command, and
the command scrubbed (GitHub, Slack, GitLab, sk- and AWS key shapes, bearer and basic
credentials, URL passwords, credential header values (`Authorization`, `Cookie`, `*-Key`,
`*-Token`, `*-Secret`, `*-Auth`; an unquoted one to the end of the line), the password of
`-u`/`--user USER:PASS`, the `-p` value after `login`, `sshpass` or `mysql`, and the values of
token/secret/password/api_key-named assignments and options become `[REDACTED]`; tabs and newlines
become spaces; cut to 500 characters). Other credential spellings are not caught, so the file is
created 0600 in a 0700 directory. An absolute path in `WAAAGH_LANE_SAFETY_LOG` writes there
instead; `off` writes nothing; any other value (a relative path, a typo) writes the default file. Past
`WAAAGH_LANE_SAFETY_LOG_MAX` bytes (default 1 MiB) the file moves to `decisions.tsv.1`, one old
file kept. A day's ask counts by rule id:

```sh
awk -F'\t' '$2 == "ask" { n = split($3, r, ","); for (i = 1; i <= n; i++) c[r[i]]++ }
  END { for (k in c) print c[k] "\t" k }' ~/.claude/orchestrate/lane-safety/decisions.tsv | sort -rn
```

The wrapper's own fail-closed asks (`ls-hook-*`) carry ids but write no log line: lane-safety.sh
did not run.

AST cross-check (#641): `WAAAGH_LANE_SAFETY_DUMP=tokens` makes the hook print, instead of a
decision, the words it judged (their role: assignment, command word, argument, redirection; their
quoting and expansions), the parentheses it read and each top-level assignment's recorded value and
count. `dev/lane-safety-ast-diff.sh` compares that with `shfmt --to-json` over
`testdata/lane-safety/ast-cases.tsv` and the corpus (#639): a word split, joined or quoted
differently, a parenthesis in quotes, or a `$NAME` the hook will not expand though shfmt finds `NAME`
only in its assignment (the false asks #646 fixed; `--rev cd46b4f` shows them) is a finding.
`dev-lane-safety-ast-diff.bats` runs it on every pull request with a pinned shfmt; locally shfmt is
optional, and the check is skipped with a notice without it.

## Model choice for device lanes

Device setup and cleanup involve improvised destructive commands. An agent that creates or deletes
emulators, AVDs or simulators runs on a stronger model: **Sonnet over Haiku** (or Opus; see the
model table in `subagent-hygiene.md`). Haiku stays fine for roles that only read or run fixed
scripts.
