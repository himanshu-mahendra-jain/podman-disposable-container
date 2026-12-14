FROM docker.io/library/alpine:latest

# The setup script deletes the builds that a later run replaces, and it selects
# them by this label so that the deletion cannot match another project's image.
LABEL built-by=podman-disposable-container

# UID and GID 1000 match the uid and gid that disposable.container sets on the
# SSH key secret, so that this user can read the key.
#
# ssh writes known_hosts to /tmp because the root filesystem, which includes
# this home directory, is read-only when the container runs.
#
# ConnectTimeout is set because ssh otherwise waits more than two minutes for
# an address that never answers, such as a mistyped one.
#
# The empty disposable_ed25519 file is the mount point for the key secret. Some
# Podman and crun versions cannot start a read-only container whose file secret
# mounts at a path that the image lacks.
RUN apk add --no-cache openssh-client \
    && addgroup -g 1000 -S disposable-container \
    && adduser -u 1000 -S -G disposable-container -h /home/disposable-container disposable-container \
    && mkdir -p /home/disposable-container/.ssh \
    && printf '%s\n' \
        'Host *' \
        '    IdentityFile /home/disposable-container/.ssh/disposable_ed25519' \
        '    IdentitiesOnly yes' \
        '    StrictHostKeyChecking accept-new' \
        '    UserKnownHostsFile /tmp/known_hosts' \
        '    ConnectTimeout 10' \
        > /home/disposable-container/.ssh/config \
    && touch /home/disposable-container/.ssh/disposable_ed25519 \
    && chown -R disposable-container:disposable-container /home/disposable-container \
    && chmod 700 /home/disposable-container/.ssh \
    && chmod 600 /home/disposable-container/.ssh/config /home/disposable-container/.ssh/disposable_ed25519

USER disposable-container
WORKDIR /home/disposable-container

CMD ["/bin/sh"]
