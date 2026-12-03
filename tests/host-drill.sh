#!/usr/bin/env bash
#
# Exercise the host primitives in fabric/host-lib.sh against synthetic
# fixtures: mount tables, cgroup and process trees, and a fake systemctl.
# Unprivileged; it reads no real service and changes nothing outside its own
# temporary directory.
#
# Several of these primitives answer questions that are easy to get wrong in
# a way that looks right -- whether a path can be opened rather than whether
# its spelling appears in a table, whether a runner is idle rather than merely
# not known to be busy -- so the cases include the ones that must NOT pass.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../fabric/fabric-lib.sh
. "$ROOT/fabric/fabric-lib.sh"
# shellcheck source=../fabric/host-lib.sh
. "$ROOT/fabric/host-lib.sh"

PASS=0
FAIL=0
result() { # DESCRIPTION EXPECTED ACTUAL
    if [ "$2" = "$3" ]; then
        PASS=$((PASS + 1))
        printf 'PASS  %s\n' "$1"
    else
        FAIL=$((FAIL + 1))
        printf 'FAIL  %s: expected %s, got %s\n' "$1" "$2" "$3" >&2
    fi
}

# mktemp can return a path under a symlink, which would make every
# canonicalisation assertion below true for the wrong reason.
T=$(mktemp -d) || { echo "cannot create a temporary directory" >&2; exit 1; }
T=$(readlink -f "$T")
trap 'rm -rf "$T"' EXIT

echo '== the host location is not taken from the environment =='

# A root script whose target an environment variable could move belongs to
# whoever sets its environment. Sourcing the library must reset every root.
# shellcheck disable=SC2016 # expanded by the inner shell, after sourcing
got=$(env HOST_ROOT=/elsewhere CGROUP_ROOT=/elsewhere PROC_ROOT=/elsewhere \
          UNIT_DIR=/elsewhere TRUSTED_OWNER=nobody CHECK_ONLY=0 bash -c '
    . "$1/fabric/host-lib.sh"
    printf "%s|%s|%s|%s|%s" "$HOST_ROOT" "$CGROUP_ROOT" "$PROC_ROOT" "$UNIT_DIR" "$TRUSTED_OWNER"
' _ "$ROOT")
result "environment cannot move the host roots or the trusted owner" \
    "|/sys/fs/cgroup|/proc|/etc/systemd/system|root" "$got"

echo
echo '== mask resolution =='

# A mountinfo line in the shape the kernel emits. Field 5 is the mount point;
# a mask is recognised by systemd's inaccessible source.
mi_mask()  { printf '%s %s 0:27 /systemd/inaccessible/%s %s ro,nosuid,nodev,noexec,relatime shared:1 master:5 - tmpfs tmpfs rw,size=1k,mode=755\n' "$1" "$(( $1 - 1 ))" "$3" "$2"; }
mi_plain() { printf '%s %s 0:99 / %s rw,relatime shared:2 - tmpfs tmpfs rw,size=1k\n' "$1" "$(( $1 - 1 ))" "$2"; }

mkdir -p "$T/dir"
: > "$T/real"
: > "$T/dir/child"
: > "$T/unmasked"
: > "$T/plain"
ln -s "$T/real" "$T/alias"

FIX="$T/mountinfo"
{
    mi_mask  100 "$T/real" reg
    mi_mask  200 "$T/dir"  dir
    mi_plain 300 "$T/plain"
} > "$FIX"

mask() { local c rc=0; c=$(host_mask_for "$@") || rc=$?; printf '%s:%s' "$rc" "$c"; }

result "the literal masked path is covered"            "0:$T/real" "$(mask "$FIX" "$T/real")"
# The /var/run -> /run case: the caller's spelling never appears in
# mountinfo, and the object is masked all the same.
result "a symlink alias resolves to the masked path"   "0:$T/real" "$(mask "$FIX" "$T/alias")"
result "an unmasked path is not covered"               "1:"        "$(mask "$FIX" "$T/unmasked")"
result "a child of a masked directory is covered"      "0:$T/dir"  "$(mask "$FIX" "$T/dir/child")"
# Treating any mount as protection would be the fail-open mistake.
result "an ordinary mount is not mistaken for a mask"  "1:"        "$(mask "$FIX" "$T/plain")"
result "unreadable mountinfo fails closed"             "2:"        "$(mask "$T/does-not-exist" "$T/real")"
result "an absent path is not reported as covered"     "1:"        "$(mask "$FIX" "$T/never-existed")"

# The word alone is not a mask: only a mount whose root is one of systemd's
# inaccessible nodes is.
mkdir -p "$T/srv/inaccessible-data"
mi_plain 400 "$T/srv/inaccessible-data" > "$T/mountinfo-word"
result "a mount point that only contains the word is not a mask" "1:" \
    "$(mask "$T/mountinfo-word" "$T/srv/inaccessible-data")"

echo
echo '== default-deny home namespace =='

mi_home()       { printf '%s %s 0:79 / /home rw,nosuid,relatime shared:10 - tmpfs tmpfs rw,inode64\n' "$1" "$2"; }
mi_bind_home()  { printf '%s %s 8:1 %s %s rw,nosuid,relatime shared:11 - ext4 /dev/sda1 rw,errors=remount-ro\n' "$1" "$2" "$3" "$4"; }
mi_tmpfs_path() { printf '%s %s 0:80 / %s rw,nosuid,relatime shared:12 - tmpfs tmpfs rw,inode64\n' "$1" "$2" "$3"; }

home() { local s rc=0; s=$(host_home_namespace_state "$@") || rc=$?; printf '%s:%s' "$rc" "$s"; }

{
    mi_home      500 1
    mi_bind_home 501 500 /home/runner-app /home/runner-app
    # Mounts inside the runner's own home are not another exposed home.
    echo '502 501 0:90 / /home/runner-app/work/cache rw,relatime shared:13 - tmpfs tmpfs rw,inode64'
} > "$T/home-ok"
result "tmpfs /home plus the runner's real home is accepted" "0:ok" \
    "$(home "$T/home-ok" /home/runner-app)"

{
    echo '510 1 8:1 /home /home rw,relatime shared:20 - ext4 /dev/sda1 rw'
    mi_bind_home 511 510 /home/runner-app /home/runner-app
} > "$T/home-plain"
result "the host's ordinary /home is rejected" "1:home-not-tmpfs:ext4" \
    "$(home "$T/home-plain" /home/runner-app)"

mi_home 520 1 > "$T/home-no-own"
result "tmpfs without the runner's home is rejected" "1:own-home-missing" \
    "$(home "$T/home-no-own" /home/runner-app)"

{ mi_home 530 1; mi_tmpfs_path 531 530 /home/runner-app; } > "$T/home-fake"
result "a tmpfs posing as the runner's home is rejected" "1:own-home-root-mismatch:/" \
    "$(home "$T/home-fake" /home/runner-app)"

{
    mi_home 540 1
    echo '541 540 8:1 /home/someone-else /home/runner-app rw,relatime shared:30 - ext4 /dev/sda1 rw'
} > "$T/home-wrong-root"
result "a bind from another real home is rejected" "1:own-home-root-mismatch:/home/someone-else" \
    "$(home "$T/home-wrong-root" /home/runner-app)"

{ mi_home 550 1; mi_bind_home 551 42 /home/runner-app /home/runner-app; } > "$T/home-wrong-parent"
result "the runner's home must sit below the protected /home" "1:own-home-parent-mismatch" \
    "$(home "$T/home-wrong-parent" /home/runner-app)"

{
    mi_home      560 1
    mi_bind_home 561 560 /home/runner-app /home/runner-app
    mi_bind_home 562 560 /home/runner-web /home/runner-web
} > "$T/home-peer"
result "a peer's home bound back in is rejected" "1:unexpected-home-mount:/home/runner-web" \
    "$(home "$T/home-peer" /home/runner-app)"

result "unreadable home mountinfo fails closed" "2:mountinfo-unreadable" \
    "$(home "$T/no-such-mountinfo" /home/runner-app)"

echo
echo '== job state =='

# A fake systemctl that answers from files, and fixture cgroup and process
# trees. Only host_job_state is under test; the roots are set in this shell.
mkdir -p "$T/bin" "$T/cg" "$T/proc" "$T/sd"
cat > "$T/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
# show UNIT -p ControlGroup --value | is-active --quiet UNIT
case "$1" in
    show)
        [ -e "$FAKE_SD/fail-show" ] && exit 1
        cat "$FAKE_SD/$2.cg" 2>/dev/null
        exit 0
        ;;
    is-active)
        [ -e "$FAKE_SD/${3:-$2}.active" ]
        exit
        ;;
esac
exit 97
EOF
chmod +x "$T/bin/systemctl"
export FAKE_SD="$T/sd"
PATH="$T/bin:$PATH"
CGROUP_ROOT="$T/cg"
PROC_ROOT="$T/proc"

SVC=ci-app-runner.service
running() { # PID COMMAND...
    local pid=$1; shift
    mkdir -p "$T/proc/$pid"
    printf '%s\0' "$@" > "$T/proc/$pid/cmdline"
}
reset_job() {
    rm -rf "$T/cg" "$T/proc" "$T/sd"
    mkdir -p "$T/cg/ci.slice/$SVC" "$T/proc" "$T/sd"
    echo "/ci.slice/$SVC" > "$T/sd/$SVC.cg"
    : > "$T/sd/$SVC.active"
    running 101 /var/lib/ci-app/runner/bin/Runner.Listener run --startuptype service
    echo 101 > "$T/cg/ci.slice/$SVC/cgroup.procs"
}
state() { local rc=0; host_job_state "$SVC" || rc=$?; echo "$rc"; }

reset_job
result "a listener alone is idle" 1 "$(state)"

reset_job
running 102 /var/lib/ci-app/runner/bin/Runner.Worker spawnclient 1 2
echo 102 >> "$T/cg/ci.slice/$SVC/cgroup.procs"
result "a worker in the service cgroup is a job in flight" 0 "$(state)"

reset_job
# The cgroup path is systemd's answer, not one built from the slice name.
mkdir -p "$T/cg/outer.slice/outer-ci.slice/$SVC"
echo "/outer.slice/outer-ci.slice/$SVC" > "$T/sd/$SVC.cg"
running 103 /x/bin/Runner.Worker
echo 103 > "$T/cg/outer.slice/outer-ci.slice/$SVC/cgroup.procs"
result "a nested slice is followed through systemd's ControlGroup" 0 "$(state)"

reset_job
echo 104 >> "$T/cg/ci.slice/$SVC/cgroup.procs"
result "a process that exited before it was read is skipped" 1 "$(state)"

reset_job
mkdir -p "$T/proc/105"
echo 105 >> "$T/cg/ci.slice/$SVC/cgroup.procs"
result "a process that exists but cannot be read is unknown" 2 "$(state)"

reset_job
rm -f "$T/cg/ci.slice/$SVC/cgroup.procs"
result "an unreadable cgroup is unknown" 2 "$(state)"

reset_job
: > "$T/sd/$SVC.cg"
rm -f "$T/sd/$SVC.active"
result "no cgroup and inactive is idle" 1 "$(state)"

reset_job
: > "$T/sd/$SVC.cg"
result "no cgroup while systemd says active is unknown" 2 "$(state)"

reset_job
: > "$T/sd/fail-show"
result "systemctl failing is unknown" 2 "$(state)"

echo
echo '== slices and sizes =='

result "a top-level slice has no ancestors" "" "$(fabric_slice_ancestors ci.slice | paste -sd' ' -)"
result "a dashed slice lists every ancestor, outermost first" "a.slice a-b.slice" \
    "$(fabric_slice_ancestors a-b-c.slice | paste -sd' ' -)"
result "sizes are base 1024" "1610612736 2147483648 4096 512" \
    "$(printf '%s ' "$(fabric_size_bytes 1536M)" "$(fabric_size_bytes 2G)" \
        "$(fabric_size_bytes 4K)" "$(fabric_size_bytes 512)" | sed 's/ $//')"

echo
echo '== root must only run what root controls =='

# The drill is unprivileged, so it can only show the refusal side: files it
# owns are not root's, and a group-writable file is unsafe whoever owns it.
mkdir -p "$T/cfg/profiles"
: > "$T/cfg/fabric.conf"
unsafe=$(host_unsafe_paths "$T/cfg")
case "$unsafe" in
    *"$T/cfg/fabric.conf"*) result "a configuration file root does not own is refused" yes yes ;;
    *) result "a configuration file root does not own is refused" yes "no ($unsafe)" ;;
esac
case "$unsafe" in
    *"$(dirname "$T") "*) result "a directory above the configuration is checked too" yes yes ;;
    *) result "a directory above the configuration is checked too" yes "no ($unsafe)" ;;
esac

# With the drill's own account as the trusted owner, each other reason a
# path is unsafe can be seen on its own.
mkdir -p "$T/cfg2/profiles"
: > "$T/cfg2/fabric.conf"
: > "$T/cfg2/profiles/plain.conf"
: > "$T/cfg2/profiles/shared.conf"
chmod g+w "$T/cfg2/profiles/shared.conf"
ln -s "$T/cfg2/profiles/plain.conf" "$T/cfg2/profiles/linked.conf"
unsafe=$(TRUSTED_OWNER=$(id -un); host_unsafe_paths "$T/cfg2")
listed() { case " $unsafe " in *" $1 "*) echo yes ;; *) echo no ;; esac; }
result "a plain file of the trusted owner is safe"  no  "$(listed "$T/cfg2/profiles/plain.conf")"
result "a symlink is unsafe whoever owns it"         yes "$(listed "$T/cfg2/profiles/linked.conf")"
result "a group-writable file is unsafe"            yes "$(listed "$T/cfg2/profiles/shared.conf")"

echo
echo '== preflight against a declared host =='

# The real preflight, with the machine's answers faked: uname, id and
# systemctl --version come from files, os-release and cgroup from the fixture.
PF="$T/pf"
mkdir -p "$PF/bin" "$PF/root/etc/systemd/system" "$PF/cg" "$PF/proc"
cp -a "$ROOT/examples/basic" "$PF/config"
cat > "$PF/bin/uname" <<'EOF'
#!/usr/bin/env bash
case "$1" in -m) cat "$PF_STATE/arch" ;; -n) cat "$PF_STATE/host" ;; esac
EOF
cat > "$PF/bin/id" <<'EOF'
#!/usr/bin/env bash
case "$1" in -u) cat "$PF_STATE/uid" ;; -un) echo tester ;; *) exec /usr/bin/id "$@" ;; esac
EOF
cat > "$PF/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
[ "$1" = --version ] && echo "systemd $(cat "$PF_STATE/systemd") (255.4-1ubuntu8)"
EOF
cat > "$PF/bin/nproc" <<'EOF'
#!/usr/bin/env bash
cat "$PF_STATE/cpus"
EOF
chmod +x "$PF/bin/"*
export PF_STATE="$PF/state"
mkdir -p "$PF_STATE"

pf_reset() {
    echo x86_64 > "$PF_STATE/arch"
    echo build-01 > "$PF_STATE/host"
    echo 1000 > "$PF_STATE/uid"
    echo 255 > "$PF_STATE/systemd"
    echo 2 > "$PF_STATE/cpus"
    printf 'ID=ubuntu\nVERSION_ID="24.04"\n' > "$PF/root/etc/os-release"
    echo 'cpuset cpu io memory hugetlb pids rdma misc' > "$PF/cg/cgroup.controllers"
    printf 'MemTotal:        4015636 kB\nMemFree:          123456 kB\n' > "$PF/proc/meminfo"
    rm -f "$PF/root/etc/systemd/system/"*
    sed -i '/^host-name/d' "$PF/config/fabric.conf"
}
pf() { # PRIVILEGE [COMMAND...]   prints rc:first warning
    local out rc=0
    out=$(PATH="$PF/bin:$PATH" bash -c '
              . "$1/fabric/fabric-lib.sh"; . "$1/fabric/host-lib.sh"
              HOST_ROOT=$2; CGROUP_ROOT=$3; PROC_ROOT=$4; FABRIC_DIR=$5
              UNIT_DIR="$HOST_ROOT/etc/systemd/system"; shift 5
              host_preflight "$@"
          ' _ "$ROOT" "$PF/root" "$PF/cg" "$PF/proc" "$ROOT/fabric" "$PF/config" "$@" 2>&1) || rc=$?
    printf '%s\n' "$out" > "$T/pf.out"
    printf '%s:%s' "$rc" "$(grep -m1 -o 'WARN.*' <<<"$out" | sed 's/^WARN *//')"
}

pf_reset
result "a host that matches the declaration passes" "0:" "$(pf --user)"

printf 'ID=debian\n' > "$PF/root/etc/os-release"
result "another distribution is refused" "1:distribution is 'debian'; only ubuntu is supported" "$(pf --user)"
pf_reset

echo aarch64 > "$PF_STATE/arch"
result "an architecture the seed was not built for is refused" \
    "1:architecture is 'aarch64'; the release seed is 'linux-x64'" "$(pf --user)"
pf_reset

echo 245 > "$PF_STATE/systemd"
result "a systemd older than the units need is refused" \
    "1:systemd '245' is older than 249 or unreadable" "$(pf --user)"

# What the code accepts is wider than what has been verified. A version in
# between passes, and says plainly that it is unverified.
pf_reset; echo 252 > "$PF_STATE/systemd"
result "a systemd the units accept but nobody verified passes, and says so" \
    "0:systemd 252 is accepted but unverified; Runner Slice has been verified on systemd 255 only" "$(pf --user)"
pf_reset; echo 257 > "$PF_STATE/systemd"
result "so does a newer one" \
    "0:systemd 257 is accepted but unverified; Runner Slice has been verified on systemd 255 only" "$(pf --user)"
pf_reset
result "the verified version passes without a warning" "0:" "$(pf --user)"
pf_reset

rm -f "$PF/cg/cgroup.controllers"
result "a host without cgroup v2 is refused" \
    "1:no cgroup v2 unified hierarchy at $PF/cg" "$(pf --user)"
pf_reset

echo 'host-name        build-02' >> "$PF/config/fabric.conf"
result "a configuration for another host is refused" \
    "1:hostname is 'build-01'; the configuration is for 'build-02'" "$(pf --user)"
sed -i 's/^host-name .*/host-name        build-01/' "$PF/config/fabric.conf"
result "the declared host passes" "0:" "$(pf --user)"
pf_reset

result "a converge as an ordinary user is refused" "1:must run as root" "$(pf --root)"
echo 0 > "$PF_STATE/uid"
result "the status query as root is refused" "1:running as root; this step needs no privilege" "$(pf --user)"
# The fake says root, but the files are the drill's: root would be acting on
# a configuration an ordinary account can rewrite.
result "root refuses a configuration it does not own" "1:not owned by root, or writable by others" \
    "$(pf --root | cut -d: -f1-2)"
pf_reset

result "a missing command is refused" "1:missing required commands: no-such-tool" \
    "$(pf --user no-such-tool)"

echo 'cpuset cpu io pids' > "$PF/cg/cgroup.controllers"
result "a host without the memory controller is refused" \
    "1:cgroup controllers not available: memory" "$(pf --user)"
pf_reset

printf 'MemTotal:        1015636 kB\n' > "$PF/proc/meminfo"
result "a memory ceiling above the host's memory is refused" \
    "1:slice-memory-max 2G is more than this host's 991 MiB" "$(pf --user)"
: > "$PF/proc/meminfo"
result "unreadable host memory fails closed" \
    "1:cannot compare slice-memory-max with this host's memory" "$(pf --user)"
pf_reset

sed -i 's/^slice-cpu-quota .*/slice-cpu-quota     300%/' "$PF/config/fabric.conf"
result "a CPU quota above the host's CPUs is refused" \
    "1:slice-cpu-quota 300% is more than this host's 2 CPUs (200%)" "$(pf --user)"
sed -i 's/^slice-cpu-quota .*/slice-cpu-quota     100%/' "$PF/config/fabric.conf"
pf_reset

: > "$PF/root/etc/systemd/system/actions.runner.example-org-old.lab-old-01.service"
result "a runner installed outside Runner Slice is not refused" "0:" "$(pf --user)"
result "it is reported as outside the slice" yes \
    "$(grep -q 'not limited by its slice: actions.runner.example-org-old.lab-old-01.service' "$T/pf.out" && echo yes || echo no)"
pf_reset

echo
echo '== accounts Runner Slice did not create =='

# getent answers from a file; the commands that would change accounts only
# log. The real host_ensure_user and host_remove_user decide.
ACC="$T/acct"
mkdir -p "$ACC/root/etc"
echo 'UID_MIN                  1000' > "$ACC/root/etc/login.defs"
# Exit 2 is "not found", as the real getent; $FAKE_ACCOUNTS.getent-error
# makes every lookup fail the way an unreachable directory service does.
cat > "$T/bin/getent" <<'EOF'
#!/usr/bin/env bash
[ -e "$FAKE_ACCOUNTS.getent-error" ] && exit 3
if [ "$#" -eq 1 ]; then cat "$FAKE_ACCOUNTS.$1"; exit; fi
grep "^$2:" "$FAKE_ACCOUNTS.$1" 2>/dev/null || exit 2
EOF
for c in groupadd useradd groupdel; do
    # shellcheck disable=SC2016 # the fake expands these when it runs
    printf '#!/usr/bin/env bash\necho "%s $*" >> "$FAKE_ACCOUNTS.log"\n' "$c" > "$T/bin/$c"
done
# userdel removes the passwd entry, as the real one does, and the group only
# as USERGROUPS_ENAB yes would; $FAKE_ACCOUNTS.userdel can make it fail
# before (8) or after (12) the account is gone, or keep the group (keep).
cat > "$T/bin/userdel" <<'EOF'
#!/usr/bin/env bash
echo "userdel $*" >> "$FAKE_ACCOUNTS.log"
mode=$(cat "$FAKE_ACCOUNTS.userdel" 2>/dev/null)
[ "$mode" = 8 ] && exit 8
name=${*: -1}
grep -v "^$name:" "$FAKE_ACCOUNTS.passwd" > "$FAKE_ACCOUNTS.new"; mv "$FAKE_ACCOUNTS.new" "$FAKE_ACCOUNTS.passwd"
[ "$mode" = keep ] || { grep -v "^$name:" "$FAKE_ACCOUNTS.group" > "$FAKE_ACCOUNTS.new"; mv "$FAKE_ACCOUNTS.new" "$FAKE_ACCOUNTS.group"; }
[ "$mode" = 12 ] && exit 12
exit 0
EOF
chmod +x "$T/bin/"*
export FAKE_ACCOUNTS="$ACC/db"

account() { # NAME UID HOME
    echo "$1:x:$2:$2::$3:/bin/bash" > "$FAKE_ACCOUNTS.passwd"
    echo "$1:x:$2:" > "$FAKE_ACCOUNTS.group"
    : > "$FAKE_ACCOUNTS.log"; rm -f "$FAKE_ACCOUNTS.userdel"
}
acct() { # FUNCTION NAME   prints rc:first FAIL line
    local out rc=0
    out=$(HOST_ROOT="$ACC/root"; CHECK_ONLY=0; "$1" "$2" 2>&1) || rc=$?
    printf '%s:%s' "$rc" "$(grep -m1 -o 'FAIL .*' <<<"$out" | sed 's/^FAIL *//')"
}
ours() { HOST_ROOT="$ACC/root"; host_account_is_ours "$1" && echo yes || echo no; }

account runner-app 998 /home/runner-app
result "a system account with its own home is Runner Slice's" yes "$(ours runner-app)"
result "it is kept as it is" "0:" "$(acct host_ensure_user runner-app)"

account runner-app 1001 /home/runner-app
result "an ordinary login account is not Runner Slice's" no "$(ours runner-app)"
result "it is not adopted" \
    "1:account runner-app exists and is not a Runner Slice system account; refusing to adopt it" \
    "$(acct host_ensure_user runner-app)"
result "and nothing was created for it" 0 "$(grep -c . "$FAKE_ACCOUNTS.log")"
result "it is not removed either" \
    "1:account runner-app is not a Runner Slice system account; not removing it" \
    "$(acct host_remove_user runner-app)"
result "and nothing was deleted" 0 "$(grep -c . "$FAKE_ACCOUNTS.log")"

account runner-app 998 /srv/runner-app
result "a system account living elsewhere is not Runner Slice's" no "$(ours runner-app)"
account runner-app 0 /home/runner-app
result "root by another name is not Runner Slice's" no "$(ours runner-app)"

account runner-app 998 /home/runner-app
acct host_remove_user runner-app >/dev/null
result "Runner Slice's own account is removed, with its home and its own group" \
    "userdel --remove runner-app" "$(paste -sd'|' "$FAKE_ACCOUNTS.log")"

: > "$FAKE_ACCOUNTS.passwd"; : > "$FAKE_ACCOUNTS.group"; : > "$FAKE_ACCOUNTS.log"
acct host_ensure_user runner-new >/dev/null
result "a missing account is created as a system account with its own group" \
    "useradd --system --user-group --home-dir /home/runner-new --create-home --shell /bin/bash runner-new" \
    "$(paste -sd'|' "$FAKE_ACCOUNTS.log")"

: > "$FAKE_ACCOUNTS.passwd"; echo "runner-new:x:990:" > "$FAKE_ACCOUNTS.group"; : > "$FAKE_ACCOUNTS.log"
result "a group of that name without the account is not adopted" \
    "1:group runner-new exists without an account of that name; refusing to adopt it" \
    "$(acct host_ensure_user runner-new)"
result "and nothing was created" 0 "$(grep -c . "$FAKE_ACCOUNTS.log")"

: > "$FAKE_ACCOUNTS.group"; mkdir -p "$ACC/root/home/runner-new"
result "a home of that name without the account is not adopted" \
    "1:/home/runner-new exists without an account of that name; refusing to adopt it" \
    "$(acct host_ensure_user runner-new)"
rmdir "$ACC/root/home/runner-new"

account runner-app 998 /home/runner-app
echo 8 > "$FAKE_ACCOUNTS.userdel"
result "a userdel that leaves the account is a failure the caller stops on" \
    "1:userdel could not remove runner-app (exit 8); the account is still there" \
    "$(acct host_remove_user runner-app)"

# userdel exits 12 when the account is gone but the home is not. The outcome
# is read back, not inferred from the exit code.
account runner-app 998 /home/runner-app
echo 12 > "$FAKE_ACCOUNTS.userdel"; mkdir -p "$ACC/root/home/runner-app"
result "a home userdel left is reported, not hidden and not deleted" \
    "0:/home/runner-app is still there without its account; it is not removed automatically" \
    "$(acct host_remove_user runner-app)"
result "and the home is still there" yes "$([ -d "$ACC/root/home/runner-app" ] && echo yes || echo no)"
rmdir "$ACC/root/home/runner-app"

# USERGROUPS_ENAB no: userdel keeps the account's group, which would then
# block reinstalling the runner forever.
account runner-app 998 /home/runner-app
echo keep > "$FAKE_ACCOUNTS.userdel"
result "the account's own group left by userdel is removed" "0:" "$(acct host_remove_user runner-app)"
result "with groupdel, by name" "userdel --remove runner-app|groupdel runner-app" "$(paste -sd'|' "$FAKE_ACCOUNTS.log")"

account runner-app 998 /home/runner-app
echo keep > "$FAKE_ACCOUNTS.userdel"; echo "runner-app:x:998:alice" > "$FAKE_ACCOUNTS.group"
acct host_remove_user runner-app >/dev/null
result "a group with members is left" "userdel --remove runner-app" "$(paste -sd'|' "$FAKE_ACCOUNTS.log")"

account runner-app 998 /home/runner-app
echo keep > "$FAKE_ACCOUNTS.userdel"; echo "svc:x:997:998::/srv/svc:/bin/false" >> "$FAKE_ACCOUNTS.passwd"
acct host_remove_user runner-app >/dev/null
result "a group another account uses as its primary group is left" "userdel --remove runner-app" "$(paste -sd'|' "$FAKE_ACCOUNTS.log")"

account runner-app 998 /home/runner-app
echo keep > "$FAKE_ACCOUNTS.userdel"; echo "runner-app:x:1234:" > "$FAKE_ACCOUNTS.group"
acct host_remove_user runner-app >/dev/null
result "a group of that name with another gid is left" "userdel --remove runner-app" "$(paste -sd'|' "$FAKE_ACCOUNTS.log")"

# Accounts that also come from a directory service cannot all be listed, so
# "no other account uses this gid" cannot be proved, and the group is kept.
account runner-app 998 /home/runner-app
echo keep > "$FAKE_ACCOUNTS.userdel"
printf 'passwd:         files sss\ngroup:          files sss\n' > "$ACC/root/etc/nsswitch.conf"
result "with accounts from a directory service, the group is kept and reported" \
    "0:group runner-app is left: this host also resolves accounts outside local files (nsswitch), so Runner Slice cannot prove nothing else uses gid 998" \
    "$(acct host_remove_user runner-app)"
result "and groupdel was not run" "userdel --remove runner-app" "$(paste -sd'|' "$FAKE_ACCOUNTS.log")"
printf 'passwd:         files systemd\ngroup:          files systemd\n' > "$ACC/root/etc/nsswitch.conf"
account runner-app 998 /home/runner-app
echo keep > "$FAKE_ACCOUNTS.userdel"
acct host_remove_user runner-app >/dev/null
result "with local accounts only, the account's own group is removed" "userdel --remove runner-app|groupdel runner-app" "$(paste -sd'|' "$FAKE_ACCOUNTS.log")"
local_accts() { HOST_ROOT="$ACC/root"; host_accounts_are_local && echo local || echo not-local; }
printf 'passwd:files sss\n' > "$ACC/root/etc/nsswitch.conf"
result "no space after the colon still names the directory service" not-local "$(local_accts)"
printf 'passwd: files # sss\n' > "$ACC/root/etc/nsswitch.conf"
result "a comment after the sources is not a source" local "$(local_accts)"
printf 'passwd: files [NOTFOUND=return] ldap\n' > "$ACC/root/etc/nsswitch.conf"
result "an action does not hide the source after it" not-local "$(local_accts)"
printf 'passwd: files [NOTFOUND=return]\n' > "$ACC/root/etc/nsswitch.conf"
: > "$ACC/e"; : > "$ACC/N"
result "a file in the working directory does not change the sources" local "$(cd "$ACC" && local_accts)"
rm -f "$ACC/e" "$ACC/N"
printf 'passwd: compat\n' > "$ACC/root/etc/nsswitch.conf"
printf 'root:x:0:0::/root:/bin/bash\n' > "$ACC/root/etc/passwd"
result "compat with only local lines is local" local "$(local_accts)"
printf '+@staff::::::\n' >> "$ACC/root/etc/passwd"
result "compat pulling in NIS accounts is not" not-local "$(local_accts)"
rm -f "$ACC/root/etc/nsswitch.conf" "$ACC/root/etc/passwd"
result "no nsswitch.conf is glibc's default, files" local "$(local_accts)"

# A lookup that fails is not "no such account".
account runner-app 998 /home/runner-app; : > "$FAKE_ACCOUNTS.getent-error"
result "a failing account lookup stops removal" \
    "1:cannot look up account runner-app (getent exit 3); nothing was removed for it" \
    "$(acct host_remove_user runner-app)"
result "and nothing was deleted" 0 "$(grep -c . "$FAKE_ACCOUNTS.log")"
rm -f "$FAKE_ACCOUNTS.getent-error"

account runner-app 998 /home/runner-app; : > "$FAKE_ACCOUNTS.passwd"
result "a group found without its account is reported, never removed" \
    "0:group runner-app exists without its account; Runner Slice can no longer tell whether it was this runner's" \
    "$(acct host_remove_user runner-app)"
result "and nothing was deleted" 0 "$(grep -c . "$FAKE_ACCOUNTS.log")"
rm -f "$T/bin/getent" "$T/bin/groupadd" "$T/bin/useradd" "$T/bin/userdel" "$T/bin/groupdel"

echo
echo '== access tests answer only what they could test =='

mkdir -p "$T/acc-bin"
: > "$T/acc-file"
chmod 0644 "$T/acc-file"
# shellcheck disable=SC2016 # the fake runuser expands these when it runs
printf '#!/usr/bin/env bash\nwhile [ "$#" -gt 0 ] && [ "$1" != -- ]; do shift; done; shift; exec "$@"\n' > "$T/acc-bin/runuser"
chmod +x "$T/acc-bin/runuser"
result "a readable path reads as ALLOWED" ALLOWED "$(PATH="$T/acc-bin:$PATH" host_access_as nobody -r "$T/acc-file")"
chmod 0000 "$T/acc-file"
result "an unreadable path reads as DENIED" DENIED "$(PATH="$T/acc-bin:$PATH" host_access_as nobody -r "$T/acc-file")"
printf '#!/usr/bin/env bash\necho "runuser: cannot open session" >&2\nexit 1\n' > "$T/acc-bin/runuser"
result "a runuser that cannot run the test answers nothing" "" "$(PATH="$T/acc-bin:$PATH" host_access_as nobody -r "$T/acc-file")"
out=$(PATH="$T/acc-bin:$PATH" host_expect_no_access nobody "$T/acc-file")
result "and the boundary check fails rather than passes" yes \
    "$(grep -q 'FAIL    cannot test whether nobody can read' <<<"$out" && echo yes || echo no)"
check_failed=0

echo
echo '== mounts under a runtime root, as the kernel lists them =='

MT="$T/mnt"; mkdir -p "$MT/proc/self" "$MT/real/lib/ci-app" "$MT/real/lib/ci-app2"
ln -s "$MT/real" "$MT/linked"
mounts() { local out rc=0; out=$(PROC_ROOT="$MT/proc"; host_mounts_under "$1") || rc=$?; printf '%s:%s' "$rc" "$out"; }
table() { : > "$MT/proc/self/mountinfo"; printf '22 1 8:1 / / rw - ext4 /dev/sda1 rw\n' >> "$MT/proc/self/mountinfo"
          local m; for m in "$@"; do printf '97 22 0:55 / %s rw - tmpfs t rw\n' "$m" >> "$MT/proc/self/mountinfo"; done; }
table
result "nothing mounted under the root" "0:" "$(mounts "$MT/real/lib/ci-app")"
table "$MT/real/lib/ci-app2/work"
result "a sibling sharing the prefix is not under it" "0:" "$(mounts "$MT/real/lib/ci-app")"
table "$MT/real/lib/ci-app/my\\040work"
result "an escaped space in the table is decoded" "1:$MT/real/lib/ci-app/my work" "$(mounts "$MT/real/lib/ci-app")"
table "$MT/real/lib/ci-app/work"
result "a root reached through a symlink is compared as the kernel lists it" "1:$MT/real/lib/ci-app/work" "$(mounts "$MT/linked/lib/ci-app")"
: > "$MT/proc/self/mountinfo"
result "an empty table cannot be judged" "2:" "$(mounts "$MT/real/lib/ci-app")"

echo
echo '== processes of an account, by every uid the kernel keeps =='

# host_account_processes reads /proc/<pid>/status. A process belongs to the
# account if its real, effective, saved or filesystem uid is the account's.
PR="$T/procscan"
proc_status() { mkdir -p "$PR/$1"; printf 'Name:\t%s\nUid:\t%s\n' "$2" "$3" > "$PR/$1/status"; }
reset_procs() { rm -rf "$PR"; mkdir -p "$PR"; proc_status 1 systemd '0	0	0	0'; }
procs() { local out rc=0; out=$(PROC_ROOT="$PR"; host_account_processes "$1") || rc=$?; printf '%s:%s' "$rc" "$(paste -sd' ' - <<<"$out")"; }
cat > "$T/bin/getent" <<'EOF'
#!/usr/bin/env bash
[ "$1" = passwd ] && [ "$2" = rs-probe ] && echo "rs-probe:x:990:990::/home/rs-probe:/bin/bash"
[ "$1" = passwd ] && [ "$2" = rs-probe ] || exit 2
EOF
chmod +x "$T/bin/getent"

reset_procs
result "no process of the account" "1:" "$(procs rs-probe)"
proc_status 200 job '990	990	990	990'
result "a process running as the account is found" "0:200" "$(procs rs-probe)"
reset_procs; proc_status 201 setuid '990	0	990	0'
result "a process with only its real uid is found" "0:201" "$(procs rs-probe)"
reset_procs; proc_status 202 dropped '0	0	990	0'
result "a process with only its saved uid is found" "0:202" "$(procs rs-probe)"
reset_procs; proc_status 203 other '991	991	991	991'
result "another account's process is not counted" "1:" "$(procs rs-probe)"
rm -rf "$PR"; mkdir -p "$PR"
result "a process table with nothing readable cannot be judged" "2:" "$(procs rs-probe)"
reset_procs; mkdir -p "$PR/204"; printf 'Name:\tbroken\n' > "$PR/204/status"
result "a status without a Uid line cannot be judged" "2:" "$(procs rs-probe)"
reset_procs
result "an account that does not exist has no processes to find" "1:" "$(procs rs-nobody)"
proc_status 205 locked '990	990	990	990'; chmod 0000 "$PR/205/status"
result "a status that exists but cannot be read cannot be judged" "2:" "$(procs rs-probe)"
chmod 0644 "$PR/205/status"; reset_procs
printf '#!/usr/bin/env bash\nexit 3\n' > "$T/bin/getent"
result "a failing account lookup cannot be judged" "2:" "$(procs rs-probe)"
rm -f "$T/bin/getent"

echo
echo '== files the runner writes, read safely or not at all =='

RJ="$T/runner-json"
mkdir -p "$RJ/good/bin" "$RJ/bindir" "$RJ/link/bin" "$RJ/fifo/bin" "$RJ/big/bin" "$RJ/deep/bin" "$RJ/type/bin" "$RJ/ctl"
printf '\xef\xbb\xbf{"agentName": "a", "gitHubUrl": "https://github.com/o/r", "workFolder": "/w"}' > "$RJ/good/.runner"
printf '{"libraries": {"Runner.Listener/2.338.0": {}}}' > "$RJ/good/bin/Runner.Listener.deps.json"
ln -s "$RJ/good/.runner" "$RJ/link/.runner"
ln -s "$RJ/good/bin" "$RJ/bindir/bin"
mkfifo "$RJ/fifo/.runner" "$RJ/fifo/bin/Runner.Listener.deps.json"
# Valid, and matching, but past the size limit: only the limit refuses it.
python3 -c 'import json; print(json.dumps({"agentName": "a", "gitHubUrl": "https://github.com/o/r", "workFolder": "/w", "pad": " " * 2000000}))' > "$RJ/big/.runner"
python3 -c 'print("[" * 200000)' > "$RJ/deep/.runner"
python3 -c 'print("[" * 200000)' > "$RJ/deep/bin/Runner.Listener.deps.json"
# A list holding the right name would yield a version if the shape were
# not checked.
printf '{"libraries": ["Runner.Listener/2.338.0"]}' > "$RJ/type/bin/Runner.Listener.deps.json"
printf '[]' > "$RJ/type/.runner"
printf '{"agentName": "a\\u001b[2J", "gitHubUrl": "https://github.com/o/r\\u001b]0;x\\u0007", "workFolder": "/w"}' > "$RJ/ctl/.runner"

# shellcheck disable=SC2016 # the inner shell expands these
reg() { local out rc=0; out=$(timeout 10 bash -c '. "$1/fabric/fabric-lib.sh"; . "$1/fabric/host-lib.sh"; host_registration_state "$2" o/r a /w' _ "$ROOT" "$1" 2>&1) || rc=$?; printf '%s' "$rc"; }
# shellcheck disable=SC2016 # the inner shell expands these
ver() { local rc=0; timeout 10 bash -c '. "$1/fabric/fabric-lib.sh"; . "$1/fabric/host-lib.sh"; host_runner_version "$2"' _ "$ROOT" "$1" >/dev/null 2>&1 || rc=$?; printf '%s' "$rc"; }
result "a matching registration is ok"                 0 "$(reg "$RJ/good")"
result "a .runner that is a symlink is not followed"   2 "$(reg "$RJ/link")"
result "a .runner that is a FIFO is not waited on"     2 "$(reg "$RJ/fifo")"
result "an oversized .runner is refused"               2 "$(reg "$RJ/big")"
result "a deeply nested .runner is 'cannot tell'"      2 "$(reg "$RJ/deep")"
result "a .runner that is not an object is 'cannot tell'" 2 "$(reg "$RJ/type")"
result "a manifest reached through a symlinked bin/ is not followed" 2 "$(ver "$RJ/bindir")"
result "a manifest read safely gives the version"      0 "$(ver "$RJ/good")"
result "a manifest that is a FIFO is not waited on"    2 "$(ver "$RJ/fifo")"
result "a deeply nested manifest is 'cannot tell'"     2 "$(ver "$RJ/deep")"
result "a manifest with the wrong shape is 'cannot tell'" 2 "$(ver "$RJ/type")"
out=$(bash -c '. "$1/fabric/fabric-lib.sh"; . "$1/fabric/host-lib.sh"; host_registration_state "$2" o/r a /w' _ "$ROOT" "$RJ/ctl" 2>&1)
result "what .runner says is printed with control characters escaped" yes \
    "$(printf '%s' "$out" | grep -q "$(printf '\033')" && echo no || echo yes)"

echo
echo '== mode comparison =='

m() { host_mode_eq "$1" "$2" && echo same || echo differs; }
result "0750 equals 750"       same    "$(m 0750 750)"
result "0750 differs from 755" differs "$(m 0750 755)"
result "0000 equals 0"         same    "$(m 0000 0)"

echo
printf 'result: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
