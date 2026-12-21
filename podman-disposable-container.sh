#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'EOF'
Set up the disposable container for the user who runs this script, and open a shell in it

Usage: ./podman-disposable-container.sh

Run it as a regular user. It uses sudo only to install packages.
Commands that are piped into it run in the container's shell.
EOF
}

# The script takes no arguments. It stops at any argument, because a mistyped
# option or a request for help must not start a setup.
if [ "$#" -gt 0 ]; then
    case "$1" in
        -h | --help | help)
            usage
            exit 0
            ;;
        *)
            echo "Error: Unknown argument: $1" >&2
            usage >&2
            exit 1
            ;;
    esac
fi

# The script reads Containerfile, policy.json and disposable.container from
# the directory of its own file. A script that bash reads from a pipe, as in
# "curl ... | bash", has no file, and bash then leaves BASH_SOURCE empty.
# Without this check SCRIPT_DIR would become the current directory, and the
# setup would use whatever files of those names it finds there.
if [ -z "${BASH_SOURCE[0]:-}" ] || [ ! -f "${BASH_SOURCE[0]}" ]; then
    echo "Error: This script cannot run from a pipe, because it reads the project's other files from its own directory. Download the whole project, then run ./podman-disposable-container.sh in it." >&2
    exit 1
fi
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# The container is rootless: the image, the secret and the systemd unit all
# belong to the user who runs this script. A run as root would set them up for
# root instead.
if [ "$(id -u)" -eq 0 ]; then
    echo "Error: Run this script as a regular user, not as root or with sudo." >&2
    exit 1
fi

# systemctl --user and rootless Podman need these two variables to connect to
# the user's systemd instance. They get their standard values when the
# environment lacks them.
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
export DBUS_SESSION_BUS_ADDRESS="${DBUS_SESSION_BUS_ADDRESS:-unix:path=${XDG_RUNTIME_DIR}/bus}"

# The user's systemd instance generates disposable.service and starts it, so
# the setup cannot finish without one. systemd runs it only while the user is
# logged in or has lingering enabled, so an account that was reached from
# another one with "su" or "sudo -u" may have none. The check comes before
# the packages are installed, so that a host where the setup cannot finish
# stays unchanged.
if ! systemctl --user show-environment >/dev/null 2>&1; then
    echo "Error: Cannot connect to your systemd user instance, which runs the container. Log in as this user at the console or over SSH instead of switching to it with su or sudo, or keep the instance running with: sudo loginctl enable-linger $(id -un)" >&2
    exit 1
fi

# uidmap provides the newuidmap and newgidmap helpers that rootless Podman needs
# to create its user namespace, passt provides pasta, which connects the
# container to the network, and catatonit is the init program that RunInit=true
# in disposable.container starts. Debian's podman package only recommends these
# three, so they are named here. openssh-client provides ssh-keygen.
if command -v apt-get >/dev/null 2>&1; then
    export DEBIAN_FRONTEND=noninteractive
    sudo apt-get update -y
    sudo apt-get install -y podman uidmap passt catatonit openssh-client
else
    echo "apt-get not found; skipping package installation."
fi

for cmd in podman newuidmap pasta ssh-keygen systemctl; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "Error: Required command '$cmd' not found. Install it and re-run." >&2
        exit 1
    fi
done

# The service starts its container with "podman run --name disposable
# --replace", which removes any existing container of that name. Podman labels
# a container with the systemd unit that started it, so a container named
# disposable without the label of disposable.service belongs to something
# else, and the script stops before the service can remove it.
if podman container exists disposable; then
    CONTAINER_UNIT="$(podman container inspect -f '{{index .Config.Labels "PODMAN_SYSTEMD_UNIT"}}' disposable)"
    if [ "$CONTAINER_UNIT" != "disposable.service" ]; then
        echo "Error: A container named 'disposable' exists that disposable.service did not start. Setup would replace it. Remove or rename it and re-run." >&2
        exit 1
    fi
fi

# The image is built from ~/containers/disposable, which receives a copy of the
# Containerfile and policy.json. A checkout in that directory cannot work: cp
# refuses to copy a file onto itself, and the README's uninstall commands
# delete the directory.
if [ "$SCRIPT_DIR" -ef "$HOME/containers/disposable" ]; then
    echo "Error: Setup keeps its build files in ~/containers/disposable, so the project cannot be checked out there. Move it to another directory and re-run." >&2
    exit 1
fi

# Quadlet reads a user's unit files from ~/.config/containers/systemd.
#
# A directory gets mode 700 only when this script creates it. One that already
# exists keeps its mode, because the user or other software may depend on it.
for dir in ~/containers/disposable ~/.config/containers/systemd ~/.ssh; do
    if [ ! -d "$dir" ]; then
        mkdir -p "$dir"
        chmod 700 "$dir"
    fi
done

cp "$SCRIPT_DIR/Containerfile" ~/containers/disposable/Containerfile
cp "$SCRIPT_DIR/policy.json" ~/containers/disposable/policy.json

# An existing key is kept, because the devices that already trust it would
# reject a new one.
SSH_KEY="$HOME/.ssh/disposable_ed25519"
if [ ! -f "$SSH_KEY" ]; then
    ssh-keygen -t ed25519 -N "" -f "$SSH_KEY" -C "disposable-key"
fi
chmod 600 "$SSH_KEY"

# Without this check a damaged key file would be stored in the secret, and the
# fault would show only as ssh's "invalid format" error inside the container.
# ssh-keygen -l needs no passphrase, so a key with a passphrase passes. The key
# is read through /dev/stdin because ssh-keygen, when given the file's own
# path, falls back to the .pub file next to it and then accepts a damaged
# private key.
if ! ssh-keygen -l -f /dev/stdin <"$SSH_KEY" >/dev/null 2>&1; then
    echo "Error: $SSH_KEY is not a valid SSH private key. Move it away and re-run to generate a new one." >&2
    exit 1
fi

# The user copies the public key to each device, so a missing .pub file is
# derived from the private key. ssh-keygen reads from /dev/null because, on a
# host with neither a terminal nor a display, it would otherwise read a
# passphrase from standard input and so take a line of the commands that are
# piped into this script for the container's shell. The public key of a key
# with a passphrase therefore cannot be derived here. That only produces a
# warning, because the container does not need the .pub file.
if [ ! -f "$SSH_KEY.pub" ]; then
    if PUBLIC_KEY="$(ssh-keygen -y -f "$SSH_KEY" </dev/null)"; then
        printf '%s\n' "$PUBLIC_KEY" >"$SSH_KEY.pub"
    else
        echo "Warning: $SSH_KEY.pub is missing and could not be derived. Create it with: ssh-keygen -y -f $SSH_KEY > $SSH_KEY.pub" >&2
    fi
fi

# The build is the step most likely to fail, because it needs the network, so
# it runs before the secret and the unit file are replaced. A failed build then
# leaves the installed container, secret and unit as they were.
#
# --pull=always and --no-cache make every run fetch the current Alpine base and
# packages, so a re-run installs their security fixes. --signature-policy
# applies policy.json to this build only and leaves the user's own Podman policy
# unchanged.
podman build --pull=always --no-cache --signature-policy ~/containers/disposable/policy.json \
    -t localhost/disposable:alpine -f ~/containers/disposable/Containerfile ~/containers/disposable

# Creating the secret again on every run keeps it identical to the key file.
# --replace is needed because podman secret create otherwise fails when the
# name is already in use.
podman secret create --replace disposable-ssh-key "$SSH_KEY" >/dev/null

cp "$SCRIPT_DIR/disposable.container" ~/.config/containers/systemd/disposable.container

# Quadlet generates disposable.service from disposable.container only when
# systemd reloads its units.
systemctl --user daemon-reload

# Quadlet reports a unit file it rejects only to the journal, and systemd then
# has no disposable.service at all. Without this check, the only message a typo
# in disposable.container produces is "Unit disposable.service not found".
# The error line mentions drop-in files because Quadlet's own message names
# disposable.container even when the rejected key is in a drop-in file.
if ! systemctl --user cat disposable.service >/dev/null 2>&1; then
    echo "Error: Quadlet rejected disposable.container or one of its drop-in files:" >&2
    systemd-analyze --user --generators=true verify disposable.service >&2 || true
    exit 1
fi

# Quadlet reads other directories before ~/.config/containers/systemd, such as
# $XDG_RUNTIME_DIR/containers/systemd, and a disposable.container in one of
# them takes precedence. The service would then start that file's container,
# which has none of this unit's settings, and this script would still report
# success. -ef compares the files and not the path strings, because Quadlet
# reports the path with symbolic links resolved.
UNIT_FILE="$HOME/.config/containers/systemd/disposable.container"
UNIT_SOURCE="$(systemctl --user show disposable.service -p SourcePath --value)"
if [ ! "$UNIT_SOURCE" -ef "$UNIT_FILE" ]; then
    echo "Error: systemd generated disposable.service from $UNIT_SOURCE and not from $UNIT_FILE. Remove or rename that file and re-run." >&2
    exit 1
fi

# When the service fails to start, systemctl prints only a hint to look at the
# log. The status output includes the service's last log lines, and among them
# is Podman's own error message, for example for an invalid AddHost= value in
# a drop-in file. --full keeps a terminal from cutting those lines short.
if ! systemctl --user restart disposable.service; then
    systemctl --user status disposable.service --no-pager --full >&2 || true
    exit 1
fi

echo "Waiting for disposable container to start..."
is_running() {
    [ "$(podman inspect -f '{{.State.Running}}' disposable 2>/dev/null)" = "true" ]
}
RETRIES=30
until is_running || [ "$RETRIES" -le 0 ]; do
    sleep 0.5
    RETRIES=$((RETRIES - 1))
done

if ! is_running; then
    echo "Error: Timed out waiting for disposable container to become ready." >&2
    systemctl --user status disposable.service --no-pager || true
    exit 1
fi

# Every run builds a new image because the layer cache is off, so the image of
# the previous run loses its tag and nothing else ever deletes it. The label
# filter limits the deletion to untagged images built from this project's
# Containerfile. A failed deletion must not stop the script, because the
# container is already running at this point.
podman image prune --force --filter label=built-by=podman-disposable-container >/dev/null || true

# podman exec -t needs a terminal on standard input. Without one, for example
# when commands are piped into this script, a shell started with -t echoes its
# input and does not exit when the input ends.
if [ -t 0 ]; then
    podman exec -it disposable /bin/sh
else
    podman exec -i disposable /bin/sh
fi
