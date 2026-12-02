#!/usr/bin/env bash
set -euo pipefail

endpoint=$1
image=$2
containers=()
docker_at() { env -u DOCKER_CONTEXT -u DOCKER_HOST docker --host "$endpoint" "$@"; }
cleanup() {
    if (("${#containers[@]}")); then
        docker_at rm -f "${containers[@]}" >/dev/null 2>&1 || true
    fi
}
trap cleanup EXIT

start_container() {
    container_id=$(docker_at create --pull never "$@" "$image" sleep infinity)
    containers+=("$container_id")
    docker_at start "$container_id" >/dev/null
}

# Separate users, processes, and filesystems with only a shared loopback.
# SYS_ADMIN is needed by sethostname in the first container's own UTS namespace.
systemd_options=(--cap-add SYS_ADMIN)
if docker_at info --format '{{range .SecurityOptions}}{{println .}}{{end}}' | grep -Fxq 'name=apparmor'; then
    # Allow unmounting only the container's own generated hostname fixture.
    systemd_options+=(--security-opt apparmor=unconfined)
fi
start_container --network none --hostname localhost "${systemd_options[@]}"
first=$container_id
start_container --network "container:$first"
second=$container_id
start_container --network "container:$first"
controller=$container_id

docker_at exec "$controller" bash -ec '
    mkdir -p .tmp/remote-cases
    for key in admin managed rotated; do
        ssh-keygen -q -t ed25519 -N "" -f ".tmp/remote-cases/$key"
    done
'

prepare_target() {
    local target=$1 port=$2
    docker_at exec "$controller" cat .tmp/remote-cases/admin.pub |
        docker_at exec -i "$target" bash -ec '
            key=$(cat)
            for entry in "bootstrap 22001" "second_admin 22002"; do
                read -r name uid <<<"$entry"
                useradd -m -U -u "$uid" -s /bin/bash "$name"
                install -d -m 0700 -o "$name" -g "$name" "/home/$name/.ssh"
                printf "%s\n" "$key" > "/home/$name/.ssh/authorized_keys"
                chown "$name:$name" "/home/$name/.ssh/authorized_keys"
                chmod 0600 "/home/$name/.ssh/authorized_keys"
            done
            printf "%s\n" "bootstrap:synthetic-bootstrap-password" | chpasswd
            printf "bootstrap ALL=(ALL) PASSWD: ALL\nsecond_admin ALL=(ALL) NOPASSWD: ALL\n" \
                > /etc/sudoers.d/bootstrap-fixture
            chmod 0440 /etc/sudoers.d/bootstrap-fixture
            mkdir -p /run/sshd
            /usr/sbin/sshd -o ListenAddress=127.0.0.1 -p "$1"
        ' _ "$port"
    docker_at exec "$target" cat /etc/ssh/ssh_host_ed25519_key.pub |
        awk -v port="$port" '{print "[127.0.0.1]:" port, $1, $2}' |
        docker_at exec -i "$controller" bash -ec 'cat >> .tmp/remote-cases/known_hosts'
}

prepare_target "$first" 2222
prepare_target "$second" 2223
docker_at exec "$second" useradd -M -U -u 22111 -s /bin/bash other_fixture
docker_at exec "$first" bash -ec '
    # Docker supplies a bind-mounted /etc/hostname, which hostnamed cannot replace.
    umount /etc/hostname
    printf "localhost\n" > /etc/hostname
    mkdir -p /run/systemd/system
    # Use D-Bus activation because the fixture has no system manager as PID 1.
    sed -i "s|^Exec=.*|Exec=/lib/systemd/systemd-hostnamed|" \
        /usr/share/dbus-1/system-services/org.freedesktop.hostname1.service
    dbus-daemon --system --fork
    hostnamectl --transient
    mv /usr/sbin/useradd /usr/sbin/useradd.remote-fixture
    cat > /usr/sbin/useradd << "SH"
#!/bin/sh
if [ "$1" = -D ]; then sleep 10; fi
exec /usr/sbin/useradd.remote-fixture "$@"
SH
    chmod 0755 /usr/sbin/useradd
'
docker_at exec "$controller" bash /ansible-setup/tests/remote-cases.sh
