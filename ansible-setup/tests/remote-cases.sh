#!/usr/bin/env bash
set -euo pipefail

fixture_dir="$(pwd)/.tmp/remote-cases"
export ANSIBLE_HOST_KEY_CHECKING=True
export ANSIBLE_SSH_ARGS="-C -o ControlMaster=auto -o ControlPersist=15s -o UserKnownHostsFile=$fixture_dir/known_hosts -o IdentitiesOnly=yes"

python - "$fixture_dir" <<'PY'
import copy
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])
hosts = {name: {"ansible_host": "127.0.0.1", "ansible_port": port}
         for name, port in (("first", 2222), ("second", 2223))}
variables = dict(
    ansible_user="bootstrap", ansible_become_user="root",
    ansible_become_password="synthetic-bootstrap-password",
    ansible_ssh_private_key_file=str(root / "admin"),
    accounts_list=[
        dict(name="bootstrap", uid=22001, gid=22001, shell="/bin/bash", sudo="group", password_lock=False),
        dict(name="fixture_remote", uid=22111, gid=22111, shell="/bin/bash",
             ssh_authorized_keys=[(root / "managed.pub").read_text().strip()]),
    ],
)

def save(name, value, all_hosts=False, target="first"):
    (root / f"{name}.json").write_text(json.dumps({
        "all": {"hosts": hosts if all_hosts else {target: hosts[target]}, "vars": value},
    }))

save("barrier", variables, all_hosts=True)
save("initial", variables)
shell_change = copy.deepcopy(variables)
shell_change["accounts_list"][0]["shell"] = "/usr/sbin/nologin"
save("shell_change", shell_change)
save("hostname_blocked", {key: value for key, value in variables.items() if key != "accounts_list"}
     | {"target_hostname": "ansible-setup-fixture"})
root_only = copy.deepcopy(variables)
root_only["accounts_list"] = [
    {**root_only["accounts_list"][1], "name": "fixture_root_only", "uid": 22112, "gid": 22112}
]
save("root_only", root_only)
rotated = copy.deepcopy(variables)
rotated["accounts_list"][1]["ssh_authorized_keys"] = [(root / "rotated.pub").read_text().strip()]
save("rotated", rotated)
blocked = copy.deepcopy(rotated)
blocked["accounts_list"][0]["password_lock"] = True
save("blocked", blocked)
separate = {**blocked, "ansible_user": "second_admin"}
separate.pop("ansible_become_password")
save("separate", separate)
save("hostname", {key: value for key, value in separate.items() if key != "accounts_list"}
     | {"target_hostname": "ansible-setup-fixture"})
save("hostname_unavailable", {key: value for key, value in separate.items() if key != "accounts_list"}
     | {"target_hostname": "ansible-setup-fixture"}, target="second")
PY

run_playbook() {
    local case_name=$1
    shift
    ansible-playbook -i "$fixture_dir/$case_name.json" playbook.yml "$@"
}

ssh_login() {
    local port=$1 user=$2 key=$3
    shift 3
    ssh -F /dev/null -p "$port" -o BatchMode=yes -o ConnectTimeout=3 -o StrictHostKeyChecking=yes \
        -o "UserKnownHostsFile=$fixture_dir/known_hosts" -o IdentitiesOnly=yes \
        -i "$fixture_dir/$key" "$user@127.0.0.1" "$@"
}

reject() {
    local case_name=$1 expected=$2
    if run_playbook "$case_name" > "$fixture_dir/reject-$case_name.log" 2>&1; then
        printf 'The %s fixture should have failed.\n' "$case_name" >&2
        exit 1
    fi
    grep -F "$expected" "$fixture_dir/reject-$case_name.log"
}

trap 'for log in "$fixture_dir"/*.log; do tail -n 18 "$log"; done >&2' ERR
reject barrier 'UID 22111 is in use by another account'
for port in 2222 2223; do
    ssh_login "$port" second_admin admin 'sudo -n test ! -e /run/ansible-setup.lock'
    if ssh_login "$port" second_admin admin 'getent passwd fixture_remote'; then
        echo 'A target changed before all of the remote preflight checks completed.' >&2
        exit 1
    fi
done

second_hostname=$(ssh_login 2223 second_admin admin cat /etc/hostname)
reject hostname_unavailable 'Cannot change the active hostname with the available process capabilities'
grep -Eq 'second +: .*changed=0 .*failed=1' "$fixture_dir/reject-hostname_unavailable.log"
test "$(ssh_login 2223 second_admin admin cat /etc/hostname)" = "$second_hostname"

reject shell_change 'Cannot verify SSH command execution with the requested bootstrap shell'
grep -Eq 'first +: .*changed=0 .*failed=1' "$fixture_dir/reject-shell_change.log"
ssh_login 2222 bootstrap admin /usr/bin/true

ssh_login 2222 second_admin admin "sudo -n sh -c 'sed -i \"s/bootstrap ALL=/bootstrap localhost=/\" /etc/sudoers.d/bootstrap-fixture'"
reject hostname_blocked 'Cannot verify bootstrap sudo on the requested hostname'
grep -Eq 'first +: .*changed=0 .*failed=1' "$fixture_dir/reject-hostname_blocked.log"
test "$(ssh_login 2222 second_admin admin /bin/hostname)" = localhost
test "$(ssh_login 2222 second_admin admin 'cat /etc/hostname')" = localhost

ssh_login 2222 second_admin admin "sudo -n sh -c 'sed -i \"s/bootstrap localhost=(ALL)/bootstrap ALL=(root)/\" /etc/sudoers.d/bootstrap-fixture'"
run_playbook root_only > "$fixture_dir/root-only.log" 2>&1
ssh_login 2222 fixture_root_only managed /usr/bin/true
run_playbook root_only > "$fixture_dir/root-only-repeat.log" 2>&1
grep -Eq 'first +: .*changed=0 .*failed=0' "$fixture_dir/root-only-repeat.log"
ssh_login 2222 second_admin admin "sudo -n sh -c 'sed -i \"s/bootstrap ALL=(root)/bootstrap ALL=(ALL)/\" /etc/sudoers.d/bootstrap-fixture'"

run_playbook initial > "$fixture_dir/initial.log" 2>&1 &
primary=$!
for attempt in {1..100}; do
    if ssh_login 2222 second_admin admin 'sudo -n test -f /run/ansible-setup.lock'; then break; fi
    if ! kill -0 "$primary" 2>/dev/null; then wait "$primary"; exit 1; fi
    sleep 0.1
done
reject initial 'Ansible setup is locked on this host'
wait "$primary"
ssh_login 2222 fixture_remote managed /usr/bin/true
ssh_login 2222 second_admin admin 'sudo -n test ! -e /run/ansible-setup.lock'
run_playbook initial > "$fixture_dir/initial-repeat.log" 2>&1
grep -Eq 'first +: .*changed=0 .*failed=0' "$fixture_dir/initial-repeat.log"

ssh_login 2222 second_admin admin 'sudo -n mv /usr/bin/setfacl /usr/bin/setfacl.fixture'
run_playbook rotated -e ansible_ssh_pipelining=false > "$fixture_dir/rotated.log" 2>&1
ssh_login 2222 second_admin admin 'sudo -n mv /usr/bin/setfacl.fixture /usr/bin/setfacl'
ssh_login 2222 fixture_remote rotated /usr/bin/true
if ssh_login 2222 fixture_remote managed /usr/bin/true; then exit 1; fi

reject blocked 'This run would change the password state required for bootstrap sudo'
grep -Eq 'first +: .*changed=0 .*failed=1' "$fixture_dir/reject-blocked.log"
ssh_login 2222 second_admin admin 'sudo -n passwd -S bootstrap' | grep -Eq '^bootstrap P '
ssh_login 2222 fixture_remote rotated /usr/bin/true
run_playbook separate > "$fixture_dir/separate.log" 2>&1
ssh_login 2222 second_admin admin 'sudo -n passwd -S bootstrap' | grep -Eq '^bootstrap L '

run_playbook hostname --check --diff > "$fixture_dir/hostname-plan.log" 2>&1
grep -Eq 'first +: .*changed=1 .*failed=0' "$fixture_dir/hostname-plan.log"
test "$(ssh_login 2222 second_admin admin /bin/hostname)" = localhost
run_playbook hostname > "$fixture_dir/hostname-apply.log" 2>&1
test "$(ssh_login 2222 second_admin admin /bin/hostname)" = ansible-setup-fixture
run_playbook hostname > "$fixture_dir/hostname-repeat.log" 2>&1
grep -Eq 'first +: .*changed=0 .*failed=0' "$fixture_dir/hostname-repeat.log"
echo 'Ansible remote bootstrap, provisioning lock and hostname checks passed'
