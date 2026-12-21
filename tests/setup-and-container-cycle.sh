#!/usr/bin/env bash

# Many command lines in this file are in single quotes because the shell in
# the container or on the device must expand them, not this shell.
# shellcheck disable=SC2016

set -euo pipefail

# Setup and container cycle test
#
# Runs the setup script and then takes the container through its whole cycle
# on this machine: a first setup with a command piped into the container's
# shell, checks of the hardening from inside the container, an SSH login from
# the container to a server on the host, a stop, a start, a second setup, and
# the README's uninstall commands. After each step it checks what the step
# must have left on the host, and it stops at the first check that fails.
#
# The workflow .github/workflows/container-cycle.yml runs this script on a
# GitHub runner. To run it by hand, as the regular user who would run the
# setup script:
#
#   tests/setup-and-container-cycle.sh
#
# The test uses sudo, as the setup script does. It needs root to try the setup
# as root and to give the host a second IP address.
#
# The test creates and removes everything that the setup script creates, the
# SSH key included, and it ends Podman's pause process, which every container
# of the user depends on. It therefore refuses to run where the container is
# set up or where Podman has a container.

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SETUP="$REPO/podman-disposable-container.sh"

# The names and paths that the setup script, disposable.container and the
# Containerfile use.
SERVICE="disposable.service"
CONTAINER="disposable"
IMAGE="localhost/disposable:alpine"
BASE_IMAGE="docker.io/library/alpine:latest"
IMAGE_LABEL="built-by=podman-disposable-container"
SECRET="disposable-ssh-key"
SSH_KEY="$HOME/.ssh/disposable_ed25519"
BUILD_DIR="$HOME/containers/disposable"
UNIT_DIR="$HOME/.config/containers/systemd"
UNIT_FILE="$UNIT_DIR/disposable.container"
DROPIN_DIR="$UNIT_DIR/disposable.container.d"
CONTAINER_HOME="/home/disposable-container"
CONTAINER_KEY="$CONTAINER_HOME/.ssh/disposable_ed25519"

# The container cannot reach the host through the address that the two share,
# so the SSH server that stands in for a device on the network needs a second
# address on the host. The test adds this one to the loopback interface. It is
# from a range that is reserved for documentation, so no real network uses it.
TEST_ADDR="192.0.2.1"
SSHD_PORT=20222
DEVICE_NAME="test-device"
HOST_USER="$(id -un)"

# The test calls systemctl --user and Podman itself, and they need the same
# two variables that the setup script sets.
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
export DBUS_SESSION_BUS_ADDRESS="${DBUS_SESSION_BUS_ADDRESS:-unix:path=${XDG_RUNTIME_DIR}/bus}"

# sort and comm must order names in the same way, whatever the user's locale.
export LC_ALL=C

step() {
    echo
    echo "=== $*"
}

fail() {
    echo
    echo "FAILED: $*" >&2
    exit 1
}

# Fails unless the second argument, the value found, equals the third. The
# first argument names the value in the failure message.
expect_equal() {
    [ "$2" = "$3" ] || fail "$1: expected '$3', found '$2'."
}

# Runs a shell command line in the container. Further arguments become the
# positional parameters of that command line.
in_container() {
    podman exec "$CONTAINER" sh -c "$1" sh "${@:2}"
}

[ "$(id -u)" -ne 0 ] \
    || fail "Run this test as the regular user who would run the setup script, not as root."

# Debian has sshd in /usr/sbin, which is not in a regular user's PATH.
SSHD="$(command -v sshd || true)"
[ -n "$SSHD" ] || SSHD="/usr/sbin/sshd"
[ -x "$SSHD" ] \
    || fail "The program 'sshd' was not found. Debian has it in the package openssh-server."

for path in "$SSH_KEY" "$SSH_KEY.pub" "$UNIT_FILE" "$DROPIN_DIR" "$BUILD_DIR"; do
    [ ! -e "$path" ] \
        || fail "$path already exists. This test creates and removes the setup's files, so it does not run where the container is set up."
done

# Podman is missing on a host where the setup script has never run, and such a
# host has none of the following.
if command -v podman >/dev/null 2>&1; then
    [ -z "$(podman ps --all --quiet)" ] \
        || fail "Podman has a container here. The test ends Podman's pause process, which a running container depends on, so it does not run here."
    ! podman secret exists "$SECRET" \
        || fail "The Podman secret $SECRET already exists. The test replaces and removes it, so it does not run here."
    for image in "$IMAGE" "$BASE_IMAGE"; do
        ! podman image exists "$image" \
            || fail "The image $image already exists. The README's uninstall commands remove it, so the test does not run here."
    done
fi

! ip -4 -o addr show | grep -F " $TEST_ADDR/" >/dev/null \
    || fail "The host already has the address $TEST_ADDR. The test adds and removes that address."

sudo true || fail "sudo did not work. The test and the setup script both need it."

# The setup script creates these directories when they are missing. The test
# removes at its end the ones that are missing here, if they are empty then.
MISSING_DIRS=()
for dir in "$UNIT_DIR" "$HOME/.config/containers" "$HOME/containers" "$HOME/.ssh"; do
    [ -d "$dir" ] || MISSING_DIRS+=("$dir")
done

# The test's files: the outputs it searches, the SSH server's configuration
# and log, and a stand-in for sudo.
WORK_DIR="$(mktemp -d)"

# Set from the first call of the setup script, after which something that the
# script created may be on the host, until the uninstall commands have removed
# it.
INSTALLED=0

# Set while the host has the test's address.
TEST_ADDR_ADDED=0

# The process ID of the test's SSH server while it runs.
SSHD_PID=""

# Removes what the setup script creates, without a message when a part is
# already gone. The first seven commands are the README's uninstall commands.
# The rest covers what a test that stopped halfway can leave: a container that
# the service did not start, and an image without a tag.
remove_setup() {
    systemctl --user stop "$SERVICE"
    rm -rf "$UNIT_FILE" "$DROPIN_DIR"
    systemctl --user daemon-reload
    podman secret rm "$SECRET"
    podman rmi "$IMAGE" "$BASE_IMAGE"
    rm -rf "$BUILD_DIR"
    rm -f "$SSH_KEY" "$SSH_KEY.pub"
    podman rm --force "$CONTAINER"
    podman image prune --force --filter "label=$IMAGE_LABEL"
    systemctl --user reset-failed "$SERVICE"
} >/dev/null 2>&1

# A test that fails or is interrupted leaves nothing behind either: not the
# SSH server, not the host's second address, and nothing of the setup.
on_exit() {
    local status=$? dir

    # A second signal must not end the handler before it has cleaned up.
    trap - EXIT
    trap '' HUP INT TERM
    set +e

    if [ "$status" -ne 0 ] && [ "$INSTALLED" -eq 1 ] && command -v podman >/dev/null 2>&1; then
        step "The test failed. The state of the service and of Podman follows."
        systemctl --user status "$SERVICE" --no-pager --full 2>&1 | tail -n 25
        podman ps --all 2>&1
        podman images --all 2>&1
        if [ -s "$WORK_DIR/sshd-log" ]; then
            echo "The last lines of the SSH server's log:"
            tail -n 15 "$WORK_DIR/sshd-log"
        fi
    fi

    if [ -n "$SSHD_PID" ]; then
        kill "$SSHD_PID" 2>/dev/null
        wait "$SSHD_PID" 2>/dev/null
    fi
    [ "$TEST_ADDR_ADDED" -eq 0 ] || sudo ip addr del "$TEST_ADDR/32" dev lo
    [ "$INSTALLED" -eq 0 ] || remove_setup
    for dir in "${MISSING_DIRS[@]}"; do
        rmdir "$dir" 2>/dev/null
    done
    rm -rf "$WORK_DIR"

    exit "$status"
}
trap on_exit EXIT

# A signal alone would end the shell without the exit status that tells the
# handler above that the test did not finish.
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# A stand-in for sudo that records its arguments and fails. The setup script
# calls sudo only to install packages, so with this stand-in first in PATH a
# record shows that the script went on to that step.
mkdir "$WORK_DIR/sudo-stand-in"
cat >"$WORK_DIR/sudo-stand-in/sudo" <<EOF
#!/bin/sh
echo "\$*" >>"$WORK_DIR/sudo-calls"
exit 1
EOF
chmod +x "$WORK_DIR/sudo-stand-in/sudo"

# Runs a command that must fail with exit status 1 and print the given text.
# The command reads nothing, so that a setup script that wrongly goes on to
# the end does not wait for input to its shell.
expect_refusal() {
    local text="$1" status=0
    shift
    "$@" >"$WORK_DIR/refusal-output" 2>&1 </dev/null || status=$?
    cat "$WORK_DIR/refusal-output"
    [ "$status" -eq 1 ] || fail "Expected exit status 1, found $status."
    grep -F -- "$text" "$WORK_DIR/refusal-output" >/dev/null \
        || fail "The output lacks the text '$text'."
}

setup_with_argument() {
    PATH="$WORK_DIR/sudo-stand-in:$PATH" "$SETUP" "$1"
}

setup_from_a_pipe() {
    PATH="$WORK_DIR/sudo-stand-in:$PATH" bash <"$SETUP"
}

# Neither path exists, so systemctl --user finds no systemd instance.
setup_without_user_instance() {
    XDG_RUNTIME_DIR="$WORK_DIR/no-runtime-dir" \
        DBUS_SESSION_BUS_ADDRESS="unix:path=$WORK_DIR/no-runtime-dir/bus" \
        PATH="$WORK_DIR/sudo-stand-in:$PATH" "$SETUP"
}

# Prints the fingerprint of the key in the given file.
fingerprint() {
    ssh-keygen -l -f "$1" | awk '{ print $2 }'
}

# Prints the names that a hosts file gives to addresses, one on each line.
names_in_hosts_file() {
    awk '{ sub(/#.*/, "") } { for (i = 2; i <= NF; i++) print $i }' | sort -u
}

# Prints the first bytes that the given address sends on the SSH server's
# port, as the container receives them. An SSH server begins with "SSH-2.0",
# so the output shows whether the connection reached the server on the host.
greeting_through() {
    in_container "nc -w 3 $1 $SSHD_PORT </dev/null | head -c 7" 2>/dev/null || true
}

step "Host"
echo "$(sed -n 's/^PRETTY_NAME="\(.*\)"$/\1/p' /etc/os-release), kernel $(uname -r), user $HOST_USER"
echo "systemd user instance: $(systemctl --user is-system-running 2>&1 || true)"
echo "Podman: $(podman --version 2>/dev/null || echo "not installed")"

step "The setup script stops at what it cannot do, before it changes anything"

# A setup script that wrongly goes on may create something before the checks
# below notice it.
INSTALLED=1

setup_with_argument --help >"$WORK_DIR/help-output" </dev/null \
    || fail "The setup script failed at --help."
cat "$WORK_DIR/help-output"
grep -F "Usage:" "$WORK_DIR/help-output" >/dev/null || fail "--help printed no usage text."

expect_refusal "Unknown argument" setup_with_argument --no-such-option
expect_refusal "cannot run from a pipe" setup_from_a_pipe
expect_refusal "systemd user instance" setup_without_user_instance
expect_refusal "regular user" sudo "$SETUP"

[ ! -e "$WORK_DIR/sudo-calls" ] \
    || fail "The setup script went on to install packages: sudo $(head -n 1 "$WORK_DIR/sudo-calls")"
for path in "$SSH_KEY" "$UNIT_FILE" "$BUILD_DIR"; do
    [ ! -e "$path" ] || fail "A setup that stopped has created $path."
done

step "First setup, with a command piped into the container's shell"

# The container's shell computes the number, so the test cannot mistake an
# echo of the command for its output.
echo 'echo "first-shell-$((6 * 7))"' | "$SETUP" 2>&1 | tee "$WORK_DIR/first-setup-output" \
    || fail "The first setup failed."
grep -Fx "first-shell-42" "$WORK_DIR/first-setup-output" >/dev/null \
    || fail "The container's shell did not run the command that was piped into the setup script."

# These lines only describe the host in the test's output, so a Podman that
# lacks one of the fields must not fail the test.
echo
podman --version
podman info --format 'pasta: {{.Host.Pasta.Package}}' || true
podman info --format 'runtime: {{.Host.OCIRuntime.Package}}, cgroups {{.Host.CgroupsVersion}} with {{.Host.CgroupManager}}' || true

expect_equal "State of the service" "$(systemctl --user is-active "$SERVICE" || true)" "active"
expect_equal "Unit in the container's label" \
    "$(podman container inspect -f '{{index .Config.Labels "PODMAN_SYSTEMD_UNIT"}}' "$CONTAINER")" "$SERVICE"
expect_equal "Mode of the private key" "$(stat -c %a "$SSH_KEY")" "600"
expect_equal "Mode of $BUILD_DIR" "$(stat -c %a "$BUILD_DIR")" "700"
[ -f "$SSH_KEY.pub" ] || fail "The setup created no public key file."
podman secret exists "$SECRET" || fail "The setup created no Podman secret."

KEY_FINGERPRINT="$(fingerprint "$SSH_KEY.pub")"
FIRST_IMAGE="$(podman image inspect -f '{{.Id}}' "$IMAGE")"

step "The container runs as an unprivileged user that cannot gain privileges"

expect_equal "User in the container" "$(in_container 'echo "$(id -u) $(id -un)"')" "1000 disposable-container"

# With RunInit=true the first process is Podman's init program, and sleep is
# its child.
[ "$(in_container 'cat /proc/1/comm')" != "sleep" ] \
    || fail "The container's first process is sleep and not Podman's init program."

PROCESS_STATUS="$(in_container 'grep -E "^(Cap(Inh|Prm|Eff|Bnd|Amb)|NoNewPrivs|Seccomp):" /proc/self/status')"
echo "$PROCESS_STATUS"
for capability_set in CapInh CapPrm CapEff CapBnd CapAmb; do
    expect_equal "$capability_set" \
        "$(awk -v key="$capability_set:" '$1 == key { print $2 }' <<<"$PROCESS_STATUS")" "0000000000000000"
done
expect_equal "NoNewPrivs" "$(awk '$1 == "NoNewPrivs:" { print $2 }' <<<"$PROCESS_STATUS")" "1"

# The value 2 means that a seccomp filter applies to the process.
expect_equal "Seccomp" "$(awk '$1 == "Seccomp:" { print $2 }' <<<"$PROCESS_STATUS")" "2"

expect_equal "Mode and owner of the key in the container" \
    "$(in_container "stat -c '%a %u %g' $CONTAINER_KEY")" "400 1000 1000"
expect_equal "Fingerprint of the key in the container" \
    "$(in_container "ssh-keygen -l -f $CONTAINER_KEY" | awk '{ print $2 }')" "$KEY_FINGERPRINT"

step "The container's user can write only to /tmp and can run nothing from it"

for dir in "$CONTAINER_HOME" /etc /var/tmp /run /dev /dev/shm; do
    ! in_container "touch $dir/written-by-the-test" 2>/dev/null \
        || fail "The container's user can create a file in $dir."
done
in_container 'touch /tmp/written-by-the-test' \
    || fail "The container's user cannot create a file in /tmp."

TMP_OPTIONS="$(in_container 'awk "\$2 == \"/tmp\" { print \$4 }" /proc/mounts')"
echo "/tmp is mounted with: $TMP_OPTIONS"
for option in rw noexec nosuid nodev size=16384k; do
    case ",$TMP_OPTIONS," in
        *",$option,"*) ;;
        *) fail "/tmp is mounted without the option $option." ;;
    esac
done

in_container 'cp /bin/busybox /tmp/copied-by-the-test' \
    || fail "The container's user cannot copy a program to /tmp."
! in_container '/tmp/copied-by-the-test true' 2>/dev/null \
    || fail "The container ran a program from /tmp."
in_container 'rm /tmp/copied-by-the-test /tmp/written-by-the-test'

expect_equal "Character devices in /dev" \
    "$(in_container 'find /dev -maxdepth 1 -type c | sort' | tr '\n' ' ')" \
    "/dev/full /dev/null /dev/random /dev/tty /dev/urandom /dev/zero "
expect_equal "Block devices in /dev" "$(in_container 'find /dev -type b')" ""

step "The kernel interfaces that the unit masks are hidden in the container"

IFS=: read -r -a MASKED_PATHS < <(sed -n 's/^Mask=//p' "$REPO/disposable.container")
[ "${#MASKED_PATHS[@]}" -gt 0 ] || fail "disposable.container has no Mask= line."

# Podman masks a file by mounting /dev/null on it, which is the character
# device 1:3, and a directory by mounting an empty tmpfs on it. A path that the
# host's kernel lacks is absent in the container too. The file system's type
# is the test for a directory, because a listing cannot tell an empty
# directory from one that the user is not allowed to read.
UNMASKED="$(in_container '
    for path in "$@"; do
        if [ -d "$path" ]; then
            [ "$(stat -f -c %T "$path")" = "tmpfs" ] || echo "$path"
        elif [ -e "$path" ]; then
            [ "$(stat -c %t:%T "$path")" = "1:3" ] || echo "$path"
        fi
    done' "${MASKED_PATHS[@]}")"
expect_equal "Paths of the Mask= line that are not masked" "$UNMASKED" ""
echo "Checked ${#MASKED_PATHS[@]} paths."

step "The container's network has no IPv6, no name lookups and none of the host's names"

expect_equal "Global IPv6 addresses in the container" "$(in_container 'ip -6 addr show scope global')" ""

# A lookup goes to the name server over UDP, which pasta does not carry.
! in_container 'timeout 60 getent hosts example.com' >/dev/null 2>&1 \
    || fail "A name lookup worked in the container, so UDP is not off."

# The image's own /etc/hosts has the two localhost names, so a host that has
# them too does not show that the host's file reached the container.
HOST_NAMES="$(names_in_hosts_file </etc/hosts | grep -v -x -E 'localhost|localhost\.localdomain' || true)"
CONTAINER_NAMES="$(in_container 'cat /etc/hosts' | names_in_hosts_file)"
expect_equal "Names from the host's /etc/hosts in the container" \
    "$(comm -12 <(echo "$HOST_NAMES") <(echo "$CONTAINER_NAMES"))" ""
echo "Looked for these names from the host's /etc/hosts: $(echo "$HOST_NAMES" | tr '\n' ' ')"

step "An SSH server on a second address of the host stands in for a device"

sudo ip addr add "$TEST_ADDR/32" dev lo
TEST_ADDR_ADDED=1

# The server runs as the user who runs the test, so it can log in that user
# only, and only with the container's key. It listens on every address of the
# host, because the checks below need it on the addresses through which the
# container must not reach the host.
#
# UsePAM is off because a server without root cannot open a PAM session.
# StrictModes is off because it makes the server check the modes of the
# user's home directory, which has nothing to do with this test.
ssh-keygen -q -t ed25519 -N "" -f "$WORK_DIR/sshd-host-key"
cp "$SSH_KEY.pub" "$WORK_DIR/authorized-keys"
cat >"$WORK_DIR/sshd-config" <<EOF
Port $SSHD_PORT
ListenAddress 0.0.0.0
HostKey $WORK_DIR/sshd-host-key
PidFile none
AuthorizedKeysFile $WORK_DIR/authorized-keys
AuthenticationMethods publickey
AllowUsers $HOST_USER
UsePAM no
StrictModes no
LogLevel VERBOSE
EOF
"$SSHD" -D -e -f "$WORK_DIR/sshd-config" >"$WORK_DIR/sshd-log" 2>&1 &
SSHD_PID=$!

# The server's log shows when it is ready. A connection would show it too,
# but OpenSSH counts a connection that does not log in against the address it
# came from, and refuses that address after enough of them.
SERVER_LISTENS=0
for _ in $(seq 1 50); do
    if grep -F "Server listening on" "$WORK_DIR/sshd-log" >/dev/null; then
        SERVER_LISTENS=1
        break
    fi
    sleep 0.1
done
[ "$SERVER_LISTENS" -eq 1 ] || fail "The test's SSH server did not start: $(cat "$WORK_DIR/sshd-log")"
echo "The SSH server listens on port $SSHD_PORT, and the host has the address $TEST_ADDR."

step "An SSH login from the container to the device"

LOGIN_OUTPUT="$(in_container "ssh -o BatchMode=yes -p $SSHD_PORT $HOST_USER@$TEST_ADDR 'echo device-says-\$((6 * 7))'" 2>&1)" \
    || fail "The SSH login failed: $LOGIN_OUTPUT"
echo "$LOGIN_OUTPUT"
grep -Fx "device-says-42" <<<"$LOGIN_OUTPUT" >/dev/null \
    || fail "The command did not run on the device."
in_container "grep -F '$TEST_ADDR' /tmp/known_hosts" >/dev/null \
    || fail "ssh did not record the device's key in /tmp/known_hosts."

step "The container reaches the host through no address but the second one"

SHARED_ADDR="$(in_container 'ip -4 -o addr show scope global | awk "{ print \$4 }" | cut -d/ -f1 | head -n 1')"
GATEWAY="$(in_container 'ip -4 route show default | awk "{ print \$3 }" | head -n 1')"
[ -n "$SHARED_ADDR" ] || fail "The container has no IPv4 address."
[ -n "$GATEWAY" ] || fail "The container has no default route."
ip -4 -o addr show | grep -F " $SHARED_ADDR/" >/dev/null \
    || fail "The container's address $SHARED_ADDR is not an address of the host."

# pasta can map the gateway's address and the address 169.254.1.2 to the
# host. The unit turns off both, and the shared address leads to the container
# itself. The login above has shown that the server answers, so silence here
# means that the connection did not reach the host.
for addr in "$SHARED_ADDR" "$GATEWAY" 169.254.1.2; do
    expect_equal "Greeting through $addr" "$(greeting_through "$addr")" ""
done
echo "No answer through the shared address $SHARED_ADDR, the gateway $GATEWAY and 169.254.1.2."

step "The limits on memory, CPU time and processes"

# The files of the control group show what the kernel enforces, where
# systemctl show would only repeat the unit's settings.
SERVICE_CGROUP="/sys/fs/cgroup$(systemctl --user show "$SERVICE" -p ControlGroup --value)"
CONTAINER_CGROUP="/sys/fs/cgroup$(podman container inspect -f '{{.State.CgroupPath}}' "$CONTAINER")"
expect_equal "memory.max of the service" "$(cat "$SERVICE_CGROUP/memory.max")" "134217728"
expect_equal "memory.swap.max of the service" "$(cat "$SERVICE_CGROUP/memory.swap.max")" "0"
expect_equal "cpu.max of the service" "$(cat "$SERVICE_CGROUP/cpu.max")" "100000 100000"
expect_equal "pids.max of the container" "$(cat "$CONTAINER_CGROUP/pids.max")" "32"

# The service's limits bind a shell that podman exec starts only if its
# process is in the service's control group.
podman exec --detach "$CONTAINER" sleep 86399 >/dev/null
EXEC_IN_CGROUP=0
for _ in $(seq 1 50); do
    while IFS= read -r pid; do
        if [ "$({ tr '\0' ' ' <"/proc/$pid/cmdline"; } 2>/dev/null)" = "sleep 86399 " ]; then
            EXEC_IN_CGROUP=1
        fi
    done < <(find "$SERVICE_CGROUP" -name cgroup.procs -exec cat {} +)
    [ "$EXEC_IN_CGROUP" -eq 0 ] || break
    sleep 0.1
done
[ "$EXEC_IN_CGROUP" -eq 1 ] \
    || fail "A process that podman exec started is not in the service's control group."
echo "The limits are in force, and a process of podman exec is in the service's control group."

step "A stop ends the container at once and counts as a success"

STOP_STARTED="$(date +%s)"
systemctl --user stop "$SERVICE"
STOP_SECONDS=$(($(date +%s) - STOP_STARTED))

# Podman kills a container that has not ended 10 seconds after SIGTERM. A
# stop that takes that long shows that the container's first process did not
# pass the signal on to sleep.
[ "$STOP_SECONDS" -lt 5 ] || fail "The stop took $STOP_SECONDS seconds."
expect_equal "Result of the service" "$(systemctl --user show "$SERVICE" -p Result --value)" "success"
expect_equal "State of the service" "$(systemctl --user show "$SERVICE" -p ActiveState --value)" "inactive"
! podman container exists "$CONTAINER" || fail "The container still exists after the stop."
echo "The stop took $STOP_SECONDS seconds."

step "A start without a rebuild, as after a reboot"

# Rootless Podman keeps a pause process that holds its user namespace. After a
# reboot there is none, and the service's Podman must create the namespace
# with the setuid helper newuidmap, which a service that systemd has barred
# from gaining privileges cannot run. podman system migrate ends the pause
# process, so the start below happens in the state that a reboot leaves.
podman system migrate
systemctl --user start "$SERVICE" || fail "The service did not start."
expect_equal "State of the service" "$(systemctl --user is-active "$SERVICE" || true)" "active"
in_container true || fail "No command runs in the container after the start."
expect_equal "Image after the start" "$(podman image inspect -f '{{.Id}}' "$IMAGE")" "$FIRST_IMAGE"

step "A second setup keeps the key and the device's name, and replaces the image"

# The drop-in file gives the device a name, as the README describes. The
# command that is piped into the setup script logs in to the device by that
# name. ssh -n keeps ssh from reading the rest of the pipe.
mkdir -p "$DROPIN_DIR"
printf '[Container]\nAddHost=%s:%s\n' "$DEVICE_NAME" "$TEST_ADDR" >"$DROPIN_DIR/hosts.conf"

echo "ssh -n -o BatchMode=yes -p $SSHD_PORT $HOST_USER@$DEVICE_NAME 'echo second-login-\$((6 * 7))'" \
    | "$SETUP" 2>&1 | tee "$WORK_DIR/second-setup-output" \
    || fail "The second setup failed."
grep -Fx "second-login-42" "$WORK_DIR/second-setup-output" >/dev/null \
    || fail "The login to the device by its name did not work after the second setup."

expect_equal "Fingerprint of the key on the host" "$(fingerprint "$SSH_KEY.pub")" "$KEY_FINGERPRINT"
expect_equal "Fingerprint of the key in the container" \
    "$(in_container "ssh-keygen -l -f $CONTAINER_KEY" | awk '{ print $2 }')" "$KEY_FINGERPRINT"
[ -f "$DROPIN_DIR/hosts.conf" ] || fail "The second setup removed the drop-in file."

SECOND_IMAGE="$(podman image inspect -f '{{.Id}}' "$IMAGE")"
[ "$SECOND_IMAGE" != "$FIRST_IMAGE" ] || fail "The second setup did not build a new image."
! podman image exists "$FIRST_IMAGE" || fail "The image of the first setup still exists."
expect_equal "Number of images with the project's label" \
    "$(podman images --quiet --filter "label=$IMAGE_LABEL" | sort -u | wc -l)" "1"

step "The setup script leaves alone a container that the service did not start"

systemctl --user stop "$SERVICE"
podman create --name "$CONTAINER" "$IMAGE" true >/dev/null
expect_refusal "exists that disposable.service did not start" "$SETUP"
podman container exists "$CONTAINER" || fail "The setup script removed the other container."
podman rm "$CONTAINER" >/dev/null

step "The setup script stops at a key file that holds no key"

cp -p "$SSH_KEY" "$WORK_DIR/key-backup"
echo "not a key" >"$SSH_KEY"
expect_refusal "is not a valid SSH private key" "$SETUP"
cp -p "$WORK_DIR/key-backup" "$SSH_KEY"

# Neither refusal has changed what is installed: the service starts, and the
# secret still has the key.
systemctl --user start "$SERVICE" || fail "The service did not start after the refusals."
expect_equal "Fingerprint of the key in the container" \
    "$(in_container "ssh-keygen -l -f $CONTAINER_KEY" | awk '{ print $2 }')" "$KEY_FINGERPRINT"

step "The README's uninstall commands remove what the setup created"

# The commands are the first code block under the README's Uninstall heading.
awk '
    /^## Uninstall$/ { in_section = 1; next }
    in_section && /^```bash$/ { in_block = 1; next }
    in_block && /^```$/ { exit }
    in_block
' "$REPO/README.md" >"$WORK_DIR/uninstall-commands"
[ -s "$WORK_DIR/uninstall-commands" ] \
    || fail "README.md has no block of commands under the heading Uninstall."
cat "$WORK_DIR/uninstall-commands"
bash -euo pipefail "$WORK_DIR/uninstall-commands" || fail "An uninstall command failed."

! systemctl --user cat "$SERVICE" >/dev/null 2>&1 || fail "systemd still has $SERVICE."
for path in "$UNIT_FILE" "$DROPIN_DIR" "$BUILD_DIR" "$SSH_KEY" "$SSH_KEY.pub"; do
    [ ! -e "$path" ] || fail "$path is still there."
done
! podman container exists "$CONTAINER" || fail "The container is still there."
! podman secret exists "$SECRET" || fail "The Podman secret is still there."
for image in "$IMAGE" "$BASE_IMAGE"; do
    ! podman image exists "$image" || fail "The image $image is still there."
done
expect_equal "Images with the project's label" \
    "$(podman images --all --quiet --filter "label=$IMAGE_LABEL")" ""

INSTALLED=0

step "The setup and the container cycle passed."
