#!/usr/bin/env bats
# Lane safety contract hook (#73): feed lane-safety.sh PreToolUse payloads and assert allow, deny
# or ask. Run: bats lane-safety.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  ROOT="$(cd "$SCRIPTS/../../.." && pwd)"
  T=$BATS_TEST_TMPDIR
  export HOME="$T/home" WAAAGH_LANE_TEMP="$T/scratch" ORCHESTRATE_STATE_DIR="$T/state"
  unset CDPATH ANDROID_HOME ANDROID_SDK_ROOT WAAAGH_LANE_ROOT WAAAGH_LANE_ALLOW WAAAGH_PROTECTED_PATHS WAAAGH_LANE_SAFETY ANDROID_SERIAL
  mkdir -p "$HOME/Library/Android/sdk" "$T/scratch" "$T/main"
  git -C "$T/main" init -q
  git -C "$T/main" commit -q --allow-empty -m init
  git -C "$T/main" worktree add -q "$T/lane" -b lane
  LANE="$T/lane" MAIN="$T/main"
  register_lane "$LANE"
}

# decide CMD [CWD]: run the hook on a Bash payload; $output is the decision JSON (empty = allow).
decide() {
  local payload
  payload=$(jq -cn --arg c "$1" --arg d "${2:-$LANE}" '{tool_name: "Bash", tool_input: {command: $c}, cwd: $d}')
  run "$SCRIPTS/lane-safety.sh" <<<"$payload"
  [ "$status" -eq 0 ]
}
allowed() { [ -z "$output" ] || { echo "expected allow, got: $output"; return 1; }; }
verdict() { jq -r '.hookSpecificOutput.permissionDecision' <<<"$output"; }
reason() { jq -r '.hookSpecificOutput.permissionDecisionReason' <<<"$output"; }
denied() {
  [ "$(verdict)" = deny ] || { echo "expected deny, got: ${output:-allow}"; return 1; }
  [ -z "${1:-}" ] || [[ "$(reason)" == *"$1"* ]] || { echo "reason lacks '$1': $(reason)"; return 1; }
}
asked() {
  [ "$(verdict)" = ask ] || { echo "expected ask, got: ${output:-allow}"; return 1; }
  [ -z "${1:-}" ] || [[ "$(reason)" == *"$1"* ]] || { echo "reason lacks '$1': $(reason)"; return 1; }
}

@test "the SDK deletion from the incident is denied, backgrounded and silenced or not" {
  decide 'rm -rf $HOME/Library/Android/sdk >/dev/null 2>&1 & true'
  denied "protected path $HOME/Library"
  decide "rm -rf ~/Library/Android/sdk" "$MAIN"
  denied "protected path"
  decide "rm -r -f -- $HOME/Library" /
  denied "protected path"
}

@test "protected roots, their ancestors and the Android SDK are denied outside a lane too" {
  decide "rm -rf ~" "$MAIN"; denied "protected path $HOME"
  decide "rm -rf /" "$MAIN"; denied "protected path /"
  decide "rm -rf ~/.gradle/caches" "$MAIN"; denied ".gradle"
  decide "rm -fr ~/*" "$MAIN"; denied "protected path $HOME"
  decide "cd ~ && rm -rf Library" "$MAIN"; denied "protected path"
  ANDROID_HOME="$T/sdk" decide "rm -rf $T/sdk/platforms" "$MAIN"; denied "protected path $T/sdk"
  WAAAGH_PROTECTED_PATHS="$T/shared" decide "rm -rf $T/shared/x" "$MAIN"; denied "$T/shared"
  decide "find ~/Library -name '*.lock' -delete" "$MAIN"; denied "protected path"
}

@test "a deletion through a symlink in the lane is judged by the path it reaches (#380)" {
  mkdir -p "$HOME/.ssh" "$LANE/src"
  ln -s "$HOME" "$LANE/hm"
  ln -s / "$LANE/root"
  decide "rm -rf $LANE/hm/.ssh"; denied "protected path"
  decide "rm -rf hm/.ssh"; denied "protected path"
  decide "rm -rf $LANE/hm/Library"; denied "protected path"
  decide "rm -rf $LANE/root/Users/x"; denied "outside the lane worktree"
  decide "rm -rf $LANE/root/"; denied "protected path /"
  decide "rm -rf $LANE/hm/*"; denied "protected path"
  # The link itself, and paths through a link that stays in the lane, delete as before.
  ln -s src "$LANE/s2"
  decide "rm -rf $LANE/root"; allowed
  decide "rm -rf $LANE/hm"; allowed
  decide "rm -rf $LANE/s2/x"; allowed
}

@test "an allowed root that is a symlink widens no write or deletion beyond it (#380)" {
  mkdir -p "$T/target" "$LANE/src"
  ln -s /Users "$T/toUsers"
  ln -s "$T" "$T/up"
  ln -s "$HOME" "$T/homelink"
  ln -s "$T/target" "$T/allowlink"
  ln -s "$T/target" "$LANE/al"
  WAAAGH_LANE_ALLOW="$T/toUsers" decide "rm -rf /Users/Shared/x"; denied "outside the lane worktree"
  WAAAGH_LANE_ALLOW="$T/toUsers" decide "echo x > /Users/Shared/x"; denied "outside the lane worktree"
  WAAAGH_LANE_ALLOW="$T/up" decide "echo x > $HOME/.zshrc"; denied "outside the lane worktree"
  WAAAGH_LANE_ALLOW="$T/up" decide "rm -rf $HOME/x"; denied "outside the lane worktree"
  WAAAGH_LANE_ALLOW="$T/homelink" decide "rm -rf $HOME/x"; denied "outside the lane worktree"
  # $HOME itself spelled through a link.
  HOME="$T/homelink" WAAAGH_LANE_ALLOW="$T/up" decide "rm -rf $T/home/x"; denied "outside the lane worktree"
  HOME="$T/homelink" WAAAGH_LANE_ALLOW="$T/homelink" decide "echo x > $T/home/.zshrc"; denied "outside the lane worktree"
  # A root's physical path judges only the path a deletion reaches, never a write.
  WAAAGH_LANE_ALLOW="$T/allowlink" decide "echo x > $T/target/f"; denied "outside the lane worktree"
  WAAAGH_LANE_ALLOW="$T/allowlink" decide "rm -rf $LANE/al/x"; allowed
  WAAAGH_LANE_ALLOW="$T/allowlink" decide "rm -rf $T/allowlink/x"; allowed
  WAAAGH_LANE_ALLOW="$T/allowlink" decide "echo x > $T/allowlink/f"; allowed
}

@test "a relative write or deletion after popd or another unknown cd is denied; an absolute one is judged (#383)" {
  mkdir -p "$LANE/d1/d2" "$LANE/src/build"
  decide "popd && rm -rf ../../x"; denied "the working directory is unknown after \`popd\`"
  decide "pushd d1/d2 && popd && rm -rf ../../x"; denied "outside the lane worktree"
  decide "pushd d1/d2 && pushd && echo x > ../../f"; denied "unknown after \`pushd\`"
  decide "cd -P -L d1 && rm -rf x"; denied "unknown after \`cd -P -L\`"
  decide "pushd src && rm -rf build && popd"; allowed
  decide "pushd d1 && popd && rm -rf $LANE/src/build"; allowed
  decide "popd && cd $LANE && rm -rf src/build && echo x > f"; allowed
}

@test "ordinary deletions are allowed outside a lane" {
  decide "rm -rf build" "$MAIN"; allowed
  decide 'rm -rf "$X"' "$MAIN"; allowed
  decide "rm -f ~/notes.txt" "$MAIN"; allowed
  decide "rm -rf /tmp/build-*" "$MAIN"; allowed
  decide "rm -rf ~/src-*" "$MAIN"; allowed
  decide "rm -rf ~/L*" "$MAIN"; denied "protected path $HOME/Library"
  decide "rm -rf /tmp/*" "$MAIN"; denied "protected path /tmp"
}

@test "in a lane, deletions stay inside the worktree or scratch dirs" {
  decide "rm -rf build out/*"; allowed
  decide "rm -rf $T/scratch/run1"; allowed
  decide "rm -rf $MAIN/src"; denied "outside the lane worktree $LANE"
  decide "cd .. && rm -rf main"; denied "outside the lane worktree"
  decide "rm -rf ."; denied "lane worktree itself; use git worktree remove"
  decide "find $MAIN -name x -delete"; denied "outside the lane worktree"
  WAAAGH_LANE_ALLOW="$T/extra" decide "rm -rf $T/extra/cache"; allowed
}

@test "in a lane, a deletion path built from a variable is denied" {
  decide 'rm -rf "$BUILD_DIR"/'; denied "path built from a variable; expand and echo"
  decide 'rm -rf $(cat dirs.txt)'; denied "path built from a variable"
  decide 'cat dirs.txt | xargs rm -rf'; denied "xargs rm -r"
  WAAAGH_LANE_ROOT="$T/lane" decide 'rm -rf "$X"' "$MAIN"; denied "path built from a variable"
}

@test "pattern kills are denied; killing a recorded PID is allowed" {
  decide "pkill -f xcodebuild"; denied "pkill kills by name or pattern"
  decide "killall node" "$MAIN"; denied "killall"
  decide "pgrep xcodebuild | xargs kill"; denied "xargs kill"
  decide 'kill $(pgrep -f gradle)'; denied "kill fed by a process search"
  decide 'ps aux | grep emu | awk "{print \$2}" | xargs kill -9'; denied "kill"
  decide 'kill $(lsof -t -i :8080)'; denied "process search"
  decide 'sudo pkill java'; denied "pkill"
  decide 'bash -c "killall Simulator"'; denied "never quit Simulator.app"
  decide 'kill -1'; denied "kill -1"
  decide 'kill "$(cat "$T/scratch/emu.pid")"'; allowed
  decide 'kill 12345 && wait 12345'; allowed
}

@test "Simulator.app is never quit or opened; simctl on all devices is denied" {
  decide "osascript -e 'quit app \"Simulator\"'"; denied "never quit Simulator.app"
  decide "osascript -e 'tell application \"Simulator\" to quit'"; denied "never quit Simulator.app"
  decide "open -a Simulator"; denied "never open Simulator.app"
  decide "xcrun simctl shutdown all"; denied "simctl shutdown all"
  decide "xcrun simctl erase all"; denied "simctl erase all"
  decide "xcrun simctl delete 0F1E2D3C-AAAA-BBBB-CCCC-123456789ABC"; allowed
  decide "xcrun simctl boot 0F1E2D3C-AAAA-BBBB-CCCC-123456789ABC"; allowed
}

@test "Simulator.app is matched as an application, not as a substring (#452)" {
  decide "open /x/auto-mobile-simulator/build/simee.app"; allowed
  decide "open -a Safari /x/simulator/index.html"; allowed
  decide "open -b com.apple.Safari"; allowed
  decide "open /Applications/Xcode.app/Contents/Developer/Applications/Simulator.app"; denied "never open Simulator.app"
  decide "open /x/Simulator.app/"; denied "never open Simulator.app"
  decide "open -a Simulator.app"; denied "never open Simulator.app"
  decide "open -a /Applications/Xcode.app/Contents/Developer/Applications/simulator.app"; denied "never open Simulator.app"
  decide "open -b com.apple.iphonesimulator"; denied "never open Simulator.app"
  decide "open /x/Simulator.app/."; denied "never open Simulator.app"
  decide "open /x/Simulator.app/Contents/.."; denied "never open Simulator.app"
  decide "open /x/Simulator.app/Contents/MacOS/Simulator"; denied "never open Simulator.app"
  mkdir -p "$BATS_TEST_TMPDIR/xc/Simulator.app" "$BATS_TEST_TMPDIR/build/simee.app"
  decide "open $BATS_TEST_TMPDIR/xc/Simulator.ap?"; denied "never open Simulator.app"
  decide "open $BATS_TEST_TMPDIR/xc/Simulat*"; denied "never open Simulator.app"
  decide "open -a $BATS_TEST_TMPDIR/xc/Simulat*"; denied "never open Simulator.app"
  decide "open $BATS_TEST_TMPDIR/build/*.app"; allowed
  decide "open $BATS_TEST_TMPDIR/build/*"; allowed
  decide "open /x/(S|s)imulator.app"; [[ "$(reason)" == *"zsh glob syntax"* ]]
  decide "open -a /x/Simulator.app/."; denied "never open Simulator.app"
  decide "osascript -e 'tell application id \"com.apple.iphonesimulator\" to quit'"; denied "never quit Simulator.app"
  decide "osascript -e 'tell application \"Finder\" to close window of folder \"/x/simulator\"'"; allowed
  decide "osascript -e 'tell application \"Simulator\" to activate'"; allowed
  decide "osascript -e 'do shell script \"killall Simulator\"'"; denied "never quit Simulator.app"
  decide "osascript -e 'tell application \"System Events\" to tell process \"Simulator\" to quit'"; denied "never quit Simulator.app"
  decide "osascript -e 'tell application \"Finder\" to close window \"my-simulator-notes\"'"; allowed
  decide "killall simulator"; denied "never quit Simulator.app"
  decide "killall my-simulator-helper"; denied "killall kills by name"
  [[ "$(reason)" != *Simulator.app* ]]
}

@test "adb: kill-server and an emulator kill without a serial are denied" {
  decide "adb kill-server"; denied "adb kill-server"
  decide "adb emu kill"; denied "without -s"
  decide "adb -s emulator-5556 emu kill"; allowed
}

@test "gradle --stop stops every lane's daemons: denied in a lane, asked in the owner's worktree" {
  decide "./gradlew --stop"; denied "stops every lane's Gradle daemons"
  decide "cd android && gradle --stop"; denied "stops every lane's Gradle daemons"
  decide "./gradlew assembleDebug --no-daemon"; allowed
  decide "./gradlew --status"; allowed
  decide "echo ./gradlew --stop"; allowed
  decide "./gradlew --stop" "$MAIN"; allowed
  git -C "$MAIN" worktree add -q "$T/owner" -b owner
  decide "./gradlew --stop" "$T/owner"; asked "approve only if you are the owner"
}

@test "in a lane, shell writes outside the worktree are denied" {
  decide "echo x > $MAIN/README.md"; denied "redirect $MAIN/README.md: writes outside the lane worktree"
  decide "printf x >> ../main/f"; denied "writes outside"
  decide "echo x | tee -a $MAIN/f"; denied "tee $MAIN/f"
  decide "sed -i 's/a/b/' $MAIN/f.sh"; denied "sed -i"
  decide "sed -i '' -e 's/a/b/' $MAIN/f.sh"; denied "sed -i"
  decide "perl -pi -e 's/a/b/' $MAIN/f"; denied "perl -i"
  decide "cp notes.md $MAIN/notes.md"; denied "cp $MAIN/notes.md"
  decide "dd if=/dev/zero of=$MAIN/blob bs=1 count=1"; denied "dd"
  decide "cd $MAIN && cat > f.txt <<'EOF'
body
EOF"; denied "writes outside"
  decide "echo x > f.txt; sed -i 's/a/b/' f.txt; cp a b"; allowed
  decide "echo x > $T/scratch/log 2>/dev/null"; allowed
  decide "echo x > $T/state/note"; allowed
  decide "make 2>&1 | tee build.log"; allowed
  decide "echo x > $MAIN/f" "$MAIN"; allowed
}

# decide_as AGENT CMD [CWD]: decide, with the payload's agent_id set to AGENT (a subagent's call).
decide_as() {
  local payload
  payload=$(jq -cn --arg a "$1" --arg c "$2" --arg d "${3:-$LANE}" \
    '{tool_name: "Bash", tool_input: {command: $c}, cwd: $d, agent_id: $a}')
  run "$SCRIPTS/lane-safety.sh" <<<"$payload"
  [ "$status" -eq 0 ]
}

@test "an unregistered worktree is the owner's session: lane rules ask; subagents and known lanes deny" {
  git -C "$MAIN" worktree add -q "$T/owner" -b owner
  OWN="$T/owner"
  decide "rm -rf $HOME/.claude/skills/old" "$OWN"; asked "no registered lane: approve only if you are the owner"
  decide "echo x > $HOME/.claude/notes.md" "$OWN"; asked "writes outside the lane worktree"
  decide 'rm -rf "$X"' "$OWN"; asked "path built from a variable"
  decide "rm -rf build; echo x > f.txt" "$OWN"; allowed
  # Protected roots and pattern kills stay denied for the owner too.
  decide "rm -rf $HOME/Library/Android/sdk" "$OWN"; denied "protected path"
  decide "pkill -f xcodebuild" "$OWN"; denied
  # A subagent's call, WAAAGH_LANE_ROOT and an active lanes.tsv row each make it a known lane.
  decide_as agent-1 "rm -rf $HOME/.claude/skills/old" "$OWN"; denied "outside the lane worktree"
  WAAAGH_LANE_ROOT="$OWN" decide "echo x > $HOME/.claude/notes.md" "$OWN"; denied "writes outside"
  decide "echo x > $MAIN/f"; denied "writes outside"
  # A lane whose row is no longer active is not a known lane.
  printf '%s\twork/2-y\t2\tsrc/\ta2\tmerged\n' "$OWN" >>"$ORCHESTRATE_STATE_DIR/o__r/lanes.tsv"
  decide "echo x > $HOME/.claude/notes.md" "$OWN"; asked "no registered lane"
  register_lane "$OWN"
  decide "echo x > $HOME/.claude/notes.md" "$OWN"; denied "writes outside"
}

@test "user-level skills, commands and agents are writable from the owner's session only (#453)" {
  git -C "$MAIN" worktree add -q "$T/owner" -b owner
  OWN="$T/owner"
  mkdir -p "$T/cache/skills/x"
  local c
  # mkdir is no judged write (allowed in a lane too), so it is only checked for the owner.
  decide "mkdir -p $HOME/.claude/skills/x" "$OWN"; allowed
  for c in "cp -R $T/cache/skills/x $HOME/.claude/skills/x" \
    "echo x > $HOME/.claude/commands/c.md" "cp a.md $HOME/.claude/agents/a.md"; do
    decide "$c" "$OWN"; allowed
    decide_as agent-1 "$c" "$OWN"; denied "outside the lane worktree"
    WAAAGH_LANE_ROOT="$OWN" decide "$c" "$OWN"; denied "outside the lane worktree"
  done
  # Through a symlink in the worktree, with $HOME itself spelled through a link (real_ok).
  mkdir -p "$HOME/.claude/skills"
  ln -s "$HOME" "$T/homelink"
  ln -s "$T/home/.claude/skills" "$OWN/sk"
  HOME="$T/homelink" decide "echo x > sk/y" "$OWN"; allowed
  HOME="$T/homelink" decide_as agent-1 "echo x > sk/y" "$OWN"; denied "through a symlink"
  # Pins: deletion, lookalike names and other .claude files are judged as before.
  decide "rm -rf $HOME/.claude/skills" "$OWN"; asked "no registered lane"
  decide "echo x > $HOME/.claude/skillsfoo/x" "$OWN"; asked "writes outside the lane worktree"
  decide "echo x > $HOME/.claude/settings.json" "$OWN"; asked "writes outside the lane worktree"
  # Pins (#464): a `..` out of skills/ is the settings.json decision, a symlink inside skills/ that
  # leaves bounds is no skills write, and a registered lane gets no user-level carve-out.
  decide "echo x > $HOME/.claude/skills/../settings.json" "$OWN"; asked "writes outside the lane worktree"
  mkdir -p "$T/elsewhere"
  ln -s "$T/elsewhere" "$HOME/.claude/skills/out"
  decide "echo x > $HOME/.claude/skills/out/f" "$OWN"; asked "writes outside the lane worktree"
  register_lane "$OWN"
  decide "echo x > $HOME/.claude/skills/x/f" "$OWN"; denied "outside the lane worktree"
}

@test "mv sources are judged as deletions: rm -r for a directory, rm for a file (#465)" {
  local src ctx cwd rmf want
  git -C "$MAIN" worktree add -q "$T/owner" -b owner
  OWN="$T/owner"
  mkdir -p "$HOME/.ssh" "$HOME/.gradle" "$T/forb/src" "$T/plain" "$LANE/d" "$LANE/real" "$HOME/.claude/projects/p/memory"
  : >"$HOME/.gradle/gradle.properties.new"; : >"$HOME/.ssh/known_hosts.new"; : >"$T/forb/src/f"
  : >"$HOME/.claude/projects/p/memory/x.tmp"
  printf '%s\n' "$T/forb" >"$ORCHESTRATE_STATE_DIR/lane-forbidden"
  # Parity: the mv decision equals the rm decision on the same source (rm -r for a directory, rm for a
  # file), in the main checkout (no lane), the owner's worktree (no known lane) and a known lane.
  for ctx in main owner lane agent; do
    case $ctx in
      main) cwd=$MAIN ;;
      owner) cwd=$OWN ;;
      *) cwd=$LANE ;;
    esac
    for src in "$HOME/.gradle/gradle.properties.new" "$HOME/.ssh/known_hosts.new" "$HOME/.ssh" \
      "$HOME/.gradle" "$T/forb/src" "$T/forb/src/f" "$T/plain/missing" "$T/plain"; do
      if [ -d "$src" ] && [ ! -L "$src" ]; then rmf="rm -r"; else rmf="rm"; fi
      if [ "$ctx" = agent ]; then decide_as agent-1 "$rmf $src" "$cwd"; else decide "$rmf $src" "$cwd"; fi
      want=$(verdict)
      if [ "$ctx" = agent ]; then decide_as agent-1 "mv $src $T/scratch/x" "$cwd"; else decide "mv $src $T/scratch/x" "$cwd"; fi
      [ "$(verdict)" = "$want" ] || { echo "$ctx: mv $src is '$(verdict)', $rmf is '$want'"; return 1; }
    done
  done
  # Regression: a file renamed under a protected tree is no hard deny outside a lane.
  decide "mv $HOME/.gradle/gradle.properties.new $HOME/.gradle/gradle.properties" "$MAIN"; allowed
  decide "mv $HOME/.gradle/gradle.properties.new $HOME/.gradle/gradle.properties" "$OWN"; asked
  decide "mv $HOME/.ssh/known_hosts.new $HOME/.ssh/known_hosts" "$MAIN"; allowed
  decide "mv $HOME/.ssh/known_hosts.new $HOME/.ssh/known_hosts" "$OWN"; asked
  # A protected directory is still a deny; a forbidden root is denied in a known lane.
  decide "mv $HOME/.ssh $T/scratch/x" "$MAIN"; denied "protected path"
  decide "mv $HOME/.gradle $T/scratch/x" "$OWN"; denied "protected path"
  decide "mv $T/forb/src $T/scratch/x"; denied "mv source $T/forb/src"
  # A source that does not exist yet is judged as rm (write-then-rename): no hard deny outside a lane.
  decide "echo x > $HOME/.gradle/new.tmp && mv $HOME/.gradle/new.tmp $HOME/.gradle/new" "$MAIN"; allowed
  decide "mv $HOME/.ssh/gone $T/scratch/x" "$OWN"; asked
  decide "mv $HOME/.gradle/* $T/scratch/x" "$MAIN"; denied
  # A known lane: a source outside the lane is denied, inside the lane or temp is allowed.
  decide_as agent-1 "mv $T/plain/a $LANE/x"; denied "mv source"
  decide "mv a b"; allowed
  decide "mv $T/scratch/a $T/scratch/b"; allowed
  decide "mv $LANE/a $LANE/b"; allowed
  # -t and -- forms judge the sources too.
  decide "mv -t $LANE/d $T/plain/a $LANE/b"; denied "mv source"
  decide "mv --target-directory=$LANE/d $T/plain/a"; denied "mv source"
  decide "mv -- $T/plain/a $LANE/x"; denied "mv source"
  # A symlink source moves the link only, even when it points at a protected directory.
  ln -s "$HOME/.ssh" "$LANE/link"
  decide "mv $LANE/link $LANE/x"; allowed
  # Claude auto-memory atomic rename stays allowed in a known lane.
  decide "mv $HOME/.claude/projects/p/memory/x.tmp $HOME/.claude/projects/p/memory/x"; allowed
  decide_as agent-1 "mv $HOME/.claude/projects/p/memory/x.tmp $HOME/.claude/projects/p/memory/x"; allowed
  # Pin: cp sources are not deletions.
  decide "cp $T/plain/a $LANE/x"; allowed
}

@test "find -exec mv/rm/rmdir judges everything below each start point, and the rest of the command (#467)" {
  mkdir -p "$HOME/.gradle" "$T/out/d" "$LANE/build"
  # A known lane: a start outside the lane is denied whatever the -exec'd command takes away.
  decide "find $T/out -name '*.lock' -exec mv {} /tmp/x \;"; denied "find -exec mv $T/out/*: outside the lane worktree"
  decide "find $T/out -exec rm {} +"; denied "find -exec rm $T/out/*: outside the lane worktree"
  decide "find $T/out -type d -execdir rmdir {} \;"; denied "outside the lane worktree"
  decide "find -L $T/out -okdir /bin/mv {} $T/scratch/ ';'"; denied "find -exec mv $T/out"
  # The rest of the command is judged as usual: mv's destination is a write.
  decide "find $LANE -name x -exec mv {} $HOME/.ssh/ \;"; denied "mv $HOME/.ssh/: writes outside the lane worktree"
  decide "find $LANE -mindepth 1 -name x -exec mv -t $T/scratch {} +"; allowed
  # A protected root as start is denied from the main checkout too, as rm -r of it is.
  decide "find $HOME/.gradle -name '*.lock' -exec mv {} $T/scratch/ \;" "$MAIN"; denied "protected path $HOME/.gradle"
  decide "find ~ -name x -exec rm {} \;" "$MAIN"; denied "protected path $HOME"
  # Pins: the lane's own tree, and commands that take nothing away.
  decide "find $LANE -name x -exec rm {} \;"; allowed
  decide "find . -name '*.o' -exec rm -f {} +"; allowed
  decide "find build -name x -exec mv {} {}.bak \;"; allowed
  decide "find $LANE -type f -exec grep x {} +"; allowed
  decide "find $T/out -type f -exec grep x {} +"; allowed
  decide "find $HOME/.gradle -name '*.lock' -print" "$MAIN"; allowed
  decide "find $T/out -name x -exec mv {} $T/scratch/ \;" "$MAIN"; allowed
  # find yields each start point itself as {} too: a command that can take a directory away takes it,
  # so the lane worktree as a start is the lane worktree itself, unless -mindepth 1 leaves it out.
  decide "find $LANE -exec rm -rf {} +"; denied "find -exec rm $LANE: that is the lane worktree itself"
  decide "find $LANE -maxdepth 0 -exec rm -rf {} +"; denied "that is the lane worktree itself"
  decide "find $LANE -maxdepth 0 -exec mv {} $T/scratch/gone \;"; denied "that is the lane worktree itself"
  decide "find $LANE -type d -empty -exec rmdir {} \;"; denied "that is the lane worktree itself"
  decide "find $LANE -mindepth 1 -exec rm -rf {} +"; allowed
  decide "find $LANE -name x -exec rm {} \;"; allowed
  decide "find . -name '*.o' -exec rm -f {} +"; allowed
  # -execdir/-okdir run in each match's directory: a relative operand there lands where the hook
  # cannot know (`../.ssh` beside a match below $HOME); {} and ./{} are the match itself.
  mkdir -p "$HOME/x/y"
  decide "find $HOME/x/y -maxdepth 0 -execdir mv ../.ssh $T/scratch/s \;" "$MAIN"; asked "find -execdir mv ../.ssh: it runs in each match's directory"
  decide "find $LANE/build -execdir rm -rf ../.ssh \;"; denied "find -execdir rm ../.ssh: it runs in each match's directory"
  decide "find $LANE/build -okdir mv ./{} $T/scratch/ \;"; allowed
  decide "find $LANE/build -execdir rm -f {} +"; allowed
  # Only find's own expression sets -mindepth, not a word inside another -exec'd command.
  decide "find $LANE -exec echo -mindepth 1 \; -exec rm -rf {} +"; denied "that is the lane worktree itself"
  # A {} word that climbs with .. leads where the hook cannot know; other {} words are matches.
  decide "find $LANE/build -maxdepth 0 -exec rm -rf {}/../../main \;"; denied "a {} word with a .. part"
  decide "find $HOME/x -exec mv {}/.. $T/scratch/ \;" "$MAIN"; asked "a {} word with a .. part"
  decide "find $LANE/build -name x -execdir mv {} {}.bak \;"; allowed
  # rm, rmdir and mv refuse . and ..: such a start is judged by what lies below it only.
  decide "find . -type d -name __pycache__ -exec rm -rf {} +"; allowed
  decide "find ./ -exec rm -rf {} +"; allowed
  decide "find build/.. -name x -exec rm -rf {} +"; allowed
  decide "find . -exec rm -rf {} +"; allowed
  # ... but the parent of the lane and a forbidden root are still judged through START/*.
  printf '%s\n' "$MAIN" >"$ORCHESTRATE_STATE_DIR/lane-forbidden"
  decide "find $LANE/.. -name x -exec rm -rf {} +"; denied "find -exec rm $LANE/../*"
  decide_as agent-1 "find $MAIN/. -name x -exec rm -rf {} +"; denied "orchestrator's checkout"
  # Under -execdir a glued or --opt= value is a relative path too (cwd deep in the lane).
  mkdir -p "$LANE/a/b/c"
  decide "find $LANE -mindepth 1 -maxdepth 1 -name main -execdir mv -t../../../home/.ssh {} \;" "$LANE/a/b/c"; denied "it runs in each match's directory"
  decide "find $LANE -mindepth 1 -maxdepth 1 -name main -execdir mv --target-directory=../../../home/.ssh {} \;" "$LANE/a/b/c"; denied "it runs in each match's directory"
  decide "find $LANE/build -execdir mv -t $T/scratch {} +"; allowed
  decide "find $LANE/build -execdir mv -f --suffix=.bak {} {}.old \;"; allowed
  # GNU find makes {} ./NAME under -execdir: .{} is ../NAME. {} words must start with {} or ./{}.
  decide "find $LANE -mindepth 1 -maxdepth 1 -name main -execdir rm -rf .{} \;"; denied "{} not at the start of the word"
  decide "find $LANE/build -execdir mv ./{}.tmp ./{} \;"; allowed
  # After the command's own --, a word starting with -- is an operand, under -execdir and -exec alike.
  decide "find $LANE -mindepth 1 -maxdepth 1 -name main -execdir rm -rf -- --a/../../../main \;"; denied "it runs in each match's directory"
  decide "find $LANE -mindepth 1 -maxdepth 1 -name main -execdir mv -- --a/../../../main $T/scratch/ \;"; denied "it runs in each match's directory"
  decide "find $LANE/build -exec rm -rf -- --x/../../out {} +"; denied "rm -r --x/../../out: outside the lane worktree"
  decide "find $LANE/build -execdir rm -rf -- {} +"; allowed
}

@test "find -exec cp/ln/install judges the command as run alone, a {} destination as each start (#468)" {
  mkdir -p "$HOME/.ssh" "$LANE/build" "$LANE/out" "$LANE/a/b/c"
  : >"$LANE/f"
  # Denied in a lane: the destination outside it, as the command alone is.
  decide "cp $LANE/build/x $HOME/.ssh/"; denied "cp $HOME/.ssh/: writes outside the lane worktree"
  decide "find $LANE/build -exec cp {} $HOME/.ssh/ \;"; denied "cp $HOME/.ssh/: writes outside the lane worktree"
  decide "find $LANE/build -exec ln -s {} $HOME/.ssh/x \;"; denied "outside the lane worktree"
  decide "find $LANE/build -exec gln -s {} $HOME/.ssh/x \;"; denied "outside the lane worktree"
  decide "find $LANE/build -exec install -t $HOME/.ssh {} +"; denied "install $HOME/.ssh: writes outside the lane worktree"
  # A {} destination writes into the matches: each start point is judged as the destination.
  decide "find $HOME/.ssh -exec cp $LANE/f {} \;"; denied "cp $HOME/.ssh: writes outside the lane worktree"
  decide "find $HOME/.ssh -exec cp -t {} $LANE/f \;"; denied "cp $HOME/.ssh: writes outside the lane worktree"
  decide "find $HOME/.ssh -name x -exec ln -sf $LANE/f {} \;"; denied "outside the lane worktree"
  # Under -execdir a relative destination runs from each match's directory (#467's rule).
  decide "find $LANE -mindepth 1 -maxdepth 1 -name main -execdir cp {} ../../../home/.ssh/ \;" "$LANE/a/b/c"; denied "find -execdir cp ../../../home/.ssh/: it runs in each match's directory"
  decide "find $LANE -mindepth 1 -maxdepth 1 -name main -execdir install -t../../../home/.ssh {} \;" "$LANE/a/b/c"; denied "it runs in each match's directory"
  # ln with one operand links into each match's directory under -execdir (review of #468).
  decide "find $HOME/.ssh/known_hosts -execdir ln -s $LANE/x/authorized_keys \;"; denied "ln with one operand links into each match's directory"
  decide "find $HOME/.ssh/known_hosts -execdir gln -sf -- $LANE/x/authorized_keys \;"; denied "ln with one operand links into each match's directory"
  decide "find $LANE/build -exec ln -s $LANE/x \;"; allowed
  decide "find $LANE/build -execdir ln -s $LANE/x $LANE/out/x \;"; allowed
  # The same decision as run alone: asked, not denied, outside a lane.
  decide "find $HOME/x -execdir cp {} ../.ssh/ \;" "$MAIN"; asked "find -execdir cp ../.ssh/: it runs in each match's directory"
  decide "find $LANE/build -exec cp {} $HOME/.ssh/ \;" "$MAIN"; allowed
  # Pins: destinations inside the lane.
  decide "find $LANE/build -exec cp {} $LANE/out/ \;"; allowed
  decide "find $LANE/build -exec ln -s {} $LANE/out/x \;"; allowed
  decide "find $LANE/build -exec install -t $LANE/out {} +"; allowed
  decide "find $LANE -name local.properties -exec cp /etc/hosts {} \;"; allowed
  decide "find $LANE/build -execdir install -m 644 {} $LANE/out/dest \;"; allowed
  decide "find $LANE/build -execdir install --mode 644 --target-directory $LANE/out {} +"; allowed
  decide "find $LANE/build -execdir cp --target-directory ../x {} +"; denied "it runs in each match's directory"
  decide "find $HOME/.ssh -exec cp --target-directory={} $LANE/f \;"; denied "writes outside the lane worktree"
  decide "find $LANE/build -execdir install -o root -g wheel -m644 -t$LANE/out {} \;"; allowed
  decide "find $LANE/build -execdir cp {} ./{}.bak \;"; allowed
  # Pin: find -exec rm/mv unchanged.
  decide "find $LANE -name x -exec mv {} $HOME/.ssh/ \;"; denied "mv $HOME/.ssh/: writes outside the lane worktree"
  decide "find $HOME/.ssh -exec rm {} +" "$MAIN"; denied "find -exec rm $HOME/.ssh/*: protected path $HOME/.ssh"
  decide "find $LANE -name x -exec rm {} \;"; allowed
}

@test "find -exec: a {} word with a suffix or prefix is read as each start and judged as a literal path (#527)" {
  mkdir -p "$HOME/.ssh" "$LANE/build" "$LANE/src/a" "$T/out"
  # hm stands in for a link to $HOME (the test's own temp $HOME, never the real one).
  ln -s "$HOME" "$LANE/hm"
  decide "find . -maxdepth 0 -exec rm -rf {}/hm/.ssh \;"; denied "rm -r ./hm/.ssh: protected path"
  decide "find . -maxdepth 0 -exec grm -rf ./{}/hm/.ssh {} +"; denied "rm -r ./hm/.ssh: protected path"
  decide "find . -maxdepth 0 -execdir rm -rf {}/hm/.ssh \;"; denied "protected path"
  decide "find . -maxdepth 0 -exec mv {}/hm/.ssh $LANE/build/ \;"; denied "mv source ./hm/.ssh: protected path"
  decide "find $LANE -maxdepth 0 -exec cp $LANE/build/x {}/hm/.ssh/ \;"; denied "writes outside the lane worktree"
  # Under -mindepth N >= 1 the start itself is no match: a name below it (START/MATCH) is read.
  decide "find . -mindepth 1 -exec rm -rf $T/out/{} \;"; denied "rm -r $T/out/./MATCH: outside the lane worktree"
  decide "find $LANE/src -mindepth 1 -exec rm -rf {}/build \;"; allowed
  # The match hm is that link itself (#541): {}/build through it is $HOME/build.
  decide "find $LANE -exec rm -rf {}/build \;"; denied "rm -r $LANE/hm/build: outside the lane worktree"
  # Pins: paths that stay in the lane; START itself is taken only by a {} or ./{} word.
  rm "$LANE/hm"
  decide "find $LANE -exec rm -rf {}/build \;"; allowed
  decide "find $LANE/src -exec mv {} {}.bak \;"; allowed
  decide "find $LANE/src -name '*.c' -exec cp {} {}.bak \;"; allowed
  decide "find $LANE/src -execdir rm -rf ./{}/build {} +"; allowed
  decide "find $LANE -exec rm -rf {}/build {} +"; denied "that is the lane worktree itself"
  decide "find $LANE -exec rm -rf build \;"; denied "that is the lane worktree itself"
  # At default depth a {} word is a match below the start too (START/MATCH): ../MATCH.bak.
  decide "find .. -exec cp x {}.bak \;"; denied "cp ../MATCH.bak: writes outside the lane worktree"
  decide "find .. -exec sh -c 'cp x \"\$1.bak\"' _ {} \;"; denied "cp $LANE/../MATCH.bak: writes outside the lane worktree"
  decide "find $LANE/src -exec sh -c 'cp x \"\$1.bak\"' _ {} \;"; allowed
  # {}/, {}// and {}/. are the match itself: rmdir and rm -d take the start as a bare {} does.
  decide "find $LANE -maxdepth 0 -exec rmdir {}/ \;"; denied "find -exec rmdir $LANE: that is the lane worktree itself"
  decide "find $LANE -maxdepth 0 -exec rm -d {}// \;"; denied "that is the lane worktree itself"
  decide "find $LANE -maxdepth 0 -exec rm --dir ./{}/. \;"; denied "that is the lane worktree itself"
  decide "find $LANE -exec rm --recursive {} +"; denied "find -exec rm $LANE: that is the lane worktree itself"
}

@test "find -exec: a symlink among the matches is judged as the path it is, through its target (#541)" {
  mkdir -p "$HOME/.ssh" "$LANE/d" "$LANE/src" "$LANE/many" "$T/bin"
  : >"$LANE/f"
  # hm, two levels down, stands in for a link to $HOME (the test's own temp $HOME).
  ln -s "$HOME" "$LANE/d/hm"
  decide "find . -name hm -exec rm -rf {}/.ssh \;"; denied "rm -r ./d/hm/.ssh: protected path"
  decide "find . -mindepth 1 -exec rm -rf {}/.ssh \;"; denied "protected path"
  decide "find $LANE -name hm -execdir rm -rf ./{}/.ssh \;"; denied "protected path"
  decide "find . -exec rm -rf {}/ \;"; denied "rm -r ./d/hm/: protected path"
  decide "find . -maxdepth 2 -exec rm -rf {}/x \;"; denied "rm -r ./d/hm/x: outside the lane worktree"
  decide "find . -name hm -exec mv {}/.ssh $LANE/src/ \;"; denied "mv source ./d/hm/.ssh: protected path"
  decide "find . -name hm -exec mv f {} \;"; denied "mv ./d/hm: writes outside the lane worktree"
  decide "find . -name hm -exec cp f {} \;"; denied "cp ./d/hm: writes outside the lane worktree"
  decide "find . -exec sh -c 'rm -rf \"\$1\"/.ssh' _ {} \;"; denied "rm -r ./d/hm/.ssh: protected path"
  # Under -L (or -follow) find walks into the link: any match may lie below its target.
  decide "find -L . -name id_rsa -exec rm {} \;"; denied "rm ./d/hm/MATCH: outside the lane worktree"
  decide "find . -follow -name id_rsa -delete"; denied "find -L -delete ./d/hm/*: protected path"
  decide "find -L . -exec sh -c 'rm \"\$1\"' _ {} \;"; denied "rm ./d/hm/MATCH: outside the lane worktree"
  # Pins: removing the link itself, the last of -L/-P, a scan bounded by -maxdepth/-mindepth, a
  # script that writes nothing, and the same commands once no link leads out.
  decide "find . -name hm -exec rm -f {} \;"; allowed
  decide "find -L -P . -name hm -exec rm {} \;"; allowed
  decide "find . -maxdepth 1 -exec rm -rf {}/.ssh \;"; allowed
  decide "find . -mindepth 3 -exec rm -rf {}/.ssh \;"; allowed
  decide "find . -exec sh -c 'grep x \"\$1\"' _ {} \;"; allowed
  # More links than the hook judges, a link it cannot spell, or a listing that fails: asked.
  for i in $(seq 17); do ln -s ../src "$LANE/many/l$i"; done
  decide "find many -exec rm -rf {}/x \;"; asked "more than 16 symlinks among the matches"
  decide "find many -exec sh -c 'rm -rf \"\$1\"/x' _ {} \;"; asked "more than 16 symlinks among the matches"
  decide "find -L many -name x -delete"; asked "find -L -delete: more than 16 symlinks"
  decide "find \$X -exec rm -rf {}/x \;" "$MAIN"; asked "cannot spell out the start \$X"
  rm -r "$LANE/many"
  ln -s ../src "$LANE/src/a b"
  decide "find src -exec rm -rf {}/x \;"; asked "cannot spell out the symlink src/a b plainly"
  rm "$LANE/src/a b"
  printf '#!/bin/sh\nexit 1\n' >"$T/bin/perl"
  chmod +x "$T/bin/perl"
  PATH="$T/bin:$PATH" decide "find src -exec rm -rf {}/x \;"; asked "could not list the symlinks below src in time"
  rm "$LANE/d/hm"
  ln -s ../src "$LANE/d/in"
  decide "find . -name hm -exec rm -rf {}/.ssh \;"; allowed
  decide "find $LANE -exec rm -rf {}/build \;"; allowed
  decide "find . -exec cp f {} \;"; allowed
}

@test "find -exec: a symlink start, a chain of links under -L, mv -t {} and an inner find are judged (#541)" {
  mkdir -p "$HOME/.ssh" "$LANE/src2" "$LANE/sub" "$LANE/d" "$T/scratch/tdir"
  : >"$LANE/f"
  # A start that is a symlink: find follows it under -H and -L, or spelled s2/ or s2/.
  ln -s src2 "$LANE/s2"
  ln -s "$HOME" "$LANE/src2/hm2"
  decide "find s2/ -name hm2 -exec rm -rf {}/.ssh \;"; denied "rm -r s2/hm2/.ssh: protected path"
  decide "find s2/. -name hm2 -exec rm -rf {}/.ssh \;"; denied "protected path"
  decide "find -H s2 -name hm2 -exec rm -rf {}/.ssh \;"; denied "rm -r s2/hm2/.ssh: protected path"
  decide "find -L s2 -name .ssh -exec rm -rf {} \;"; denied "rm -r s2/hm2/MATCH: outside the lane worktree"
  decide "find -H -P s2/ -exec mv f {} \;"; denied "mv s2/hm2: writes outside the lane worktree"
  # The start link itself is a match: {} is that link.
  ln -s "$HOME" "$LANE/hm"
  decide "find hm -exec mv f {} \;"; denied "mv hm: writes outside the lane worktree"
  rm "$LANE/hm"
  # Under -L find follows a chain: lane/sub/t -> a temp dir, whose hx -> $HOME.
  ln -s "$T/scratch/tdir" "$LANE/sub/t"
  ln -s "$HOME" "$T/scratch/tdir/hx"
  decide "find -L sub -name .ssh -exec rm -rf {} \;"; denied "rm -r sub/t/hx/MATCH: outside the lane worktree"
  decide "find -L sub -name .ssh -delete"; denied "find -L -delete sub/t/hx/*: protected path"
  decide "find -L sub -exec rm -rf {}/.ssh \;"; denied "rm -r sub/t/hx/.ssh: protected path"
  decide "find sub -follow -maxdepth 2 -exec rm -rf {}/.ssh \;"; denied "rm -r sub/t/hx/.ssh: protected path"
  # -maxdepth bounds the chain as find's depth does; a loop of links is asked.
  decide "find -L sub -maxdepth 1 -exec rm -rf {}/.ssh \;"; allowed
  rm "$T/scratch/tdir/hx"
  ln -s .. "$T/scratch/tdir/up"
  decide "find -L sub -exec rm -rf {}/x \;"; asked "more than 16 symlinks among the matches"
  rm "$T/scratch/tdir/up"
  # mv -t {} / --target-directory {} writes into each match, a symlink match included.
  ln -s "$HOME" "$LANE/d/hm"
  decide "find d -name hm -exec mv -t {} .bashrc \;"; denied "mv d/hm: writes outside the lane worktree"
  decide "find d -name hm -exec mv --target-directory {} f \;"; denied "mv d/hm: writes outside the lane worktree"
  decide "find d -name hm -exec mv --target-directory={} f \;"; denied "mv d/hm: writes outside the lane worktree"
  decide "find d -name hm -exec gmv -ft{} f \;"; denied "mv d/hm: writes outside the lane worktree"
  decide "find d -name hm -exec cp -t {} f \;"; denied "cp d/hm: writes outside the lane worktree"
  decide "find d -name hm -exec install --target-directory {} f \;"; denied "install d/hm: writes outside the lane worktree"
  decide "find d -name hm -exec ln -s -t {} f \;"; denied "outside the lane worktree"
  # A find inside sh -c deletes through the link too.
  decide "find d -name hm -exec sh -c 'find \"\$1\"/.ssh -delete' _ {} \;"; denied "find -delete d/hm/.ssh: protected path"
  decide "find d -name hm -exec sh -c 'find \"\$1\"/.ssh -exec rm {} +' _ {} \;"; denied "protected path"
  # The scan is listed once per find: a second -exec, or -delete after -L -exec, reuses it.
  decide "find d -exec cp f {}.bak \; -exec rm -rf {}/.ssh \;"; denied "rm -r d/hm/.ssh: protected path"
  decide "find -L d -name x -exec echo {} \; -exec rm {} \; -delete"; denied "d/hm"
  # Pins: a start link find does not follow (-P, no slash), links that stay in the lane, a read-only find.
  decide "find s2 -name hm2 -exec rm -rf {}/.ssh \;"; allowed
  decide "find d -name hm -exec sh -c 'find \"\$1\" -name x' _ {} \;"; allowed
  rm "$LANE/d/hm" "$LANE/src2/hm2"
  ln -s ../src2 "$LANE/d/in"
  decide "find d -name in -exec mv -t {} f \;"; allowed
  decide "find -L s2 sub -name x -exec rm -rf {} \;"; allowed
}

@test "find -exec: links shallower than -mindepth, find's own spelling of a link, -H -delete and mv -S (#541)" {
  mkdir -p "$HOME/.ssh" "$LANE/d" "$LANE/sub" "$LANE/ch1" "$LANE/ch2" "$LANE/rel/a/b" "$T/scratch/tdir"
  : >"$LANE/f"
  ln -s "$HOME" "$LANE/d/hm"
  # Under -L find walks through a link shallower than -mindepth: what lies below it is judged.
  ln -s "$T/scratch/tdir" "$LANE/sub/t"
  ln -s "$HOME" "$T/scratch/tdir/hx"
  decide "find -L sub -mindepth 3 -exec rm -rf {} \;"; denied "rm -r sub/t/hx/MATCH: outside the lane worktree"
  ln -s ../ch2 "$LANE/ch1/a"
  ln -s "$HOME" "$LANE/ch2/b"
  decide "find -L ch1 -mindepth 2 -maxdepth 2 -name b -exec rm -rf {}/.ssh \;"; denied "rm -r ch1/a/b/.ssh: protected path"
  ln -s ../../../d/hm "$LANE/rel/a/b/x"
  decide "find -L rel -mindepth 4 -name id -exec rm {} \;"; denied "rm rel/a/b/x/MATCH: outside the lane worktree"
  decide "find -L rel -mindepth 4 -name id -delete"; denied "find -L -delete rel/a/b/x/*: protected path"
  decide "find -P sub -mindepth 3 -exec rm -rf {} \;"; allowed
  # Each link is spelled as find yields it, so ./{} and "./\$1" read it from the cwd.
  decide "find d -name hm -exec rm -rf .//{}/.ssh \;"; denied "rm -r .//d/hm/.ssh: protected path"
  decide "find d -name hm -exec rm -rf ././{}/.ssh \;"; denied "rm -r ././d/hm/.ssh: protected path"
  decide "find d -name hm -exec sh -c 'rm -rf \"./\$1/.ssh\"' _ {} \;"; denied "rm -r ./d/hm/.ssh: protected path"
  decide "find d -name hm -exec sh -c 'rm -rf ./\"\$1\"/.ssh' _ {} \;"; denied "rm -r ./d/hm/.ssh: protected path"
  decide "find d -name hm -exec mv --target-directory=./{} f \;"; denied "mv ./d/hm: writes outside the lane worktree"
  decide "find d -name hm -exec mv -t./{} f \;"; denied "mv ./d/hm: writes outside the lane worktree"
  decide "find d -name hm -exec mv f --target-directory=./{} \;"; denied "mv ./d/hm: writes outside the lane worktree"
  decide "find d -name hm -exec cp -t./{} f \;"; denied "cp ./d/hm: writes outside the lane worktree"
  decide "find d -name hm -exec cp --target-directory=./{} f \;"; denied "cp ./d/hm: writes outside the lane worktree"
  decide "find d -name hm -exec install -t./{} f \;"; denied "install ./d/hm: writes outside the lane worktree"
  # -delete from a start that is a symlink find follows (-H, s2/, s2/.) deletes in its target.
  ln -s d/hm "$LANE/hmstart"
  decide "find -H hmstart -name id -delete"; denied "find -H -delete hmstart/*: protected path"
  decide "find -H hmstart -delete"; denied "find -H -delete hmstart/*: protected path"
  decide "find -H d/hm -name id -delete"; denied "find -H -delete d/hm/*: protected path"
  decide "find hmstart/. -name id -delete"; denied "find -H -delete hmstart/*: protected path"
  decide "find d -name hm -exec sh -c 'find -H \"\$1\" -name id -delete' _ {} \;"; denied "find -H -delete d/hm/*: protected path"
  decide "find -L hmstart -mindepth 1 -delete"; denied "find -L -delete hmstart/*: protected path"
  decide "find hmstart -name id -delete"; allowed
  # A script that writes (a redirect, cp, touch) through the match runs the symlink pass too.
  decide "find d -name hm -exec sh -c 'echo x > \"\$1\"/.bashrc' _ {} \;"; denied "redirect d/hm/.bashrc: writes outside the lane worktree"
  decide "find d -name hm -exec sh -c 'cp f \"\$1\"/' _ {} \;"; denied "cp d/hm/: writes outside the lane worktree"
  decide "find d -name hm -exec sh -c 'touch \"\$1\"/x' _ {} \;"; denied "touch d/hm/x: writes outside the lane worktree"
  # mv's -S / --suffix value is skipped: the -t after it names the destination.
  decide "find d -name hm -exec mv --suffix -t -t {} f \;"; denied "mv d/hm: writes outside the lane worktree"
  decide "find d -name hm -exec mv -S -t -t {} f \;"; denied "mv d/hm: writes outside the lane worktree"
  decide "find d -name hm -exec mv -bS .b -t {} f \;"; denied "mv d/hm: writes outside the lane worktree"
  rm "$LANE/d/hm"
  ln -s ../sub "$LANE/d/in"
  decide "find d -name in -exec mv --suffix -t -t {} f \;"; allowed
}

@test "a glob that matches nothing, or is quoted, is judged as the literal path the shell passes (#542)" {
  mkdir -p "$HOME/.ssh" "$LANE/[h]x" "$LANE/src"
  ln -s "$HOME" "$LANE/[h]x/l"
  decide "rm -rf \"$LANE/[h]x/l/.ssh\""; denied "rm -r $LANE/[h]x/l/.ssh (as the literal path): protected path"
  decide "rm -rf $LANE/[h]x/l/.ssh"; denied "(as the literal path): protected path"
  decide "rm -rf '[h]x/l/x'"; denied "(as the literal path): outside the lane worktree"
  decide "rm -f [h]x/l/.ssh/id?rsa"; denied "outside the lane worktree"
  decide "rm -rf \"$LANE/[h]x/l/\""; denied "protected path"
  # Pins: an unmatched glob in the lane, and the link itself.
  decide "rm -rf $LANE/[q]z/x $LANE/src/*.o"; allowed
  decide "rm -rf \"$LANE/[h]x/l\""; allowed
}

@test "find -exec: truncate, tee, dd, shred, rsync, git clean, an inner find and wrappers are judged as run alone (#566)" {
  mkdir -p "$HOME/.ssh" "$LANE/src" "$LANE/out"
  decide "find $HOME -exec truncate -s0 {} \;"; denied "truncate $HOME: writes outside the lane worktree"
  decide "find $HOME/.ssh -mindepth 1 -exec gtee {} \;"; denied "tee $HOME/.ssh/MATCH: writes outside the lane worktree"
  decide "find $HOME -exec dd if=/dev/zero of={} \;"; denied "dd $HOME: writes outside the lane worktree"
  decide "find $HOME -exec shred -u {} \;" "$MAIN"; denied "shred -u $HOME: protected path"
  decide "find src -maxdepth 0 -exec rsync -a --delete {}/ $HOME/ \;" "$MAIN"; denied "rsync --delete $HOME/*: protected path"
  decide "find $HOME -maxdepth 0 -exec git -C {} clean -fdx \;" "$MAIN"; denied "git clean $HOME/*: protected path"
  decide "find $LANE -name .git -execdir git clean -fdx \;"; denied "it cleans each match's directory"
  decide "find $HOME -exec perl -pi -e s/a/b/ {} \;"; denied "perl -i $HOME: writes outside the lane worktree"
  # A wrapper before the command, in any order: find -exec rm all the same.
  local w
  for w in 'nice' 'nice -n 5' 'nice -5' 'timeout 5' 'timeout -k 1 5' 'sudo' 'sudo -u root' 'doas -u root' \
    'command' 'nohup' 'time' 'caffeinate' 'stdbuf -o0' 'stdbuf -o 0' 'ionice -c 3' 'ionice -c3 env nice' 'env A=1 nohup' \
    'timeout --signal KILL 5' 'timeout -s KILL -k 1 5' 'nice --adjustment 5' 'nice --adjustment=5' 'sudo --user x' \
    'caffeinate -w 1' 'caffeinate -i' 'busybox' 'toybox' 'command -p' 'time -p' 'env -i FOO=x' 'arch -arm64' \
    'sandbox-exec -n no-network' 'chronic' 'sudo -- nice --' 'sudo -Eu x' 'time -o f' 'time -po f' 'arch -arch arm64' \
    'stdbuf --output L' 'ionice --class 3' 'nohup --' 'env -u X --' 'env A=1 -i' 'env --unset X B=2'; do
    decide "find $HOME/.ssh -exec $w rm {} +" "$MAIN"; denied "find -exec rm $HOME/.ssh/*: protected path"
  done
  decide "find $HOME -exec env -S 'nice rm' {} \;" "$MAIN"; asked "env -S"
  decide "find $HOME -exec env --split-string='nice rm' {} \;" "$MAIN"; asked "env --split-string="
  decide "find $HOME -exec nice env -C / rm {} \;" "$MAIN"; asked "env -C"
  # An option the hook does not know: asked outside a lane, denied in one (#566 review 2).
  decide "find $HOME/.ssh -exec sudo -X x rm {} +" "$MAIN"; asked "find -exec sudo -X: an option the hook does not know"
  decide "find $HOME/.ssh -exec nice --frob 5 rm {} +"; denied "find -exec nice --frob: an option the hook does not know"
  # A find run directly: its own starts and -delete, through a link among the matches too.
  decide "find src -maxdepth 0 -exec find ../home -delete \;"; denied "find -delete ../home: protected path $HOME"
  ln -s "$HOME" "$LANE/src/hm"
  decide "find src -name hm -exec find {}/ -delete \;"; denied "find -delete src/hm/: protected path"
  decide "find src -name hm -exec find {} -name x -exec rm -rf {}/x + \;"; denied "rm -r src/hm/x: outside the lane worktree"
  # Pins: the writers inside the lane, read-only commands, the link itself, and an inner -delete that
  # is not this find's (its start $HOME is no deletion).
  decide "find src -name hm -exec find {} -delete \;"; allowed
  decide "find $HOME -maxdepth 0 -exec find $LANE/out -name x -delete \;"; allowed
  rm "$LANE/src/hm"
  decide "find $LANE/src -exec truncate -s0 {} \;"; allowed
  decide "find $LANE/src -exec sudo rm -rf {}/build \;"; allowed
  decide "find $LANE/src -exec sed -n 1p {} \;"; allowed
  decide "find $LANE -maxdepth 0 -exec git -C {} clean -fdx \;"; allowed
  decide "find $LANE -name .git -execdir git status \;"; allowed
  decide "find src -execdir sed -n 1p {} \;"; allowed
  decide "find src -execdir tee ../../x {} \;"; denied "find -execdir tee ../../x: it runs in each match's directory"
  decide "find src -exec find {} -name x -print \;"; allowed
}

@test "find -delete and -exec rm judge a start find does not yield by what is below it; a cd through a link is followed (#566)" {
  mkdir -p "$HOME/.ssh" "$LANE/d"
  ln -s "$HOME" "$LANE/d/hm"
  decide "find . -name '*.orig' -delete"; allowed
  decide "find . -iname '*.ORIG' -type f -delete"; allowed
  decide "find . -type f,l -delete"; allowed
  decide "find . -mindepth 1 -delete"; allowed
  decide "find $LANE -name '*.orig' -exec rm -rf {} +"; allowed
  decide "find $LANE -name x -a -name y -exec mv {} $LANE/out/ \;"; allowed
  # The start may match: itself, as before.
  decide "find . -delete"; denied "find -delete .: that is the lane worktree itself"
  decide "find . -name '*' -delete"; denied "that is the lane worktree itself"
  decide "find $LANE -iname LANE -delete"; denied "that is the lane worktree itself"
  decide "find . -name '[.]' -delete"; denied "that is the lane worktree itself"
  decide "find . -name x -o -name y -delete"; denied "that is the lane worktree itself"
  decide "find . \\( -name x \\) -delete"; denied "that is the lane worktree itself"
  decide "find . -delete -name x"; denied "that is the lane worktree itself"
  decide "find . -type d -delete"; denied "that is the lane worktree itself"
  decide "find $LANE -exec rm -rf {} +"; denied "that is the lane worktree itself"
  # The shell's cwd after a cd through a link is the link's target.
  decide "cd d/hm && find . -name id -delete"; denied "find -delete ./*: protected path"
  decide "cd d/hm && find . -delete"; denied "find -delete .: protected path"
  decide "cd d/hm/.ssh && find .. -name id -delete"; denied "protected path"
  decide "cd d && find . -name id -delete"; allowed
}

@test "find's start relaxation: an operator after the first action, or a -name built from an expansion, judges the start itself (#566 review)" {
  # An -o, -or, comma, ! or parenthesis anywhere in find's own expression: a later branch can match
  # the start, and -delete empties it first and then removes it.
  decide "find $LANE -name '*.orig' -delete -o -delete"; denied "that is the lane worktree itself"
  decide "find $LANE -name x -exec rm -rf {} + -o -exec rm -rf {} +"; denied "that is the lane worktree itself"
  decide "find $LANE -name x -delete , -delete"; denied "that is the lane worktree itself"
  decide "find $LANE -type f -delete -or -delete"; denied "that is the lane worktree itself"
  decide "find $LANE -name x -delete -o ! -name y -delete"; denied "that is the lane worktree itself"
  decide "find $LANE -name x -delete -o \( -type d \) -delete"; denied "that is the lane worktree itself"
  decide "find ../lane -name x -delete -o -delete"; denied "find -delete ../lane: that is the lane worktree itself"
  mkdir -p "$LANE/src"
  decide "find src/.. -name x -delete -o -delete"; denied "find -delete src/..: that is the lane worktree itself"
  decide "find \$WAAAGH_LANE_TEMP -name x -delete -o -delete"; denied "find -delete"
  # A -name pattern holding $ or a backtick is an expansion the hook cannot read: it may be `*`.
  decide "find $LANE -name \"\$PAT\" -delete"; denied "that is the lane worktree itself"
  decide "find $LANE -name \"\${PAT}\" -delete"; denied "that is the lane worktree itself"
  decide "find $LANE -name \$(echo '*') -delete"; denied "that is the lane worktree itself"
  decide "find $LANE -name \`echo '*'\` -delete"; denied "that is the lane worktree itself"
  decide "find $LANE -iname \"x\$PAT\" -exec rm -rf {} +"; denied "that is the lane worktree itself"
  # -empty can match the start only when the lane is empty, but the hook does not prove it: still
  # the lane worktree itself (a known false denial; write -mindepth 1).
  decide "find . -empty -delete"; denied "that is the lane worktree itself"
  decide "find . -type d -empty -delete"; denied "that is the lane worktree itself"
  # Pins: a plain chain, an operator only inside an -exec'd command, and -mindepth 1.
  decide "find $LANE -name '*.orig' -delete"; allowed
  decide "find $LANE -name x -exec sh -c 'test -f \"\$1\" || true' _ {} \\; -delete"; allowed
  decide "find . -mindepth 1 -name x -delete -o -delete"; allowed
  decide "find . -mindepth 1 -type d -empty -delete"; allowed
}

@test "find's start relaxation: an unquoted * or any ? in a -name pattern is not trusted (#566 review 2)" {
  # The shell expands an unquoted glob against the cwd first: with a file named `l*` there, `l?`
  # reaches find as `l*`, which matches the lane itself.
  decide "touch 'l*' && find $LANE -name l? -delete"; denied "that is the lane worktree itself"
  decide "find $LANE -name ? -delete"; denied "that is the lane worktree itself"
  decide "find $LANE -name l* -delete"; denied "that is the lane worktree itself"
  decide "find $LANE -iname 'L?NE' -exec rm -rf {} +"; denied "that is the lane worktree itself"
  decide "find . -name x?y -delete"; denied "that is the lane worktree itself"
  # Brace expansion: {l..l}ane and {,lane} reach find as `lane` (#566 review 3).
  decide "find $LANE -name {l..l}ane -delete"; denied "that is the lane worktree itself"
  decide "find $LANE -name {,lane} -delete"; denied "that is the lane worktree itself"
  # Pins: a quoted or escaped * reaches find as written, and so does a quoted brace.
  decide "find $LANE -name '*.{c,h}' -delete"; allowed
  decide "find $LANE -name '*.orig' -delete"; allowed
  decide "find $LANE -name \"*.orig\" -delete"; allowed
  decide "find $LANE -name \\*.orig -delete"; allowed
}

@test "git clean: a git dir the hook cannot spell out or read is refused; --git-dir X, -C and a relative core.worktree (#566 review 2)" {
  mkdir -p "$T/other/repo" "$LANE/src"
  git -C "$T/other/repo" init -q
  git -C "$T/other/repo" config core.worktree "$T/other"
  local G="$T/other/repo/.git"
  decide "G=$G; GIT_DIR=\$G git clean -fdx"; denied "git clean (git dir \$G): a git dir the hook cannot spell out or read"
  decide "GIT_DIR=\$G git clean -fdx"; denied "a git dir the hook cannot spell out or read"
  decide "git --git-dir=\"\$G\" clean -fdx"; denied "a git dir the hook cannot spell out or read"
  decide "env GIT_DIR=\$G git clean -fd"; denied "a git dir the hook cannot spell out or read"
  decide "GIT_DIR=\$G git clean -fdx" "$MAIN"; asked "a git dir the hook cannot spell out or read"
  # A config written earlier on the same line does not exist yet when the hook reads it.
  decide "git init -q newr && git -C newr config core.worktree $T/other && GIT_DIR=newr/.git git clean -fdx"; denied "git clean (git dir newr/.git)"
  # --git-dir as two words; a git dir relative to -C; a core.worktree relative to the git dir.
  decide "git --git-dir $G clean -fdx"; denied "git clean $T/other/*: outside the lane worktree"
  decide "git -C $T/other --git-dir=repo/.git clean -fd"; denied "git clean $T/other/*: outside the lane worktree"
  git init -q "$LANE/src/r2"
  git -C "$LANE/src/r2" config core.worktree "$T/other"
  decide "git -C src --git-dir r2/.git clean -fd"; denied "git clean $T/other/*: outside the lane worktree"
  git -C "$T/other/repo" config core.worktree ../..
  decide "GIT_DIR=$G git clean -fd"; denied "outside the lane worktree"
  # A config git cannot parse, a gitfile instead of a git dir, an unreadable config (#566 review 3).
  mkdir -p "$T/bad"; printf '[core\n' >"$T/bad/config"
  decide "GIT_DIR=$T/bad git clean -fdx"; denied "a git dir the hook cannot spell out or read"
  printf 'gitdir: %s\n' "$T/bad" >"$T/gitfile"
  decide "GIT_DIR=$T/gitfile git clean -fdx"; denied "a git dir the hook cannot spell out or read"
  mkdir -p "$T/locked"; : >"$T/locked/config"; chmod 000 "$T/locked/config"
  decide "GIT_DIR=$T/locked git clean -fdx"; denied "a git dir the hook cannot spell out or read"
  chmod 644 "$T/locked/config"
  # Pins: a dry run, a git dir with no core.worktree (the cwd), and an explicit work tree.
  decide "GIT_DIR=\$G git clean -n"; allowed
  decide "GIT_DIR=$MAIN/.git git clean -fdx"; allowed
  decide "GIT_DIR=\$G git --work-tree=src clean -fdx"; allowed
}

@test "git clean with GIT_WORK_TREE or GIT_DIR set for the command cleans there (#566 review)" {
  mkdir -p "$T/other/repo" "$LANE/src"
  git -C "$T/other/repo" init -q
  git -C "$T/other/repo" config core.worktree "$T/other"
  decide "GIT_WORK_TREE=$T/other git clean -fdx"; denied "git clean $T/other/*: outside the lane worktree"
  decide "env GIT_WORK_TREE=$T/other git clean -fdx"; denied "git clean $T/other/*: outside the lane worktree"
  decide "env -i GIT_DIR=x GIT_WORK_TREE=$HOME git clean -fd" "$MAIN"; denied "git clean $HOME/*: protected path"
  decide "GIT_WORK_TREE=../../main git -C src clean -fdx -- x"; denied "outside the lane worktree"
  # A git dir whose config sets core.worktree cleans that work tree.
  decide "GIT_DIR=$T/other/repo/.git git clean -fdx"; denied "git clean $T/other/*: outside the lane worktree"
  decide "git --git-dir=$T/other/repo/.git clean -fdx"; denied "git clean $T/other/*: outside the lane worktree"
  # Pins: a work tree inside the lane, --work-tree on the command line wins, and a dry run.
  decide "GIT_WORK_TREE=src git clean -fdx"; allowed
  decide "GIT_WORK_TREE=$T/other git --work-tree=src clean -fdx"; allowed
  decide "GIT_WORK_TREE=$T/other git clean -n"; allowed
}

@test "rmdir, shred, rsync --delete and git clean are judged as deletions; xargs hides their paths (#566)" {
  mkdir -p "$HOME/.ssh" "$LANE/src/a/b" "$LANE/out"
  decide "rmdir $HOME/.ssh"; denied "rmdir $HOME/.ssh: protected path"
  decide "rmdir ~" "$MAIN"; denied "rmdir ~: protected path $HOME"
  decide "rmdir -p ../home/.ssh/x"; denied "rmdir -p ../home: protected path $HOME"
  decide "grmdir -v --parents -- ../out//x"; denied "rmdir ../out//x: outside the lane worktree"
  decide "shred -u $HOME/.ssh/id"; denied "shred $HOME/.ssh/id: writes outside the lane worktree"
  decide "shred -n 3 ~ -u" "$MAIN"; denied "shred -u ~: protected path $HOME"
  decide "rsync -a --delete src/ $HOME/" "$MAIN"; denied "rsync --delete $HOME/*: protected path"
  decide "rsync -a --delete-after src/ ../main/"; denied "rsync --delete ../main/*: outside the lane worktree"
  decide "git -C $HOME clean -fdx" "$MAIN"; denied "git clean $HOME/*: protected path"
  decide "git --work-tree=$HOME clean -fd" "$MAIN"; denied "git clean $HOME/*: protected path"
  decide "cd ~ && git clean -fdx" "$MAIN"; denied "git clean ./*: protected path $HOME"
  decide "git -C src clean -fd -- $HOME/.ssh"; denied "git clean $HOME/.ssh: protected path"
  decide "git --no-pager -C .. -C main clean --force -d"; denied "git clean ../main/*: outside the lane worktree"
  # Pins: inside the lane, dry runs, remote destinations and other subcommands.
  decide "rmdir --parents src/a/b"; allowed
  decide "shred -fzu --iterations 3 src/x"; allowed
  decide "rsync -a --del src/ out/"; allowed
  decide "rsync -a --delete src/ host:/x/ && rsync -a --delete src/ rsync://h/m/ && rsync --delete src/ h::m/"; allowed
  decide "git clean -fdx -e build"; allowed
  decide "git -c core.x=y clean -fdxebuild src"; allowed
  decide "git -C $HOME clean -ndx" "$MAIN"; allowed
  decide "git -C $HOME clean --dry-run -e '*.o' --exclude x -fd" "$MAIN"; allowed
  decide "git -C $HOME status" "$MAIN"; allowed
  decide "git -C $HOME" "$MAIN"; allowed
  # Under xargs the paths come from its input.
  decide "cat l | xargs rmdir" "$MAIN"; asked "xargs rmdir: it deletes the paths read from its input"
  decide "cat l | xargs shred -u"; denied "xargs shred"
  decide "cat l | xargs rsync -a --delete src/"; denied "xargs rsync --delete"
  decide "cat l | xargs truncate -s0"; denied "xargs truncate: it writes the paths read from its input"
  decide "cat l | xargs -I{} sh -c 'rm -rf {}'"; denied "xargs sh -c: its script deletes or moves the paths"
  decide "cat l | xargs -I % bash -c 'mv % out/'" "$MAIN"; asked "xargs bash -c"
  decide "cat l | xargs -J % sh -c 'rm \$0'"; denied "xargs sh -c"
  decide "cat l | xargs -i sh -c 'rm {}'"; denied "xargs sh -c"
  decide "cat l | xargs -I{} sh -c 'rm -rf src/x; echo {}'"; denied "xargs sh -c"
  # Pins: a script that deletes nothing it is handed, writes outside a lane.
  decide "cat l | xargs sh -c 'grep x \"\$1\"' _"; allowed
  decide "cat l | xargs sh -c 'rm -rf build'"; allowed
  decide "cat l | xargs tee" "$MAIN"; allowed
}

@test "xargs sh -c: a write or deletion through xargs's input in the script is judged (#580)" {
  mkdir -p "$LANE/out"
  decide "cat l | xargs -I{} sh -c 'find {} -delete'"; denied "find -delete /XARGS-INPUT: it deletes the paths read from xargs's input"
  decide "cat l | xargs -I{} sh -c 'find {} -delete'" "$MAIN"; asked "find -delete /XARGS-INPUT"
  decide "cat l | xargs sh -c 'cd \"\$1\" && find . -delete' _"; denied "it deletes the paths read from xargs's input"
  decide "cat l | xargs sh -c 'truncate -s0 \"\$1\"' _"; denied "truncate /XARGS-INPUT: it writes the paths read from xargs's input"
  decide "cat l | xargs sh -c 'truncate -s0 \"\${1}\" \"\$@\"' _"; denied "truncate /XARGS-INPUT"
  # The input inside a longer word, in a script that may write, is refused (#580 review).
  decide "cat l | xargs -I{} sh -c 'cp x {}.bak'"; denied "xargs's input inside a longer word"
  decide "cat l | xargs --replace={} sh -c 'cp x {}'"; denied "cp /XARGS-INPUT"
  decide "cat l | xargs --replace sh -c 'cp x {}'"; denied "cp /XARGS-INPUT"
  decide "cat l | xargs -i sh -c 'cp x {}'"; denied "cp /XARGS-INPUT"
  decide "cat l | xargs -iFF sh -c 'cp x FF'"; denied "cp /XARGS-INPUT"
  decide "cat l | xargs -I '%' sh -c 'tee %'"; denied "tee /XARGS-INPUT"
  # A replace string that could be part of the script's own words, or the input passed on through
  # another expansion, is refused unjudged.
  decide "cat l | xargs -I f sh -c 'cp x f'"; denied "xargs -I f sh -c: the hook cannot tell the replace string"
  decide "cat l | xargs sh -c 'for f in \"\$@\"; do cp x \"\$f\"; done' _"; denied "passes xargs's input on through an expansion"
  decide "cat l | xargs sh -c 'cp x \"\${1%.c}\"' _" "$MAIN"; asked "passes xargs's input on through an expansion"
  # Pins: writes are allowed outside a lane (as xargs tee), the input only read, writes that do not
  # reach it, and a script that does not name it.
  decide "cat l | xargs sh -c 'truncate -s0 \"\$1\"' _" "$MAIN"; allowed
  decide "cat l | xargs -I{} sh -c 'cp {} out/'"; allowed
  decide "cat l | xargs sh -c 'echo \$HOME; cp \"\$1\" out/' _"; allowed
  decide "cat l | xargs sh -c 'echo \"\$1\" > out/list.txt' _"; allowed
  decide "cat l | xargs -I{} sh -c 'find {} -name x -print'"; allowed
  decide "cat l | xargs -I f sh -c 'echo \$1 >/dev/null' _"; allowed
  decide "cat l | xargs sh -c 'truncate -s0 out/x'"; allowed
}

@test "git clean: a pathspec naming the lane root cleans below it; exported GIT_WORK_TREE / GIT_DIR earlier on the line (#580)" {
  mkdir -p "$T/other/repo" "$LANE/src"
  git -C "$T/other/repo" init -q
  git -C "$T/other/repo" config core.worktree "$T/other"
  # `-- ..` from src is the lane root: git cleans what is below it, never the root.
  decide "git -C src clean -fdx -- .."; allowed
  decide "git clean -fdx -- ."; allowed
  decide "git clean -fdx -- $LANE"; allowed
  decide "git -C src clean -fdx -- ../../main"; denied "git clean src/../../main: outside the lane worktree"
  decide "git -C src clean -fdx -- ../.."; denied "git clean src/../..: protected path $HOME"
  # An earlier export or assignment, in sh -c or eval too: judged, and so is the command without it.
  decide "export GIT_WORK_TREE=$T/other; git clean -fdx"; denied "git clean $T/other/*: outside the lane worktree"
  decide "GIT_WORK_TREE=$T/other; git clean -fd"; denied "git clean $T/other/*"
  decide "sh -c 'export GIT_WORK_TREE=$T/other; git clean -fd'"; denied "git clean $T/other/*"
  decide "eval 'export GIT_DIR=$T/other/repo/.git'; git clean -fd"; denied "git clean $T/other/*"
  decide "declare -x GIT_DIR=$T/other/repo/.git; git -C src clean -fd"; denied "git clean $T/other/*"
  decide "export GIT_WORK_TREE=\$HOME; git clean -fdx" "$MAIN"; denied "git clean \$HOME/*: protected path $HOME"
  # A value the hook cannot spell out or follow is refused.
  decide "export GIT_WORK_TREE=\$X; git clean -fdx"; denied "git clean (earlier GIT_WORK_TREE=\$X): a work tree the hook cannot spell out"
  decide "export GIT_DIR=\$X; git clean -fdx" "$MAIN"; asked "git clean (git dir \$X): a git dir the hook cannot spell out or read"
  decide "read GIT_DIR; git clean -fdx"; denied "git clean (earlier read GIT_DIR): a GIT_WORK_TREE or GIT_DIR the hook cannot follow"
  decide "GIT_WORK_TREE+=/x; git clean -fdx"; denied "earlier GIT_WORK_TREE+=/x"
  # Pins: an earlier value inside the lane, one set for the command or --work-tree wins, a dry
  # run, an export or unset with no value, and a later export.
  decide "export GIT_WORK_TREE=src; git clean -fdx"; allowed
  decide "export GIT_WORK_TREE=$T/other; GIT_WORK_TREE=src git clean -fdx"; allowed
  decide "export GIT_WORK_TREE=$T/other; git --work-tree=src clean -fdx"; allowed
  decide "export GIT_WORK_TREE=$T/other; git clean -n"; allowed
  decide "export GIT_DIR; unset GIT_WORK_TREE; git clean -fdx"; allowed
  decide "git clean -fdx; export GIT_WORK_TREE=$T/other"; allowed
}

@test "git clean: a gitfile is followed one hop; GIT_DIR=.git in a lane worktree cleans the lane (#580)" {
  mkdir -p "$T/other/repo" "$LANE/src"
  git -C "$T/other/repo" init -q
  git -C "$T/other/repo" config core.worktree "$T/other"
  printf 'gitdir: %s\n' "$T/other/repo/.git" >"$T/gitfile"
  decide "GIT_DIR=$T/gitfile git clean -fdx"; denied "git clean $T/other/*: outside the lane worktree"
  # A relative gitdir: line, from the gitfile's directory.
  mkdir -p "$T/g2"; printf 'gitdir: ../other/repo/.git\n' >"$T/g2/gf"
  decide "git --git-dir=$T/g2/gf clean -fd"; denied "git clean $T/other/*"
  # A gitfile to a gitfile, one that is no gitfile, an unreadable one, a commondir's config that
  # cannot be read: refused.
  printf 'gitdir: %s\n' "$T/gitfile" >"$T/gf2"
  decide "GIT_DIR=$T/gf2 git clean -fdx"; denied "git clean (git dir $T/gf2): a git dir the hook cannot spell out or read"
  printf 'nonsense\n' >"$T/gf3"
  decide "GIT_DIR=$T/gf3 git clean -fdx"; denied "a git dir the hook cannot spell out or read"
  : >"$T/gf4"; chmod 000 "$T/gf4"
  decide "GIT_DIR=$T/gf4 git clean -fdx"; denied "a git dir the hook cannot spell out or read"
  chmod 644 "$T/gf4"
  mkdir -p "$T/wt1"; printf 'gone\n' >"$T/wt1/commondir"
  decide "GIT_DIR=$T/wt1 git clean -fdx"; denied "a git dir the hook cannot spell out or read"
  : >"$T/wt2"; mkdir -p "$T/wt3"
  chmod 000 "$T/wt2"
  printf '%s\n' "$T/wt2" >"$T/wt3/commondir"
  decide "GIT_DIR=$T/wt3 git clean -fdx"; denied "a git dir the hook cannot spell out or read"
  chmod 644 "$T/wt2"
  # A linked worktree's git dir: its commondir's config, and config.worktree too.
  local wg="$MAIN/.git/worktrees/lane"
  git -C "$T/other/repo" config core.worktree "$T/other"
  printf '[core]\n\tworktree = %s\n' "$T/other" >"$wg/config.worktree"
  decide "GIT_DIR=.git git clean -fdx"; denied "git clean $T/other/*: outside the lane worktree"
  rm "$wg/config.worktree"
  git -C "$MAIN" config core.worktree "$T/other"
  decide "GIT_DIR=$LANE/.git git -C src clean -fdx"; denied "git clean $T/other/*"
  git -C "$MAIN" config --unset core.worktree
  # Pins: the lane's own gitfile, from the lane or below it, names no core.worktree: the cwd.
  decide "GIT_DIR=.git git clean -fdx"; allowed
  decide "GIT_DIR=../.git git -C src clean -fdx"; allowed
  decide "git --git-dir=$LANE/.git clean -fd"; allowed
}

@test "wrappers: --help and --version run nothing; time -o F writes F (#580)" {
  mkdir -p "$HOME/.ssh" "$LANE/out"
  # Pins: help and version, at the top level, after xargs and under find -exec.
  local w
  for w in 'timeout --help' 'nice --version' 'env --help' 'sudo --help' 'time --version' 'stdbuf --help rm -rf ~'; do
    decide "$w"; allowed
  done
  decide "cat l | xargs nice --help"; allowed
  decide "find $HOME/.ssh -exec timeout --help rm {} +"; allowed
  # time -o F, -oF, a cluster, --output=F and --output F: F is a write.
  for w in "time -o $HOME/t" "time -o$HOME/t" "time -po $HOME/t" "time --output=$HOME/t" "time --output $HOME/t"; do
    decide "$w ls"; denied "time -o $HOME/t: writes outside the lane worktree"
  done
  decide "cat l | xargs time -o $HOME/t ls"; denied "time -o $HOME/t"
  decide "find . -exec time -o $HOME/t ls \;"; denied "find -exec time -o $HOME/t: writes outside the lane worktree"
  decide "find . -exec time -o {}.t ls \;"; denied "find -exec time -o {}.t: it writes a file named from each match"
  decide "find . -execdir time -o t ls \;" "$MAIN"; asked "find -execdir time -o t"
  # Pins: inside the lane, outside a lane, and an unknown option still fails closed.
  decide "time -o out/t ls"; allowed
  decide "time -o $HOME/t ls" "$MAIN"; allowed
  decide "find . -exec time -o out/t ls \;"; allowed
  decide "timeout --frob 5 ls"; denied "timeout --frob: an option the hook does not know"
}

@test "find -empty -delete stays the start itself: the lane is empty only when nothing is below it (#580)" {
  decide "find . -empty -delete"; denied "find -delete .: that is the lane worktree itself"
  decide "find . -type d -empty -delete"; denied "that is the lane worktree itself"
  decide "find $LANE -empty -delete" "$LANE"; denied "that is the lane worktree itself"
  # Pins: -mindepth 1 leaves the start alone.
  decide "find . -mindepth 1 -empty -delete"; allowed
  decide "find . -mindepth 1 -type d -empty -delete"; allowed
}

@test "find -exec sh -c: discarded output and sed -n are no writes; links a command earlier in the line brings in are asked (#566)" {
  mkdir -p "$LANE/many" "$LANE/src" "$LANE/d2"
  local i
  for i in $(seq 17); do ln -s ../src "$LANE/many/l$i"; done
  decide "find many -exec sh -c 'grep x \"\$1\" >/dev/null 2>&1' _ {} \;"; allowed
  decide "find many -exec sh -c 'sed -n 1p \"\$1\" >&2' _ {} \;"; allowed
  decide "find many -exec sh -c 'cat \"\$1\" 2> /dev/stderr 1>&2 &>/dev/null' _ {} \;"; allowed
  decide "find many -exec sh -c 'grep x \"\$1\"' _ {} \;"; allowed
  decide "find many -exec sh -c 'sed -i s/a/b/ \"\$1\"' _ {} \;"; asked "more than 16 symlinks"
  decide "find many -exec sh -c 'sed -n -e p --in-place \"\$1\"' _ {} \;"; asked "more than 16 symlinks"
  decide "find many -exec sh -c 'perl -pi -e s/a/b/ \"\$1\"' _ {} \;"; asked "more than 16 symlinks"
  decide "find many -exec sh -c 'grep x \"\$1\" > out.txt' _ {} \;"; asked "more than 16 symlinks"
  decide "find many -exec sh -c 'grep x \"\$1\" >/dev/null >>log.txt' _ {} \;"; asked "more than 16 symlinks"
  decide "find many -exec sh -c 'shred \"\$1\"' _ {} \;"; asked "more than 16 symlinks"
  rm -r "$LANE/many"
  # The scan lists the tree before the command runs: a link brought in earlier in the line is asked.
  decide "cp -RP $T/x d2 && find d2 -exec rm -rf {}/y \;"; asked "cp -RP earlier in this command may make symlinks"
  decide "git checkout x && find src -exec sh -c 'rm -rf \"\$1\"/y' _ {} \;"; asked "git earlier in this command"
  decide "tar xf a.tar && find src -exec truncate -s0 {} \;"; asked "tar earlier in this command"
  # Pins: a cp that copies no link, a link maker after the find or inside its own command.
  decide "cp f g && git status && find src -exec rm -rf {}/y \;"; allowed
  decide "find src -exec rm -rf {}/y \; && mv a b"; allowed
  decide "find src -exec cp -R {} {}.bak \; -exec rm -rf {}/y \;"; allowed
}

@test "find -exec leftovers: option values, install -d, --target prefixes, env and sh -c (#515)" {
  mkdir -p "$HOME/.ssh" "$LANE/build" "$LANE/out"
  : >"$LANE/f"
  # The separate value of a BSD install option, or of a shortened GNU long option, is no path under
  # -execdir, as it is no path alone.
  decide "install -B .bak $LANE/build/x $LANE/out/"; allowed
  decide "find $LANE/build -execdir install -B .bak {} $LANE/out/ \;"; allowed
  decide "find $LANE/build -execdir install -f uchg -h sha256 -N db -T t -l h -M log -o root {} $LANE/out/ \;"; allowed
  decide "find $LANE/build -execdir cp --suf .bak {} $LANE/out/ \;"; allowed
  decide "find $LANE/build -execdir install --mo 644 --own root {} $LANE/out/ \;"; allowed
  decide "find $LANE/build -execdir install --mode=644 {} $LANE/out/ \;"; allowed
  decide "find $LANE/build -execdir install -B ../x {} ../out/ \;"; denied "find -execdir install ../out/: it runs in each match's directory"
  # install -d (--directory, or a prefix) makes every operand a directory: each one is judged.
  decide "install -d $HOME/.ssh/x $LANE/y"; denied "install -d $HOME/.ssh/x: writes outside the lane worktree"
  decide "install -dm 755 $LANE/a $HOME/.ssh/b"; denied "install -d $HOME/.ssh/b: writes outside the lane worktree"
  decide "install --dir $HOME/.ssh/x $LANE/y"; denied "install -d $HOME/.ssh/x"
  decide "install -d -D $HOME/.ssh/x $LANE/y"; denied "install -d $HOME/.ssh/x"
  decide "install -d $LANE/a $LANE/b"; allowed
  decide "find $LANE/build -exec install -d $HOME/.ssh/x {} \;"; denied "install -d $HOME/.ssh/x"
  decide "find $HOME/.ssh -exec install -d {}/x \;"; denied "install -d $HOME/.ssh/x: writes outside the lane worktree"
  decide "find $LANE/build -execdir install -d -T ../x {} \;"; denied "find -execdir install ../x: it runs in each match's directory"
  decide "find $LANE/build -exec install -d {}/x $LANE/out/y \;"; allowed
  # A prefix of --target-directory is the target directory, alone and under find.
  decide "cp --target $HOME/.ssh $LANE/f"; denied "cp $HOME/.ssh: writes outside the lane worktree"
  decide "cp --targ=$HOME/.ssh $LANE/f"; denied "cp $HOME/.ssh: writes outside the lane worktree"
  decide "mv --target-dir $HOME/.ssh $LANE/f"; denied "mv $HOME/.ssh: writes outside the lane worktree"
  decide "ln -s --target $HOME/.ssh $LANE/f"; denied "outside the lane worktree"
  decide "find $HOME/.ssh -exec cp --target {} $LANE/f \;"; denied "cp $HOME/.ssh: writes outside the lane worktree"
  decide "cp --target $LANE/out $LANE/f"; allowed
  # A prefix of several options is no option: the tool refuses it and runs nothing.
  decide "cp --s $LANE/f $LANE/out/"; allowed
  # env: its options and assignments are skipped; the command it runs is the -exec'd command.
  decide "find $LANE -exec env cp {} $HOME/.ssh/ \;"; denied "cp $HOME/.ssh/: writes outside the lane worktree"
  decide "find $LANE -exec /usr/bin/env -i -u X FOO=1 cp {} $HOME/.ssh/ \;"; denied "cp $HOME/.ssh/"
  decide "find $LANE -exec env --unset X -- rm -rf {} +"; denied "that is the lane worktree itself"
  decide "find $LANE -exec env -iu X rm -rf {} +"; denied "that is the lane worktree itself"
  decide "find $LANE -exec env FOO=1 cp {} $LANE/out/ \;"; allowed
  decide "find $LANE -exec env - --unset=X --debug -uY cp {} $HOME/.ssh/ \;"; denied "cp $HOME/.ssh/"
  decide "find $LANE -exec env -S 'cp x y' \;"; asked "find -exec env -S: the hook cannot judge"
  decide "find $LANE -exec env -iC /tmp cp {} x \;"; asked "find -exec env -iC"
  decide "find $LANE -exec env --chdir=/tmp cp {} x \;"; asked "find -exec env --chdir=/tmp"
  # sh -c SCRIPT: judged as alone, a match ({}, or $N holding {}) read as each start point.
  decide "find $LANE -exec sh -c 'cp \"\$1\" ~/.ssh/' _ {} \;"; denied "cp ~/.ssh/: writes outside the lane worktree"
  decide "find $LANE -exec bash -c 'cp {} ~/.ssh/' \;"; denied "cp ~/.ssh/"
  decide "find $LANE -exec env FOO=1 zsh -ec 'cp \"\$2\" ~/.ssh' _ x {} \;"; denied "cp ~/.ssh"
  decide "find $HOME/.ssh -exec sh -c 'cp $LANE/f \"\${1}\"' _ {} \;"; denied "cp $HOME/.ssh: writes outside the lane worktree"
  decide "find $HOME/.ssh -exec dash -c 'cp $LANE/f \"\$0\"' {} \;"; denied "cp $HOME/.ssh"
  decide "find $HOME/.ssh -exec sh -c 'cp $LANE/f \"\$@\"' _ {} +"; denied "cp $HOME/.ssh"
  decide "find $LANE -exec sh -c 'rm -rf \"\$1\"' _ {} \;"; denied "rm -r $LANE: that is the lane worktree itself"
  decide "find $HOME -mindepth 1 -exec sh -c 'rm -rf \"\$1\"' _ {} +" "$MAIN"; denied "find -exec sh -c $HOME/*: protected path"
  decide "find $LANE/build -execdir sh -c 'cp \"\$1\" ../../x' _ {} \;"; denied "cp ../../x: the working directory is unknown after find -execdir"
  decide "find $LANE/build -exec sh -c 'cp \"\$1\" {}/../../x' _ {} \;"; denied "outside the lane worktree"
  decide "find $LANE/build -exec sh -c 'cp \"\$1\" ~/.ssh' _ {}/../x \;"; denied "a {} word with a .. part"
  decide "find $LANE/build -execdir sh -c 'cp \"\$1\" ~/.ssh' _ .{} \;"; denied "{} not at the start of the word"
  decide "find $LANE -exec sh -c 'rm -rf ~/.ssh' \;"; denied "protected path"
  # What the hook cannot follow is asked, never allowed in silence.
  decide "find $HOME/.ssh -exec sh -c 'for f; do cp $LANE/f \"\$f\"; done' sh {} +"; asked "find -exec sh -c: it passes a match on through an expansion"
  decide "find $LANE -exec sh -c 'mv \"\$1\" \"\${1%.c}.o\"' _ {} \;"; asked "an expansion the hook cannot follow"
  decide "find $LANE -exec sh -c 'shift; cp x \"\$1\"' _ a {} \;"; asked "shift or set renumbers"
  decide "find $LANE -exec sh -c 'set -- x; cp x \"\$1\"' _ {} \;"; asked "shift or set renumbers"
  decide "find $LANE -exec sh -c 'cp \"\$@\" $LANE/out/' _ {} {}.b +"; asked "\$@ holds several arguments"
  mkdir -p "$T/a b"
  decide "find '$T/a b' -exec sh -c 'cp x {}' \;"; asked "cannot spell out the start $T/a b plainly"
  decide "find '$T/a b' -exec sh -c 'cp x \"\$1\"' _ {} \;"; asked "cannot spell out the start $T/a b plainly"
  decide "find \$X -exec sh -c 'cp x \"\$1\"' _ {} \;"; asked "cannot spell out the start \$X"
  decide "cd \$X && find . -exec sh -c 'cp x \"\$1\"' _ {} \;"; asked "cannot spell out the start ."
  decide "find $LANE -exec sh -c 'cp x \"\$1\"' _ {}\\\$x \;"; asked "cannot spell out the match"
  # Review of #515. F1: GNU install's -D and -T are flags: a -t after them is still the target.
  decide "install -D -t $HOME/.ssh $LANE/f"; denied "install $HOME/.ssh: writes outside the lane worktree"
  decide "install -Dt $HOME/.ssh $LANE/f"; denied "install $HOME/.ssh: writes outside the lane worktree"
  decide "install -T -t $HOME/.ssh $LANE/f"; denied "install $HOME/.ssh"
  decide "install -D --target-directory $HOME/.ssh $LANE/f"; denied "install $HOME/.ssh"
  decide "find $LANE -exec install -D -t $HOME/.ssh {} \;"; denied "install $HOME/.ssh"
  decide "find $LANE/build -execdir install -Dt $HOME/.ssh {} +"; denied "install $HOME/.ssh"
  decide "install -D $LANE/f $LANE/out/g"; allowed
  # F2: a malformed -exec sh never stops the hook before its decision.
  decide "find $LANE -exec sh + \; ; rm -rf ~/.ssh"; denied "rm -r ~/.ssh: protected path"
  decide "find $LANE -exec env sh + + ; rm -rf ~/.ssh"; denied "rm -r ~/.ssh: protected path"
  # F3: find yields a start of . or .. itself, and a script can climb from it.
  decide "find . -maxdepth 0 -exec sh -c 'rm -rf \"\$1\"/../other' _ {} \;"; denied "rm -r $LANE/./../other: outside the lane worktree"
  decide "find $LANE/build/.. -exec sh -c 'cp x \"\$1\"/../y' _ {} \;"; denied "/../y: writes outside the lane worktree"
  decide "find . -maxdepth 0 -exec sh -c 'cd \"\$1\"; cd ..; rm -rf other' _ {} \;"; denied "rm -r other"
  decide "find . -type d -name build -exec sh -c 'rm -rf \"\$1\"' _ {} +"; allowed
  # Round 2: a start of . is itself too, whatever the script spells; only a whole rm/rmdir/mv/unlink
  # operand that is the match is read below it (those refuse .).
  mkdir -p "$T/other"
  ln -s "$HOME" "$LANE/hm"
  decide "find . -maxdepth 0 -exec sh -c 'rm -rf \"\$1\"/.\\./other' _ {} \;"; denied "rm -r $LANE/./../other: outside the lane worktree"
  decide "find . -maxdepth 0 -exec sh -c 'rm -rf \"\$1\"/\".\"./other' _ {} \;"; denied "rm -r $LANE/./../other"
  decide "find . -maxdepth 0 -exec sh -c 'cp x \"\$1\"/.\\./y' _ {} \;"; denied "/../y: writes outside the lane worktree"
  decide "find . -maxdepth 0 -exec sh -c 'rm -rf -- \"\$1\"/.?/other' _ {} \;"; denied "glob match $LANE/./../other"
  decide "find . -maxdepth 0 -exec sh -c 'rm -rf -- \"\$1\"/.[.]/other' _ {} \;"; denied "glob match $LANE/./../other"
  decide "rm -rf ./.?/other"; denied "glob match ./../other"
  decide "find . -maxdepth 0 -exec sh -c 'rm -rf \"\$1\"/hm/.ssh' _ {} \;"; denied "rm -r $LANE/./hm/.ssh: protected path"
  decide "find . -maxdepth 0 -exec sh -c 'cp x \"\$1\"/hm/.ssh/' _ {} \;"; denied "outside the lane worktree"
  decide "find . -exec sh -c 'rm -rf \"\${1}\"; mv {} $LANE/out; if true; then rmdir \"\$1\"; fi' _ {} \;"; allowed
  decide "find . -exec sh -c 'cd \"\$1\" && make' _ {} \;"; allowed
  # Round 3: the exemption is for an argument that is the match itself; {}/hm/.ssh is judged as is.
  decide "find . -maxdepth 0 -exec sh -c 'rm -rf \"\$1\"' _ {}/hm/.ssh \;"; denied "rm -r $LANE/./hm/.ssh: protected path"
  decide "find . -maxdepth 0 -exec sh -c 'rm -rf \"\$1\"' _ ./{}/hm/.ssh \;"; denied "protected path"
  decide "find . -maxdepth 0 -exec sh -c 'rm -rf \"\$0\"' {}/hm/.ssh \;"; denied "protected path"
  decide "find . -maxdepth 0 -exec sh -c 'rm -rf \$@' _ {}/hm/.ssh \;"; denied "protected path"
  decide "find . -exec sh -c 'rm -rf \"\$1\"' _ ./{} +"; allowed
  rm "$LANE/hm"
  # Round 3: a start of . keeps its last part: "$1.bak" is ./..bak in the lane, not <lane>.bak.
  decide "find . -name '*.kt' -exec sh -c 'cp \"\$1\" \"\$1.bak\"' _ {} \;"; allowed
  decide "find . -name '*.kt' -exec sh -c 'wc -l \"\$1\" > \"\$1.n\"' _ {} \;"; allowed
  decide "find . -name '*.json' -exec sh -c 'jq . \"\$1\" > \"\$1.tmp\" && mv \"\$1.tmp\" \"\$1\"' _ {} \;"; allowed
  decide "find $LANE/. -name x -exec sh -c 'cp \"\$1\" \"\$1.bak\"' _ {} \;"; allowed
  # Round 2: a long script is counted without a quadratic bash 3.2 substitution: decided fast.
  # Under bashcov (xtrace) every hook line is traced, and since #527 each start is judged twice:
  # half the script and twice the bound there keep the check (a quadratic count still blows it)
  # inside the hook's own deadline on a loaded runner (#548).
  local long="" t0 i n=200 cap=4
  if [[ ":${SHELLOPTS:-}:" == *:xtrace:* ]]; then n=100 cap=8; fi
  for i in $(seq "$n"); do long+="echo \"\$1\" aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa; "; done
  t0=$SECONDS
  decide "find . -exec sh -c '$long' _ {} \;"; allowed
  ((SECONDS - t0 < cap)) || { echo "a ${#long}-byte script took $((SECONDS - t0))s"; return 1; }
  # F4: the script follows the shell's options, `--` and -o OPT included, alone and under find.
  decide "bash -c -- 'rm -rf ~/.ssh'"; denied "rm -r ~/.ssh: protected path"
  decide "bash -O extglob -c 'rm -rf ~/.ssh'"; denied "rm -r ~/.ssh: protected path"
  decide "find $HOME/.ssh -exec sh -c -- 'rm -rf \"\$1\"' _ {} \;"; denied "protected path $HOME/.ssh"
  decide "find $LANE -exec sh -co errexit 'cp x ~/.ssh' \;"; denied "cp ~/.ssh: writes outside the lane worktree"
  decide "bash script.sh -c 'rm -rf ~/.ssh'"; allowed
  # F5: env applies NAME=VALUE words after its --.
  decide "find $LANE -exec env -- FOO=1 cp {} $HOME/.ssh/ \;"; denied "cp $HOME/.ssh/: writes outside the lane worktree"
  decide "find $LANE -exec env -i -- FOO=1 rm -rf $HOME/.ssh \;"; denied "protected path $HOME/.ssh"
  # Cost: too many start points times script commands is asked, not left to time out.
  local big="" starts="" i
  for i in $(seq 100); do big+="cp \"\$1\" $LANE/out/$i; "; done
  for i in $(seq 20); do starts+="$LANE/d$i "; done
  decide "find $starts -exec sh -c '$big' _ {} \;"; asked "20 start points times a script of 101 commands is too much to judge in time"
  # Pins: destinations inside the lane, and what sh -c alone allows.
  decide "find $LANE -exec sh -c 'cp \"\$1\" '$LANE'/out/' _ {} \;"; allowed
  decide "find $LANE/build -execdir sh -c 'set -e; cp \"\$1\" \"\$1.bak\" \"\$HOME/../lane/out\"; echo \$#' _ {} \;"; allowed
  decide "find $LANE -mindepth 1 -exec sh -c 'rm -rf \"\$1\"' _ {} \;"; allowed
  decide "find . -name x -exec bash -c 'rm -f \"\$0\"' {} \;"; allowed
  decide "find $LANE -exec sh -c 'cp \"\$1\" $LANE/out/ && echo \"\$2\"' _ {} lit \;"; allowed
  decide "find $LANE -exec sh x.sh {} \;"; allowed
  decide "find $LANE -exec sh -c 'cp \"\$1\" ~/.ssh/' _ {} \;" "$MAIN"; allowed
}

@test "rsync --remove-source-files judges its sources as mv does (#467)" {
  local src want
  mkdir -p "$HOME/.ssh" "$HOME/.gradle" "$T/plain/d"
  : >"$HOME/.gradle/gradle.properties"; : >"$T/plain/f"
  # Parity with mv, source by source, from the main checkout and a known lane.
  for cwd in "$MAIN" "$LANE"; do
    for src in "$HOME/.ssh" "$HOME/.gradle" "$HOME/.gradle/gradle.properties" "$T/plain/d" "$T/plain/f" \
      "$LANE/x" "$T/scratch/y"; do
      decide "mv $src $T/scratch/x" "$cwd"; want=$(verdict)
      decide "rsync -a --remove-source-files $src $T/scratch/x" "$cwd"
      [ "$(verdict)" = "$want" ] || { echo "$cwd: rsync $src is '$(verdict)', mv is '$want'"; return 1; }
    done
  done
  decide "rsync -a --remove-source-files $HOME/.gradle /tmp/x" "$MAIN"; denied "rsync --remove-source-files source $HOME/.gradle: protected path"
  decide "rsync -av --remove-source-files $T/plain/d/ $LANE/x"; denied "rsync --remove-source-files source $T/plain/d/: outside the lane worktree"
  # Pins: without the flag only the destination is judged; a remote source is not this machine's.
  decide "rsync -a $HOME/.gradle /tmp/x" "$MAIN"; allowed
  decide "rsync -a $T/plain/d $LANE/x"; allowed
  decide "rsync -a --remove-source-files host:$HOME/.ssh $LANE/x"; allowed
  decide "rsync -a --remove-source-files $LANE/out/ $T/scratch/x"; allowed
}

@test "protected and forbidden roots fold case on a case-insensitive filesystem; lane bounds do not (#467)" {
  mkdir -p "$HOME/.gradle" "$HOME/.ssh" "$T/forb/src"
  printf '%s\n' "$T/forb" >"$ORCHESTRATE_STATE_DIR/lane-forbidden"
  local UP_LANE UP_FORB
  UP_LANE="${LANE%/*}/LANE" UP_FORB="${T}/FORB"
  export WAAAGH_LANE_CASEFOLD=yes
  decide "rm -r $HOME/.GRADLE" "$MAIN"; denied "protected path $HOME/.gradle"
  decide "mv $HOME/.SSH /tmp/x" "$MAIN"; denied "protected path $HOME/.ssh"
  decide "rm $HOME/.Ssh" "$MAIN"; denied "protected path $HOME/.ssh"
  decide "find $HOME/.Gradle -name x -delete" "$MAIN"; denied "protected path $HOME/.gradle"
  decide_as agent-1 "echo x > $UP_FORB/src/f"; denied "orchestrator's checkout $T/forb"
  decide_as agent-1 "rm -rf $UP_FORB/src"; denied "orchestrator's checkout $T/forb"
  # The lane's own bounds stay exact: another case of its name is no lane path.
  decide "echo x > $UP_LANE/x"; denied "writes outside the lane worktree"
  decide "rm -rf $UP_LANE/build"; denied "outside the lane worktree"
  # Correctly-cased and unrelated paths are unaffected.
  decide "rm -rf $HOME/.gradle/caches/x/y" "$MAIN"; denied "protected path"
  decide "rm -rf $HOME/.GRADLEX/y" "$MAIN"; allowed
  decide "rm -f $HOME/.SSH/known_hosts.old" "$MAIN"; allowed
  decide "echo x > $LANE/x"; allowed
  # Off: the other case is another path, as before.
  export WAAAGH_LANE_CASEFOLD=no
  decide "rm -r $HOME/.GRADLE" "$MAIN"; allowed
  decide "mv $HOME/.SSH /tmp/x" "$MAIN"; allowed
  decide_as agent-1 "echo x > $UP_FORB/src/f"; denied "writes outside the lane worktree"
  decide "rm -r $HOME/.gradle" "$MAIN"; denied "protected path $HOME/.gradle"
}

@test "lanes.tsv rows: lane-claim's own rows, live statuses, CRLF, relative, ~, nested and top-level files" {
  git -C "$MAIN" worktree add -q "$T/owner" -b owner
  OWN="$T/owner" W="echo x > $HOME/.claude/notes.md" L="$ORCHESTRATE_STATE_DIR/o__r/lanes.tsv"
  rm -f "$L"
  # Relative rows resolve against the main checkout, where lane-claim.sh add runs.
  printf '.claude/x\tb\t1\tf\ta\tactive\n' >"$L"; decide "$W" "$OWN"; asked "no registered lane"
  printf '%s\tb\t1\tf\ta\tactive\n' "../owner" >"$L"; decide "$W" "$OWN"; denied "writes outside"
  # Any status lane-claim.sh still counts live is a known lane; only the ended ones are not.
  for st in pr-open running active; do
    printf '%s\tb\t1\tf\ta\t%s\n' "$OWN" "$st" >"$L"; decide "$W" "$OWN"; denied "writes outside"
  done
  for st in done merged closed abandoned; do
    printf '%s\tb\t1\tf\ta\t%s\n' "$OWN" "$st" >"$L"; decide "$W" "$OWN"; asked "no registered lane"
  done
  # Hand-edited rows: CRLF, trailing blanks, a trailing slash, a comment line.
  printf '# lanes\n%s\tb\t1\tf\ta\tactive\r\n' "$OWN" >"$L"; decide "$W" "$OWN"; denied "writes outside"
  printf '%s/\tb\t1\tf\ta\tactive  \n' "$OWN" >"$L"; decide "$W" "$OWN"; denied "writes outside"
  printf '# %s\tb\t1\tf\ta\tactive\n' "$OWN" >"$L"; decide "$W" "$OWN"; asked "no registered lane"
  # A ~ row, and a row for the worktree's parent or a directory inside it, err toward deny.
  mkdir -p "$HOME/wt"; git -C "$MAIN" worktree add -q "$HOME/wt/h" -b h
  printf '~/wt/h\tb\t1\tf\ta\tactive\n' >"$L"; decide "$W" "$HOME/wt/h"; denied "writes outside"
  printf '%s/sub\tb\t1\tf\ta\tactive\n' "$OWN" >"$L"; decide "$W" "$OWN"; denied "writes outside"
  # The state root's own lanes.tsv counts too.
  rm -f "$L"; printf '%s\tb\t1\tf\ta\tactive\n' "$OWN" >"$ORCHESTRATE_STATE_DIR/lanes.tsv"
  decide "$W" "$OWN"; denied "writes outside"
}

@test "the owner's worktree session: deleting its own worktree and globs ask; forbidden roots stay denied" {
  git -C "$MAIN" worktree add -q "$T/owner" -b owner
  OWN="$T/owner"
  decide "rm -rf $OWN" "$OWN"; asked "that is the lane worktree itself"
  decide "rm -rf $HOME/.claude/old*" "$OWN"; asked "outside the lane worktree"
  printf '%s\n' "$MAIN" >"$ORCHESTRATE_STATE_DIR/lane-forbidden"
  decide "echo x > $MAIN/README.md" "$OWN"; denied "orchestrator's checkout"
  decide "rm -rf $MAIN/src" "$OWN"; denied "orchestrator's checkout"
}

@test "destructive commands that are backgrounded or silenced are flagged for review" {
  decide "rm -rf build >/dev/null 2>&1"; asked "silenced destructive command"
  decide "rm -rf build &"; asked "backgrounded destructive command"
  decide 'kill $P 2>/dev/null'; asked "silenced"
  decide "rm -rf build"; allowed
  decide "ls >/dev/null 2>&1 &"; allowed
}

@test "a silenced kill from a pidfile the hook has read is not asked; a missing or malformed one is" {
  mkdir -p "$LANE/scratch/sub"
  echo 4242 >"$LANE/scratch/logpid.txt"; printf '11\n22\n' >"$LANE/scratch/two.pid"
  echo "pid 4242" >"$LANE/scratch/bad.pid"; : >"$LANE/scratch/empty.pid"
  decide 'kill $(cat scratch/logpid.txt) 2>/dev/null'; allowed
  decide 'kill -9 "$(<scratch/two.pid)" 2>/dev/null; ls'; allowed
  decide 'kill -s TERM `cat scratch/logpid.txt` $(cat scratch/two.pid) 2>/dev/null'; allowed
  decide 'kill $(cat scratch/logpid.txt 2>/dev/null) 2>/dev/null'; allowed
  decide "cd $LANE/scratch; kill \$(cat logpid.txt) 2>/dev/null; P=x; find . -name '*.log' | head"; allowed
  # The incident shape (2026-11-19): cd to the lane, kill the recorded log PID, then only reads.
  decide "cd $LANE; kill \$(cat scratch/logpid.txt) 2>/dev/null; ls scratch 2>/dev/null | head -30" "$MAIN"; allowed
  # A mistyped or missing pidfile is caught before the command runs, with the path it resolved to.
  decide 'kill $(cat scratch/logpdi.txt) 2>/dev/null'; asked "pidfile scratch/logpdi.txt not found ($LANE/scratch/logpdi.txt)"
  decide 'cd scratch/sub; kill $(cat logpid.txt) 2>/dev/null'; asked "not found ($LANE/scratch/sub/logpid.txt)"
  decide 'kill $(cat scratch/logpid.txt) $(cat scratch/nope.pid) 2>/dev/null'; asked "pidfile scratch/nope.pid not found"
  decide 'kill $(cat scratch/bad.pid) 2>/dev/null'; asked "does not hold only PIDs above 1"
  decide 'kill $(cat scratch/empty.pid) 2>/dev/null'; asked "does not hold only PIDs above 1"
  decide 'kill $(cat "$PIDFILE") 2>/dev/null'; asked "let its output show"
  # Anything the hook cannot verify keeps the plain ask.
  decide 'kill $(cat scratch/logpid.txt) >/dev/null 2>&1'; asked "silenced destructive command"
  decide 'kill $(cat scratch/logpid.txt) &>/dev/null'; asked "silenced destructive command"
  decide 'kill 4242 $(cat scratch/logpid.txt) 2>/dev/null'; asked "let its output show"
  decide 'kill $PID 2>/dev/null'; asked "let its output show"
  decide 'kill $(cat scratch/logpid.txt; echo 1) 2>/dev/null'; asked "let its output show"
  decide 'kill $(head -1 scratch/logpid.txt) 2>/dev/null'; asked "let its output show"
  decide 'kill $(cat scratch/logpid.txt scratch/two.pid) 2>/dev/null'; asked "let its output show"
  decide 'kill -s $(echo TERM) $(cat scratch/logpid.txt) 2>/dev/null'; asked "let its output show"
  decide 'kill $(cat scratch/logpid.txt) 2>/dev/null &'; asked "backgrounded destructive command"
  # The file the hook read must be the file the shell reads: nothing before the kill may write
  # it or move the cwd, and no wrapper may run the kill somewhere the hook did not follow.
  decide 'echo -1 > scratch/logpid.txt; kill $(cat scratch/logpid.txt) 2>/dev/null'; asked "let its output show"
  decide 'ln -sf ../x scratch/logpid.txt; kill $(cat scratch/logpid.txt) 2>/dev/null'; asked "let its output show"
  decide 'true; kill $(cat scratch/logpid.txt) 2>/dev/null'; asked "let its output show"
  decide 'cd "$OTHER"; kill $(cat scratch/logpid.txt) 2>/dev/null'; asked "let its output show"
  decide 'cd scratch >/dev/null; kill $(cat logpid.txt) 2>/dev/null'; asked "let its output show"
  decide 'pushd scratch; kill $(cat logpid.txt) 2>/dev/null'; asked "let its output show"
  decide 'cd $(echo scratch); kill $(cat logpid.txt) 2>/dev/null'; asked "let its output show"
  decide 'sudo kill $(cat scratch/logpid.txt) 2>/dev/null'; asked "let its output show"
  decide 'timeout 5 kill $(cat scratch/logpid.txt) 2>/dev/null'; asked "let its output show"
  decide 'X=1 kill $(cat scratch/logpid.txt) 2>/dev/null'; asked "let its output show"
  decide "bash -c 'kill \$(cat scratch/logpid.txt) 2>/dev/null'"; asked "let its output show"
  decide "eval 'kill \$(cat scratch/logpid.txt) 2>/dev/null'"; asked "let its output show"
  decide 'echo $(kill $(cat scratch/logpid.txt) 2>/dev/null)'; asked "let its output show"
  decide 'kill $(cat scratch/logpid.txt) 2>/dev/null >&2'; asked "let its output show"
  decide 'kill $(cat scratch/logpid.txt) 2>|/dev/null'; asked "let its output show"
  decide 'kill $(cat scratch/logpid.txt) 2>/dev/null | true'; asked "let its output show"
  decide 'kill -- -$(cat scratch/logpid.txt) 2>/dev/null'; asked "let its output show"
  # PIDs 0 (the caller's process group), 1 (init) and -1 never pass as a pidfile's content.
  for v in 0 1 -1 "4242 0" 00; do
    echo "$v" >"$LANE/scratch/v.pid"
    decide 'kill $(cat scratch/v.pid) 2>/dev/null'; asked "does not hold only PIDs above 1"
  done
  # Still quiet: several quiet kills in a row, || true, -n, a pidfile with no trailing newline.
  printf 4242 >"$LANE/scratch/nonl.pid"
  decide 'kill $(cat scratch/logpid.txt) 2>/dev/null; kill -n 9 $(cat scratch/nonl.pid) 2>/dev/null || true'; allowed
  decide "cd $LANE && cd scratch
kill \$(cat two.pid) 2>/dev/null"; allowed
  decide 'rm -rf $(cat scratch/logpid.txt) 2>/dev/null'; denied
  decide 'kill $(pgrep -f xcodebuild) 2>/dev/null'; denied "kill fed by a process search"
  decide 'cat scratch/logpid.txt | xargs kill 2>/dev/null'; denied "xargs kill"
}

@test "read-only commands may precede a quiet kill; a conditional, piped or subshell cd may not" {
  mkdir -p "$LANE/scratch" "$T/other/scratch"
  echo 4242 >"$LANE/scratch/logpid.txt"; echo 1 >"$T/other/scratch/logpid.txt"
  # The incident shape (2026-11-19): read a log, then stop the recorded log PID.
  decide "cd $LANE; grep -n -i 'failed\\|error' scratch/run.log | head -10 | cut -c1-400; kill \"\$(cat scratch/logpid.txt)\" 2>/dev/null" "$MAIN"; allowed
  decide 'tail -5 scratch/run.log 2>&1; ls scratch 2>/dev/null; sleep 2 && kill $(cat scratch/logpid.txt) 2>/dev/null'; allowed
  decide 'echo stopping; kill $(cat scratch/logpdi.txt) 2>/dev/null'; asked "pidfile scratch/logpdi.txt not found"
  # Anything that can write the pidfile, or that the hook cannot see through, still asks.
  decide 'echo 1 > scratch/logpid.txt; kill $(cat scratch/logpid.txt) 2>/dev/null'; asked "let its output show"
  decide 'cat scratch/x >> scratch/logpid.txt; kill $(cat scratch/logpid.txt) 2>/dev/null'; asked "let its output show"
  decide 'echo $(date); kill $(cat scratch/logpid.txt) 2>/dev/null'; asked "let its output show"
  decide './grep x; kill $(cat scratch/logpid.txt) 2>/dev/null'; asked "let its output show"
  decide 'env ls; kill $(cat scratch/logpid.txt) 2>/dev/null'; asked "let its output show"
  decide 'sed -n 1p f; kill $(cat scratch/logpid.txt) 2>/dev/null'; asked "let its output show"
  decide 'ls & kill $(cat scratch/logpid.txt) 2>/dev/null'; asked "let its output show"
  # A cd the shell may not run in this shell: the hook would read another directory's pidfile.
  decide "ls nope && cd $T/other; kill \$(cat scratch/logpid.txt) 2>/dev/null"; asked "let its output show"
  decide "ls || cd $T/other; kill \$(cat scratch/logpid.txt) 2>/dev/null"; asked "let its output show"
  decide "echo | cd $T/other; kill \$(cat scratch/logpid.txt) 2>/dev/null"; asked "let its output show"
  decide "(cd $T/other;); kill \$(cat scratch/logpid.txt) 2>/dev/null"; asked "let its output show"
  decide "(cd $T/other; ls;); kill \$(cat scratch/logpid.txt) 2>/dev/null"; asked "let its output show"
  decide "kill \$(cat scratch/logpid.txt) 2>/dev/null || cd $T/other; kill \$(cat scratch/logpid.txt) 2>/dev/null"; asked "let its output show"
}

@test "kill -0 is a probe, not a kill" {
  decide 'kill -0 4242 2>/dev/null && echo alive'; allowed
  decide 'until ! kill -0 $(cat scratch/pid 2>/dev/null) 2>/dev/null; do sleep 5; done'; allowed
  decide 'kill -s 0 4242 >/dev/null 2>&1 &'; allowed
  decide 'kill -n 0 4242 2>/dev/null'; allowed
  decide 'kill -0 $(pgrep -f gradle) 2>/dev/null'; allowed
  decide 'kill -9 $P 2>/dev/null'; asked "silenced"
  decide 'kill -s 9 $P 2>/dev/null'; asked "silenced"
  decide 'kill 0 2>/dev/null'; asked "silenced"
  decide 'kill -0 4242; kill $(pgrep -f gradle)'; denied "kill fed by a process search"
}

@test "a silenced stop of one named device is not asked; erase, delete and every-device forms are" {
  decide 'adb -s emulator-5702 emu kill >/dev/null 2>&1; adb -s emulator-5700 emu kill >/dev/null 2>&1; sleep 15'; allowed
  ANDROID_SERIAL=emulator-5554 decide 'adb emu kill 2>/dev/null'; allowed
  decide 'xcrun simctl shutdown $u 2>/dev/null; xcrun simctl delete $u && echo deleted'; allowed
  decide 'simctl shutdown ABC-123 >/dev/null 2>&1'; allowed
  decide 'adb emu kill >/dev/null 2>&1'; denied "without -s"
  decide 'adb -s emulator-5702 emu kill >/dev/null 2>&1 &'; asked "backgrounded destructive command"
  decide 'xcrun simctl shutdown booted 2>/dev/null'; asked "silenced destructive command"
  decide 'xcrun simctl shutdown all 2>/dev/null'; denied "simctl shutdown all"
  decide 'xcrun simctl shutdown A B 2>/dev/null'; asked "silenced destructive command"
  decide 'xcrun simctl delete ABC-123 2>/dev/null'; asked "silenced destructive command"
  decide 'xcrun simctl erase ABC-123 >/dev/null 2>&1'; asked "silenced destructive command"
  decide 'avdmanager delete avd -n x >/dev/null'; asked "silenced destructive command"
}

@test "a cd into another linked worktree of the same repository makes it writable" {
  git -C "$MAIN" worktree add -q "$T/lane2" -b lane2
  mkdir -p "$T/elsewhere" && git -C "$T/elsewhere" init -q && git -C "$T/elsewhere" commit -q --allow-empty -m init
  git -C "$T/elsewhere" worktree add -q "$T/foreign" -b foreign
  sub() { # a subagent's call from the orchestrator's worktree ($LANE)
    local payload
    payload=$(jq -cn --arg c "$1" --arg d "$LANE" '{tool_name: "Bash", tool_input: {command: $c}, cwd: $d, agent_id: "a1"}')
    run "$SCRIPTS/lane-safety.sh" <<<"$payload"
    [ "$status" -eq 0 ]
  }
  # The incident shape (2026-11-19): the lane starts in the orchestrator's worktree and cds to its own.
  sub "cd $T/lane2; mkdir -p scratch; (bun run build > scratch/build.log 2>&1; echo build=\$? >> scratch/build.log); tail -3 scratch/build.log"; allowed
  sub "mkdir -p $T/lane2/scratch; cd $T/lane2/scratch
nohup emulator -avd x > emu.log 2>&1 &
echo \$! > emu.pid"; allowed
  sub "cd $T/lane2 && rm -rf scratch/out"; allowed
  # Without the cd, and for anything that is not a linked worktree of this repository, as before.
  sub "echo x > $T/lane2/scratch/build.log"; denied "writes outside the lane worktree"
  sub "cd $T/lane2 && rm -rf $T/lane2"; denied "outside the lane worktree"
  sub "cd $MAIN; echo x > notes.txt"; denied "writes outside the lane worktree"
  sub "cd $T/foreign; echo x > notes.txt"; denied "writes outside the lane worktree"
  sub "cd $T/elsewhere; echo x > notes.txt"; denied "writes outside the lane worktree"
  sub "cd \$WT; echo x > $T/lane2/notes.txt"; denied "writes outside the lane worktree"
  # A forbidden root stays forbidden even when it is a linked worktree the lane cds into.
  printf '%s\n' "$T/lane2" >"$ORCHESTRATE_STATE_DIR/lane-forbidden"
  sub "cd $T/lane2; echo x > notes.txt"; denied "orchestrator's checkout"
}

@test "quoted text, comments and heredoc bodies are data, not commands" {
  decide 'git commit -m "never pkill; never rm -rf ~"'; allowed
  decide "echo 'killall Simulator' # rm -rf ~"; allowed
  decide "cat <<'EOF' > notes.md
pkill -f xcodebuild
rm -rf ~/Library
EOF"; allowed
  decide 'grep -n "pkill" docs.md'; allowed
}

@test "a quoted newline stays inside its word: the rest of the command is still judged" {
  decide "rm -rf ~ 'a
b'"; denied "protected path $HOME"
  decide "rm -rf \"a
b\" ~"; denied "protected path $HOME"
  decide "kill 'a
b' -1"; denied "kill -1"
  decide "echo 'a
b' > $MAIN/f"; denied "writes outside"
  decide "echo 'rm -rf ~
pkill x'"; allowed
}

@test "other tools pass through; the hook can be switched off" {
  run "$SCRIPTS/lane-safety.sh" <<<'{"tool_name":"Edit","tool_input":{"file_path":"/etc/x"},"cwd":"/"}'
  [ "$status" -eq 0 ] && [ -z "$output" ]
  WAAAGH_LANE_SAFETY=off decide "pkill -f x"; allowed
}

@test "the plugin wires the hook and the doctrine names every rule" {
  jq -e '.hooks.PreToolUse[] | select(.matcher | split("|") | any(. == "Bash")) | .hooks[] | select(.command == "${CLAUDE_PLUGIN_ROOT}/skills/orchestrate/scripts/lane-safety-hook.sh")' "$ROOT/hooks/hooks.json" >/dev/null
  # A hook that fails or times out blocks the call instead of letting it through (#388).
  jq -e '.hooks.PreToolUse[].hooks[] | select(.command | endswith("/lane-safety-hook.sh")) | select(.onFailure == "block")' "$ROOT/hooks/hooks.json" >/dev/null
  [ -x "$SCRIPTS/lane-safety.sh" ]
  doc="$ROOT/skills/orchestrate/lane-safety.md"
  for s in "git worktree remove" "avdmanager delete avd -n" "xcrun simctl delete <udid>" \
    "Expand and echo the path first" "No \`pkill\`, \`killall\`" "Never open or quit Simulator.app" \
    "EnterWorktree" "Sonnet over Haiku" "lane-safety.sh"; do
    grep -qF -- "$s" "$doc" || { echo "missing in lane-safety.md: $s"; return 1; }
  done
  grep -qF "lane-safety.md" "$ROOT/skills/orchestrate/SKILL.md"
  grep -qF "lane-safety.sh" "$ROOT/README.md"
}
