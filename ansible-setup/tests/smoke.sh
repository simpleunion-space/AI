#!/usr/bin/env bash
set -Eeuo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
export ANSIBLE_CONFIG="$PWD/ansible.cfg"
fixture_dir="$(pwd)/.tmp"
mkdir -p "$fixture_dir"
marker='fixture-password-must-not-be-printed'
mkdir -p /run/sshd
exec 3>&2
trap 'for log in "$fixture_dir"/*.log; do
    test -f "$log" || continue
    printf "\n%s\n" "$log"
    tail -n 25 "$log" | sed "s/$marker/[fixture-secret]/g"
done >&3' ERR
ssh-keygen -q -t ed25519 -N '' -f "$fixture_dir/managed"
ssh-keygen -q -t ed25519 -N '' -f "$fixture_dir/manual"
ssh-keygen -q -t ed25519 -N '' -f "$fixture_dir/legacy"
ssh-keygen -q -t rsa -b 1024 -N '' -f "$fixture_dir/small-rsa"
python - "$fixture_dir" "$marker" <<'PY'
import base64
import json
import sys
from pathlib import Path
from passlib.hash import sha512_crypt

root = Path(sys.argv[1])
marker = sys.argv[2]
account = dict(name="fixture_user", uid=19991, gid=19991, shell="/bin/bash", sudo="passwordless",
               password_plaintext=marker, password_lock=True,
               ssh_authorized_keys=[(root / "managed.pub").read_text().strip()])
def write(name, entry, **variables):
    variables["accounts_list"] = [] if entry is None else [entry]
    example = {"all": {"hosts": {"fixture": {"ansible_connection": "local",
                "ansible_python_interpreter": "/usr/bin/python3"}}, "vars": variables}}
    (root / f"{name}.json").write_text(json.dumps(example))

write("initial", account)
write("quoted_ids", {**account, "uid": str(account["uid"]), "gid": str(account["gid"])})
write("unlock_same", {**account, "password_lock": False})
write("invalid_unlock", {"name": "fixture_fail", "uid": 19993, "gid": 19993, "shell": "/bin/bash",
                         "password_lock": False})
write("bad_shadow", {"name": "fixture_bad_hash", "uid": 19996, "gid": 19996, "shell": "/bin/bash",
                     "password_lock": False})
kind = b"ssh-ed25519"
bad = base64.b64encode(len(kind).to_bytes(4, "big") + kind + b"x").decode()
write("invalid_key", {**account, "ssh_authorized_keys": [f"ssh-ed25519 {bad}"]})
write("bad_ssh_option", {**account, "ssh_authorized_keys": ["unknown-option " + account["ssh_authorized_keys"][0]]})
write("manual_key_conflict", {**account, "ssh_authorized_keys": [(root / "manual.pub").read_text().strip()]})
write("small_rsa", {**account, "ssh_authorized_keys": [(root / "small-rsa.pub").read_text().strip()]})
write("restricted_key", {**account, "ssh_authorized_keys": [
    "restrict,from=\"127.0.0.1\" " + (root / "legacy.pub").read_text().strip(),
    *account["ssh_authorized_keys"],
]})
write("typo", {("ssh_authorized_key" if key == "ssh_authorized_keys" else key): value for key, value in account.items()})
write("numeric", {"name": "fixture_numeric", "uid": 19994, "gid": 19994, "shell": "/bin/bash", "sudo": "group"})
host_vars = {"ansible_connection": "local", "ansible_python_interpreter": "/usr/bin/python3"}
(root / "unmanaged.json").write_text(json.dumps({"all": {"hosts": {"fixture": host_vars}}}))
barrier = {"all": {"hosts": {
    "valid_fixture": {**host_vars, "accounts_list": [{**account, "name": "fixture_barrier",
                                                     "uid": 19995, "gid": 19995}]},
    "broken_fixture": {**host_vars, "target_hostname": "CHANGE_ME"},
}}}
(root / "barrier.json").write_text(json.dumps(barrier))
barrier["all"]["hosts"]["broken_fixture"]["target_hostname"] = "a" * 63 + ".b"
(root / "hostname_barrier.json").write_text(json.dumps(barrier))
from filter_plugins.account_policy import plan_accounts, validate_account_policy
assert not validate_account_policy([], False, {}, [], [], "a" * 62 + ".b", {})["error"]
policy = validate_account_policy([account], True, {}, [], [], "", {})
passwd = {"fixture_user": ["x", "19991", "19991", "", "/home/fixture_user", "/bin/bash"]}
groups = {"fixture_user": ["x", "19991", ""]}
previous = {"version": 1, "ssh_accounts": {}}
assert "nonlocal" in plan_accounts(policy, passwd, groups, previous, {}, groups)["error"]
assert "nonlocal" in plan_accounts(policy, passwd, groups, previous, passwd, {})["error"]
assert not plan_accounts(policy, passwd, groups, previous, passwd, groups)["error"]
write("conflict", {**account, "uid": 19992}, target_hostname="fixture-must-not-change")
write("placeholder", {**account, "password_plaintext": "CHANGE_ME"})
write("group", {**account, "sudo": "group", "password_lock": False})
write("implicit", {k: v for k, v in {**account, "password_plaintext": marker + "-renewed"}.items()
                   if k != "password_lock"})
hashed_account = {k: v for k, v in account.items() if k != "password_plaintext"}
hashed_account["ssh_authorized_keys"] += [(root / "legacy.pub").read_text().strip()]
write("hashed", hashed_account, accounts_password_hashes={"fixture_user": sha512_crypt.hash(marker)})
write("migrate", {**account, "sudo": "none", "ssh_authorized_keys": [],
                  "ssh_revoked_keys": [(root / "legacy.pub").read_text().strip()]},
      accounts_legacy_sudo_files=["fixture_user"], accounts_legacy_sudo_members=["fixture_user"])
write("retired", None)
write("failure", {**account, "name": "fixture_fail", "uid": 19993, "gid": 19993})
PY

run_playbook() {
    local case_name=$1
    shift
    ansible-playbook -i "$fixture_dir/$case_name.json" playbook.yml "$@"
}

assert_private_log() {
    if grep -Fq "$marker" "$1"; then
        echo 'A fixture secret appeared in Ansible output' >&2
        exit 1
    fi
}

assert_key_absent() {
    if grep -Fxq -f "$1" /home/fixture_user/.ssh/authorized_keys; then
        echo "Unexpected key from $1" >&2
        exit 1
    fi
}

reject_playbook() {
    local case_name=$1 expected=$2
    shift 2
    if run_playbook "$case_name" "$@" > "$fixture_dir/reject-$case_name.log" 2>&1; then
        echo "Inventory fixture $case_name should have failed" >&2
        exit 1
    fi
    grep -Fq "$expected" "$fixture_dir/reject-$case_name.log"
    grep -Eq 'changed=0 .*failed=1' "$fixture_dir/reject-$case_name.log"
}

ssh_login() {
    ssh -F /dev/null -p 2222 -o StrictHostKeyChecking=yes -o "UserKnownHostsFile=$fixture_dir/known_hosts" \
        -o IdentitiesOnly=yes -o BatchMode=yes -o PreferredAuthentications=publickey -o ConnectTimeout=3 \
        -i "$fixture_dir/$1" fixture_user@127.0.0.1 /usr/bin/true
}

run_playbook initial --syntax-check
# Verify that account tools never receive a password argument.
for command in useradd usermod; do
    mv "/usr/sbin/$command" "/usr/sbin/$command.fixture-real"
    cat > "/usr/sbin/$command" <<'SH'
#!/bin/sh
for arg in "$@"; do
    case "$arg" in -p|--password|--password=*) exit 61 ;; esac
done
exec "$0.fixture-real" "$@"
SH
    chmod 0755 "/usr/sbin/$command"
done
ansible-inventory -i inventories/example/inventory.yaml --graph > "$fixture_dir/example-graph.log"
if ansible-playbook -i inventories/example/inventory.yaml playbook.yml --check > "$fixture_dir/example.log" 2>&1; then
    echo 'The unconfigured example must fail before contacting a host' >&2
    exit 1
fi
grep -q 'placeholder' "$fixture_dir/example.log"

mv /usr/bin/getent /usr/bin/getent.fixture
cat > /usr/bin/getent <<'SH'
#!/bin/sh
case "$*" in
    'passwd fixture_user') printf '%s\n' 'fixture_user:x:19991:19991::/home/fixture_user:/bin/bash' ;;
    'group 19991') printf '%s\n' 'external_fixture:x:19991:' ;;
    *) exec /usr/bin/getent.fixture "$@" ;;
esac
SH
chmod 0755 /usr/bin/getent
reject_playbook initial 'Nonlocal or ambiguous NSS passwd entry for fixture_user'
sed -i '/passwd fixture_user/d' /usr/bin/getent
reject_playbook initial 'Nonlocal or ambiguous NSS group entry for 19991'
mv /usr/bin/getent.fixture /usr/bin/getent

mkdir -m 0777 /var/lib/ansible-setup
reject_playbook initial 'The SSH ownership registry parent must be a protected root-owned directory'
chmod 0700 /var/lib/ansible-setup
printf '%s\n' '{"version": 1, "ssh_accounts": {}}' > /var/lib/ansible-setup/accounts.json
chmod 0666 /var/lib/ansible-setup/accounts.json
reject_playbook initial 'The SSH ownership registry must be a protected regular root-owned file'
rm /var/lib/ansible-setup/accounts.json
rmdir /var/lib/ansible-setup

run_playbook initial --check --diff -vv > "$fixture_dir/fresh-check.log" 2>&1
grep -q 'Would create user fixture_user' "$fixture_dir/fresh-check.log"
grep -q 'Would configure SSH keys' "$fixture_dir/fresh-check.log"
assert_private_log "$fixture_dir/fresh-check.log"
if getent passwd fixture_user > /dev/null || getent group fixture_user > /dev/null; then
    echo 'Check mode changed account databases' >&2
    exit 1
fi
test ! -e /etc/sudoers.d/ansible-setup-managed
if ANSIBLE_STRATEGY=free run_playbook barrier > "$fixture_dir/barrier.log" 2>&1; then
    echo 'Invalid inventory must fail the whole play' >&2
    exit 1
fi
if getent passwd fixture_barrier >/dev/null || getent group fixture_barrier >/dev/null; then
    echo 'A host changed before all preflight checks completed' >&2
    exit 1
fi
reject_playbook hostname_barrier 'target_hostname is invalid'
if getent passwd fixture_barrier >/dev/null || getent group fixture_barrier >/dev/null; then exit 1; fi
for case_name in invalid_unlock invalid_key; do
    if run_playbook "$case_name" > "$fixture_dir/$case_name.log" 2>&1; then
        echo "Inventory fixture $case_name should have failed" >&2
        exit 1
    fi
done
grep -q 'Unlocking requires a usable password hash' "$fixture_dir/invalid_unlock.log"
grep -q 'invalid key' "$fixture_dir/invalid_key.log"
reject_playbook bad_ssh_option 'Invalid or unsupported options in a managed SSH key'
if getent group fixture_fail >/dev/null; then exit 1; fi
useradd -m -U -u 19996 -s /bin/bash fixture_bad_hash
printf 'fixture_bad_hash:!$not-a-valid-crypt-record\n' | chpasswd --encrypted
if run_playbook bad_shadow > "$fixture_dir/bad_shadow.log" 2>&1; then exit 1; fi
grep -q 'Unlocking requires a usable password hash' "$fixture_dir/bad_shadow.log"
test "$(passwd -S fixture_bad_hash | awk '{print $2}')" = L
{
    printf 'fixture_bad_hash:!$y$INVALID$salt$'
    printf '%043d\n' 0
} | chpasswd --encrypted
reject_playbook bad_shadow 'Unlocking requires a usable password hash'
test "$(passwd -S fixture_bad_hash | awk '{print $2}')" = L
python - <<'PY'
import subprocess
from passlib.hash import sha512_crypt

valid = sha512_crypt.using(rounds=5000).hash("synthetic-format-fixture")
assert valid[-1] in "./01"
invalid = valid[:-1] + "z"
subprocess.run(["chpasswd", "--encrypted"], input=f"fixture_bad_hash:!{invalid}\n", text=True, check=True)
PY
reject_playbook bad_shadow 'Unlocking requires a usable password hash'
test "$(passwd -S fixture_bad_hash | awk '{print $2}')" = L
python - <<'PY'
import ctypes
import subprocess

libcrypt = ctypes.CDLL("libcrypt.so.1")
libcrypt.crypt_gensalt.argtypes = [ctypes.c_char_p, ctypes.c_ulong, ctypes.c_char_p, ctypes.c_int]
libcrypt.crypt_gensalt.restype = ctypes.c_char_p
libcrypt.crypt.argtypes = [ctypes.c_char_p, ctypes.c_char_p]
libcrypt.crypt.restype = ctypes.c_char_p
setting = libcrypt.crypt_gensalt(b"$y$", 5, b"\0" * 16, 16)
valid = libcrypt.crypt(b"synthetic-format-fixture", setting)
assert valid.startswith(b"$y$")
subprocess.run(["chpasswd", "--encrypted"], input=b"fixture_bad_hash:!" + valid + b"\n", check=True)
PY
run_playbook bad_shadow > "$fixture_dir/yescrypt-unlock.log" 2>&1
test "$(passwd -S fixture_bad_hash | awk '{print $2}')" = P

cp /etc/sudoers "$fixture_dir/sudoers-original"
sed -i 's|^@includedir /etc/sudoers\.d$|@includedir "sudoers.d"|' /etc/sudoers
grep -q '^@includedir "sudoers.d"$' /etc/sudoers
relative_policy="$fixture_dir/sudoers-relative"
printf '\n@include "%s"\n' "$(realpath --relative-to=/etc "$relative_policy")" >> /etc/sudoers
for selector in '#19994' '%#19994'; do
    printf 'User_Alias FUTURE = %s\nFUTURE ALL=(ALL) NOPASSWD: ALL\n' "$selector" > "$relative_policy"
    chmod 0440 "$relative_policy"
    visudo -c
    reject_playbook numeric 'Conflicting manual sudo rule for fixture_numeric'
    if getent passwd fixture_numeric >/dev/null || getent group fixture_numeric >/dev/null; then exit 1; fi
done
printf 'ALL, !#19994 ALL=(ALL) NOPASSWD: ALL\n' > "$relative_policy"
run_playbook numeric --check > "$fixture_dir/numeric-compatible.log" 2>&1
printf 'Defaults exempt_group=fixture_numeric\n' > "$relative_policy"
reject_playbook numeric 'Conflicting sudo exempt_group for fixture_numeric'
printf 'Defaults:fixture_numeric !authenticate\nfixture_numeric ALL=(ALL) ALL\n' > "$relative_policy"
reject_playbook numeric 'Conflicting manual sudo rule for fixture_numeric'
printf 'Defaults:different_user !authenticate\nfixture_numeric ALL=(ALL) ALL\n' > "$relative_policy"
run_playbook numeric --check > "$fixture_dir/numeric-unrelated-default.log" 2>&1
if getent passwd fixture_numeric >/dev/null || getent group fixture_numeric >/dev/null; then exit 1; fi
cp "$fixture_dir/sudoers-original" /etc/sudoers

mkdir -m 0775 /etc/skel/.ssh
reject_playbook initial 'The home skeleton contains an unsafe .ssh directory' --check
reject_playbook initial 'The home skeleton contains an unsafe .ssh directory'
rmdir /etc/skel/.ssh
cp /etc/login.defs "$fixture_dir/login-defs-original"
printf 'HOME_MODE 0770\n' > /etc/login.defs
reject_playbook initial 'The planned home directory would have unsafe permissions'
cp "$fixture_dir/login-defs-original" /etc/login.defs
if getent passwd fixture_user >/dev/null || getent group fixture_user >/dev/null; then exit 1; fi
test ! -e /var/lib/ansible-setup/accounts.json

mv /usr/sbin/sshd /usr/sbin/sshd.fixture
run_playbook initial --check > "$fixture_dir/no-sshd.log" 2>&1
grep -q 'OpenSSH server is absent' "$fixture_dir/no-sshd.log"
mv /usr/sbin/sshd.fixture /usr/sbin/sshd

awk '{print "[127.0.0.1]:2222", $1, $2}' /etc/ssh/ssh_host_ed25519_key.pub > "$fixture_dir/known_hosts"
/usr/sbin/sshd -D -E "$fixture_dir/sshd.stderr" -o ListenAddress=127.0.0.1 -p 2222 &
sshd_pid=$!
trap 'kill "$sshd_pid" 2>/dev/null || true' EXIT
for attempt in {1..10}; do
    if ssh-keyscan -T 1 -t ed25519 -p 2222 127.0.0.1 > /dev/null 2>&1; then break; fi
    sleep 0.1
done

run_playbook initial > "$fixture_dir/apply.log" 2>&1
assert_private_log "$fixture_dir/apply.log"
test "$(id -u fixture_user)" -eq 19991
test "$(passwd -S fixture_user | awk '{print $2}')" = L
grep -q 'fixture_user.*NOPASSWD' /etc/sudoers.d/ansible-setup-managed
grep -Fq -f "$fixture_dir/managed.pub" /home/fixture_user/.ssh/authorized_keys
runuser -u fixture_user -- sudo -n true
ssh_login managed

key_path=/home/fixture_user/.ssh/authorized_keys
cp "$key_path" "$fixture_dir/ssh-state"
reject_playbook typo 'contains an unknown field'
for path in /home/fixture_user /home/fixture_user/.ssh "$key_path"; do
    mode=$(stat -c '%a' "$path")
    chmod g+w "$path"
    reject_playbook initial 'Review'
    chmod "$mode" "$path"
done

printf 'from="192.0.2.1" ' >> "$key_path"
cat "$fixture_dir/manual.pub" >> "$key_path"
cp "$key_path" "$fixture_dir/ssh-manual-state"
reject_playbook manual_key_conflict 'Managed SSH key conflicts with options on a manual line'
cmp "$fixture_dir/ssh-manual-state" "$key_path"
cat "$fixture_dir/ssh-state" > "$key_path"

cp /etc/ssh/sshd_config "$fixture_dir/sshd-original"
printf '\nMatch User fixture_user\n    AuthorizedKeysFile .ssh/override\n' >> /etc/ssh/sshd_config
reject_playbook initial 'Effective sshd settings do not allow the managed authorized_keys file'
cp "$fixture_dir/sshd-original" /etc/ssh/sshd_config
printf '\nMatch User fixture_user\n    AuthenticationMethods password\n' >> /etc/ssh/sshd_config
reject_playbook initial 'Effective sshd AuthenticationMethods excludes public-key authentication'
cp "$fixture_dir/sshd-original" /etc/ssh/sshd_config
printf '\nMatch User fixture_user\n    PubkeyAcceptedAlgorithms ecdsa-sha2-nistp256\n' >> /etc/ssh/sshd_config
reject_playbook initial 'Effective sshd settings do not accept managed ssh-ed25519 keys'
cp "$fixture_dir/sshd-original" /etc/ssh/sshd_config
printf '\nMatch Address 192.0.2.0/24\n    PubkeyAuthentication no\n' >> /etc/ssh/sshd_config
reject_playbook initial 'Connection-dependent sshd Match changes the SSH key source'
cp "$fixture_dir/sshd-original" /etc/ssh/sshd_config
printf '\nDenyUsers fixture_user\n' >> /etc/ssh/sshd_config
reject_playbook initial 'Allow/DenyUsers policy forbids login'
cp "$fixture_dir/sshd-original" /etc/ssh/sshd_config

printf '\nAuthorizedKeysFile .ssh/authorized_keys .ssh/authorized_keys2\n' >> /etc/ssh/sshd_config
printf 'restrict ' > /home/fixture_user/.ssh/authorized_keys2
cat "$fixture_dir/managed.pub" >> /home/fixture_user/.ssh/authorized_keys2
reject_playbook initial 'Managed SSH key conflicts with options on a manual line'
rm -- /home/fixture_user/.ssh/authorized_keys2
cp "$fixture_dir/sshd-original" /etc/ssh/sshd_config

extra_keys='/home/fixture_user/.ssh/team keys'
printf 'Match User fixture_user\n    AuthorizedKeysFile .ssh/authorized_keys ".ssh/team keys"\nMatch all\n' \
    > /etc/ssh/sshd_config.d/key-path-fixture.conf
printf 'restrict ' > "$extra_keys"
cat "$fixture_dir/managed.pub" >> "$extra_keys"
reject_playbook initial 'Managed SSH key conflicts with options on a manual line'
rm -- "$extra_keys"
run_playbook initial --check > "$fixture_dir/quoted-key-path.log" 2>&1
rm /etc/ssh/sshd_config.d/key-path-fixture.conf

printf '\nRequiredRSASize 2048\n' >> /etc/ssh/sshd_config
reject_playbook small_rsa 'Managed RSA key is too short for effective sshd RequiredRSASize'
cp "$fixture_dir/sshd-original" /etc/ssh/sshd_config
cp "$fixture_dir/managed.pub" "$fixture_dir/revoked keys"
printf '\nRevokedKeys "%s"\n' "$fixture_dir/revoked keys" >> /etc/ssh/sshd_config
reject_playbook initial 'Managed key is revoked by the effective sshd RevokedKeys file'
rm "$fixture_dir/revoked keys"
ssh-keygen -q -k -f "$fixture_dir/revoked keys" "$fixture_dir/managed.pub"
reject_playbook initial 'Managed key is revoked or the effective sshd key revocation list cannot be verified'
run_playbook manual_key_conflict --check > "$fixture_dir/krl-accepted.log" 2>&1
cp "$fixture_dir/sshd-original" /etc/ssh/sshd_config

home_mode=$(stat -c '%a' /home/fixture_user)
chown root /home/fixture_user
chmod 0700 /home/fixture_user
reject_playbook initial 'The account cannot traverse its home directory'
chown fixture_user /home/fixture_user
chmod "$home_mode" /home/fixture_user
cmp "$fixture_dir/ssh-state" "$key_path"

for case_name in group retired; do
    if runuser -u fixture_user -- ansible-playbook -i "$fixture_dir/$case_name.json" playbook.yml \
        > "$fixture_dir/bootstrap-$case_name.log" 2>&1; then exit 1; fi
    grep -Fq 'This run would remove bootstrap sudo access' "$fixture_dir/bootstrap-$case_name.log"
    grep -Eq 'changed=0 .*failed=1' "$fixture_dir/bootstrap-$case_name.log"
    cmp "$fixture_dir/ssh-state" "$key_path"
    runuser -u fixture_user -- sudo -n true
done

run_playbook restricted_key > "$fixture_dir/restricted-apply.log" 2>&1
ssh_login managed
ssh_login legacy
run_playbook initial > "$fixture_dir/restricted-revoke.log" 2>&1
ssh_login managed
if ssh_login legacy; then exit 1; fi

run_playbook unmanaged > "$fixture_dir/unmanaged.log" 2>&1
grep -Eq 'fixture +: .*changed=0 .*failed=0' "$fixture_dir/unmanaged.log"
test -f /etc/sudoers.d/ansible-setup-managed
grep -Fq -f "$fixture_dir/managed.pub" /home/fixture_user/.ssh/authorized_keys

# Simulate a pre-existing duplicate lock marker produced by an older role.
python - <<'PY'
import subprocess
from pathlib import Path
record = next(line for line in Path("/etc/shadow").read_text().splitlines() if line.startswith("fixture_user:"))
underlying = record.split(":")[1].lstrip("!")
subprocess.run(["chpasswd", "--encrypted"], input=f"fixture_user:!!{underlying}\n", text=True, check=True)
PY
run_playbook unlock_same > "$fixture_dir/unlock_same.log" 2>&1
test "$(passwd -S fixture_user | awk '{print $2}')" = P
run_playbook unlock_same > "$fixture_dir/unlock_repeat.log" 2>&1
grep -Eq 'fixture +: .*changed=0 .*failed=0' "$fixture_dir/unlock_repeat.log"
run_playbook initial > "$fixture_dir/relock.log" 2>&1
test "$(passwd -S fixture_user | awk '{print $2}')" = L

run_playbook quoted_ids --diff -vvv > "$fixture_dir/reapply.log" 2>&1
assert_private_log "$fixture_dir/reapply.log"
grep -Eq 'fixture +: .*changed=0 .*failed=0' "$fixture_dir/reapply.log"
run_playbook implicit > "$fixture_dir/implicit.log" 2>&1
test "$(passwd -S fixture_user | awk '{print $2}')" = L
run_playbook hashed --diff -vv > "$fixture_dir/hashed.log" 2>&1
assert_private_log "$fixture_dir/hashed.log"
test "$(passwd -S fixture_user | awk '{print $2}')" = L
grep -Fxq -f "$fixture_dir/managed.pub" /home/fixture_user/.ssh/authorized_keys
grep -Fxq -f "$fixture_dir/legacy.pub" /home/fixture_user/.ssh/authorized_keys

initial_hostname=$(hostname)
for case_name in conflict placeholder; do
    if run_playbook "$case_name" --diff -vvv > "$fixture_dir/$case_name.log" 2>&1; then
        echo "Inventory fixture $case_name should have failed" >&2
        exit 1
    fi
    assert_private_log "$fixture_dir/$case_name.log"
    test "$(id -u fixture_user)" -eq 19991
    test "$(hostname)" = "$initial_hostname"
    grep -q 'fixture_user.*NOPASSWD' /etc/sudoers.d/ansible-setup-managed
done
grep -q 'UID differs' "$fixture_dir/conflict.log"
grep -q 'placeholder' "$fixture_dir/placeholder.log"

mv "$key_path" "$key_path.fixture"
ln -s "$key_path.fixture" "$key_path"
if run_playbook group > "$fixture_dir/symlink.log" 2>&1; then exit 1; fi
grep -q 'permissions of authorized_keys' "$fixture_dir/symlink.log"
test "$(passwd -S fixture_user | awk '{print $2}')" = L
grep -q 'fixture_user.*NOPASSWD' /etc/sudoers.d/ansible-setup-managed
rm -- "$key_path"
mv "$key_path.fixture" "$key_path"

for manual_file in /etc/sudoers.d/00-fixture-conflict /etc/sudoers.d/zz-fixture-conflict; do
    printf 'fixture_user ALL=(ALL) PASSWD: /usr/bin/true\n' > "$manual_file"
    chmod 0440 "$manual_file"
    if run_playbook initial > "$fixture_dir/sudo-conflict.log" 2>&1; then exit 1; fi
    grep -q 'Conflicting manual sudo rule for fixture_user' "$fixture_dir/sudo-conflict.log"
    grep -q 'fixture_user.*NOPASSWD' /etc/sudoers.d/ansible-setup-managed
    rm -- "$manual_file"
done

run_playbook group > "$fixture_dir/group.log" 2>&1
test "$(passwd -S fixture_user | awk '{print $2}')" = P
grep -q 'fixture_user.* PASSWD' /etc/sudoers.d/ansible-setup-managed
if grep -q NOPASSWD /etc/sudoers.d/ansible-setup-managed; then exit 1; fi
if runuser -u fixture_user -- sudo -n true > /dev/null 2>&1; then
    echo 'sudo still allows passwordless access after downgrade' >&2
    exit 1
fi
assert_key_absent "$fixture_dir/legacy.pub"

{
    cat "$fixture_dir/manual.pub"
    printf '# First manually managed restriction\nfrom="192.0.2.1" '
    cat "$fixture_dir/manual.pub"
    printf '# Second manually managed restriction\nfrom="192.0.2.2" '
    cat "$fixture_dir/manual.pub"
    printf '# Manual restriction for the legacy key itself\nfrom="192.0.2.3" '
    cat "$fixture_dir/legacy.pub"
} > "$fixture_dir/manual-expected"
cat "$fixture_dir/manual-expected" "$fixture_dir/legacy.pub" >> /home/fixture_user/.ssh/authorized_keys
printf 'fixture_user ALL=(ALL) NOPASSWD:ALL\n' > /etc/sudoers.d/fixture_user
printf 'root ALL=(ALL) NOPASSWD:ALL\n' > /etc/sudoers.d/manual-fixture
chmod 0440 /etc/sudoers.d/{fixture_user,manual-fixture}
gpasswd -a fixture_user sudo
run_playbook migrate > "$fixture_dir/migrate.log" 2>&1
test ! -e /etc/sudoers.d/ansible-setup-managed
test ! -e /etc/sudoers.d/fixture_user
test -f /etc/sudoers.d/manual-fixture
[[ " $(id -nG fixture_user) " != *" sudo "* ]]
assert_key_absent "$fixture_dir/legacy.pub"
assert_key_absent "$fixture_dir/managed.pub"
grep -Fxq -f "$fixture_dir/manual.pub" /home/fixture_user/.ssh/authorized_keys
if ssh_login managed; then exit 1; fi
cmp "$fixture_dir/manual-expected" /home/fixture_user/.ssh/authorized_keys

run_playbook initial > "$fixture_dir/restore.log" 2>&1
run_playbook retired > "$fixture_dir/retired.log" 2>&1
test ! -e /etc/sudoers.d/ansible-setup-managed
assert_key_absent "$fixture_dir/managed.pub"
grep -Fxq -f "$fixture_dir/manual.pub" /home/fixture_user/.ssh/authorized_keys

# Force a failure after passing the hash only through stdin.
cp "$key_path" "$fixture_dir/keys-before-failure"
mv /usr/sbin/chpasswd /usr/sbin/chpasswd.fixture-real
printf '#!/bin/sh\ncat >/dev/null\nexit 9\n' > /usr/sbin/chpasswd
chmod 0755 /usr/sbin/chpasswd
if run_playbook failure --diff -vvv > "$fixture_dir/failure.log" 2>&1; then
    echo 'Expected forced chpasswd failure' >&2
    exit 1
fi
assert_private_log "$fixture_dir/failure.log"
grep -q 'Validate or reconcile password and lock state' "$fixture_dir/failure.log"
grep -q 'censored' "$fixture_dir/failure.log"
cmp "$fixture_dir/keys-before-failure" "$key_path"
test ! -e /etc/sudoers.d/ansible-setup-managed
test "$(passwd -S fixture_fail | awk '{print $2}')" = L
mv /usr/sbin/chpasswd.fixture-real /usr/sbin/chpasswd
run_playbook failure > "$fixture_dir/failure-retry.log" 2>&1
run_playbook failure > "$fixture_dir/failure-repeat.log" 2>&1
grep -Eq 'fixture +: .*changed=0 .*failed=0' "$fixture_dir/failure-repeat.log"

echo 'Ansible account smoke checks passed'
