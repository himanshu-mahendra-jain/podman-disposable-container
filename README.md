# Podman Disposable Container

This project sets up a small disposable Alpine Linux container for SSH into devices on your local network, such as a Raspberry Pi, a router or a NAS. The container is rootless and hardened, and Podman runs it from a systemd Quadlet unit.

The setup script builds a local Alpine image whose only added package is an OpenSSH client, runs it as an unprivileged user, and gives it a dummy SSH key through a Podman secret. The container has a read-only root filesystem, no Linux capabilities, a minimal `/dev`, masked kernel interfaces, resource limits, and IPv4 TCP-only networking that maps no address to the host.

## Requirements

* The latest Debian or a Debian-based distribution such as Ubuntu, with the latest Podman. The script installs Podman, `uidmap`, `passt`, `catatonit` and `openssh-client` there with `apt-get`. On other distributions it skips that step, so install Podman, `uidmap`, `passt`, `catatonit` and `ssh-keygen` yourself first.
* A regular user account with systemd user services and an active user bus, which a login at the console or over SSH provides. The script stops before it changes anything when it cannot reach the user's systemd instance. It refuses to run as root and uses `sudo` only to install packages.

## Project Files

```text
.
├── .github/
│   ├── dependabot.yml               # Weekly updates for the workflows' actions
│   └── workflows/
│       ├── container-cycle.yml      # Runs the test below on a GitHub runner, on each pull request and weekly
│       └── lint.yml                 # Checks the scripts, the unit and policy.json
├── README.md
├── Containerfile                    # Alpine image definition
├── disposable.container             # Quadlet unit
├── podman-disposable-container.sh   # Setup script
├── policy.json                      # Podman image policy
└── tests/
    └── setup-and-container-cycle.sh # Runs the setup and the container's whole cycle, and checks each step
```

The setup script reads the other files from its own directory, so keep them together. For the same reason it cannot run from a pipe such as `curl ... | bash`. Do not put the checkout in `~/containers/disposable`, which the script uses for its build files.

## Installation

```bash
./podman-disposable-container.sh
```

The script takes no arguments, and `--help` prints a short usage text. It:

1. Installs Podman, `uidmap`, `passt`, `catatonit` and `openssh-client` with `apt-get` where it exists, then checks that `podman`, `newuidmap`, `pasta`, `ssh-keygen` and `systemctl` are available. It stops if a container named `disposable` exists that `disposable.service` did not start, because the service would replace it.
2. Copies `Containerfile` and `policy.json` to `~/containers/disposable/`.
3. Generates a dummy Ed25519 key without a passphrase at `~/.ssh/disposable_ed25519` (mode `0600`), unless one exists. It stops if an existing file is not a valid private key, and recreates a missing `.pub` file from the key.
4. Builds the image `localhost/disposable:alpine` without the layer cache, pulling the latest Alpine base and packages, and applies `policy.json` to this build only. If the build fails, the script stops here and an earlier installation stays as it was.
5. Creates the Podman secret `disposable-ssh-key` from the key, replacing an earlier one, and copies `disposable.container` to `~/.config/containers/systemd/`.
6. Runs `systemctl --user daemon-reload`, stops with Quadlet's error message if Quadlet rejects `disposable.container` or a drop-in file, and restarts `disposable.service`. It also stops if the service comes from another `disposable.container` that Quadlet reads first. If the service fails to start, it prints the service's status and last log lines.
7. Waits up to 15 seconds for the container to run.
8. Deletes the untagged images of earlier runs. It selects them by the label `built-by=podman-disposable-container`, so it deletes no other image.
9. Opens a shell with `podman exec -it disposable /bin/sh`, or with `-i` alone when its input is not a terminal.

You can re-run the script at any time. It copies the files again, keeps the existing `~/.ssh/disposable_ed25519`, recreates the secret, rebuilds the image, restarts the service, and deletes the image it replaced. The service does not start on its own after a reboot. To start it again without rebuilding, and to open a shell in it:

```bash
systemctl --user start disposable.service
podman exec -it disposable /bin/sh
```

## Container Image

* Base: `docker.io/library/alpine:latest`, with `openssh-client` as the only added package
* User: `disposable-container` (UID/GID 1000), home and working directory `/home/disposable-container`
* Tag: `localhost/disposable:alpine`, used with `Pull=never` so the service never pulls images
* Main process: `sleep infinity` under Podman's init program (`RunInit=true`). It only keeps the container running; you attach shells with `podman exec`.

### SSH Configuration

`/home/disposable-container/.ssh/config`:

```text
Host *
    IdentityFile /home/disposable-container/.ssh/disposable_ed25519
    IdentitiesOnly yes
    StrictHostKeyChecking accept-new
    UserKnownHostsFile /tmp/known_hosts
    ConnectTimeout 10
```

Podman mounts the key from the `disposable-ssh-key` secret at `/home/disposable-container/.ssh/disposable_ed25519` (UID/GID 1000, mode `0400`), so the image never contains it. The image has only an empty placeholder at that path, which gives the secret a mount point on the read-only root filesystem. `ssh` records known hosts in `/tmp/known_hosts`, and they are lost when the container is recreated.

## Connecting to Devices

To allow key login, add the contents of `~/.ssh/disposable_ed25519.pub` to `~/.ssh/authorized_keys` on each device.

UDP is disabled, so name lookups fail. Connect by IP address:

```bash
ssh pi@192.168.1.50
```

To use names instead, create the drop-in file `~/.config/containers/systemd/disposable.container.d/hosts.conf` with one `AddHost=` line per device:

```ini
[Container]
AddHost=pi:192.168.1.50
AddHost=nas:192.168.1.20
```

Then run `systemctl --user daemon-reload` and `systemctl --user restart disposable.service`. `ssh pi@pi` now works without a name lookup, and the setup script leaves the file alone, so the names survive a re-run. mDNS names such as `raspberrypi.local` are not available. Give each device a static IP address or a DHCP reservation so the entries stay valid.

## Hardening

| Area | Setting |
| --- | --- |
| Privileges | Rootless Podman, non-root user, `DropCapability=all`, `NoNewPrivileges=true` |
| Filesystem | `ReadOnly=true`, `ReadOnlyTmpfs=false`; the user can write only to `/tmp`, a 16 MB tmpfs with `noexec,nosuid,nodev`; no volumes or host directories |
| Resources | `PidsLimit=32`, `MemoryMax=128M`, `MemorySwapMax=0`, `CPUQuota=100%` |
| Devices | Only the `/dev` nodes Podman creates by default (`null`, `zero`, `full`, `random`, `urandom`, `tty`) |
| Kernel interfaces | Masked: `/proc/{acpi,kcore,keys,latency_stats,sched_debug,scsi,timer_list,timer_stats}`, `/sys/firmware`, `/sys/fs/selinux`, `/sys/kernel/{debug,tracing,security}` |
| Network | `Network=pasta:--ipv4-only,--no-udp,--no-icmp,--no-dhcp,--no-map-gw,--map-guest-addr,none` (IPv4 TCP only; no name lookups; no address mapped to the host); `--hosts-file=image` keeps the host's `/etc/hosts` entries out |
| System calls | Podman's default seccomp profile |
| Restart | `Restart=no` |

The unit leaves out systemd's own seccomp settings (`SystemCallArchitectures=`, `RestrictAddressFamilies=`) and `DevicePolicy=` on purpose. In a user unit, the seccomp settings stop Podman from starting the container after a reboot, and they do not apply to `podman exec` shells. A user service manager cannot enforce a device policy.

### Image Policy

`policy.json` rejects every image except `docker.io/library/alpine` from a Docker registry, which it accepts without a signature check (`insecureAcceptAnything`). The script passes it only to `podman build --signature-policy`, so your global Podman policy stays unchanged.

## Verification

```bash
podman ps                                         # running containers
podman inspect disposable                         # container details
podman images && podman secret ls                 # local images and secrets
systemctl --user status disposable.service --no-pager
journalctl --user -u disposable.service           # service logs
podman exec disposable id                         # container user
podman exec disposable ls -l /home/disposable-container/.ssh/disposable_ed25519
podman exec disposable ip addr                    # network setup
```

## Uninstall

```bash
systemctl --user stop disposable.service
rm -rf ~/.config/containers/systemd/disposable.container ~/.config/containers/systemd/disposable.container.d
systemctl --user daemon-reload
podman secret rm disposable-ssh-key
podman rmi localhost/disposable:alpine docker.io/library/alpine:latest
rm -r ~/containers/disposable
rm ~/.ssh/disposable_ed25519 ~/.ssh/disposable_ed25519.pub
```

These commands leave Podman and the other installed packages in place. The `podman rmi` line also removes the `alpine:latest` tag, so leave that name out if you use the image for something else. Also delete the public key from `~/.ssh/authorized_keys` on each device.

## Limitations

The hardening reduces risk. It does not guarantee isolation.

* The isolation depends on Podman, the kernel and systemd on the host. A flaw in any of them can break it.
* The container can open IPv4 TCP connections to any address, including the internet, and is not limited to the local network. To limit it, add firewall rules on the host.
* Name lookups fail and there is no mDNS, so reach devices by IP address or through `AddHost=` entries. DNS itself is not blocked: a program that queries a DNS server over TCP gets an answer.
* The host is not fully out of reach. `--no-map-gw` and `--map-guest-addr none` stop pasta from mapping an address to the host, and the IP address that the container shares with the host leads to the container itself. A connection to any other address of the host, for example one on a second network interface or a VPN, reaches the host's services.
* Whether local devices are reachable depends on the host's network. Some VM and ChromeOS Linux environments isolate the LAN.
* The build pulls Alpine by its `latest` tag and accepts it without verifying a signature.
* The dummy SSH key has no passphrase. `accept-new` trusts an unknown host key on the first connection, and the known hosts are lost each time the service starts, so a device whose key has changed in the meantime is accepted as new.
* Everything in the container is temporary, and the service does not restart after it stops. Only the host's `~/.ssh/disposable_ed25519` key pair persists.

## License

This project is licensed under the [MIT License](LICENSE). It is independent of Podman and Alpine Linux, which remain subject to their own licenses.
