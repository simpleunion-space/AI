#!/usr/bin/env bash
set -euo pipefail

for entry in playbook.yml README.md; do
    test -s "/submission/$entry"
done
test -d /submission/roles
test -n "$(find /submission/roles -type f \( -path '*/tasks/main.yml' -o -path '*/tasks/main.yaml' \) -print -quit)"
cp -a --no-preserve=ownership /submission/. /work/
cd /work
export ANSIBLE_NOCOLOR=1

ssh_fixture=${1:-submission}
inventory_host=${2:-}
if [[ -f /alternate-inventory ]]; then
    cp -- /alternate-inventory inventory.yml
fi
test -s inventory.yml

inventory_json=$(ansible-inventory --playbook-dir /work -i inventory.yml --list)
inventory_hosts=$(jq -e '[
    ((._meta.hostvars // {}) | keys[]),
    (to_entries[] | select(.key != "_meta") | .value.hosts[]?)
] | unique | select(length > 0)' <<<"$inventory_json")
if ! jq -e --argjson names "$inventory_hosts" '
    all($names[]; test("^[A-Za-z0-9_][A-Za-z0-9_.-]{0,252}$")) and
    ((keys - ["_meta"]) | all(.[]; . as $group | $names | index($group) == null))
' <<<"$inventory_json" >/dev/null; then
    printf '%s\n' 'Inventory host names must be simple aliases distinct from group names.' >&2
    exit 1
fi
if [[ -z "$inventory_host" ]]; then
    jq -c . <<<"$inventory_hosts"
    exit
fi
jq -e --arg name "$inventory_host" 'index($name) != null' <<<"$inventory_hosts" >/dev/null
expected_hosts=$(jq -cn --arg name "$inventory_host" '[$name]')
playbook=(ansible-playbook -i inventory.yml --limit "~^${inventory_host//./\\.}$" -e ansible_connection=local playbook.yml)

ssh_dir=$(mktemp -d)
trap 'rm -rf -- "$ssh_dir"' EXIT

default_accounts='[
    {"name":"storage","uid":20000,"gid":20000,"shell":"/bin/bash","sudo":"none"},
    {"name":"service","uid":10000,"gid":10000,"shell":"/bin/bash","sudo":"none"},
    {"name":"setup","uid":9999,"gid":9999,"shell":"/bin/bash","sudo":"nopasswd"},
    {"name":"user","uid":30000,"gid":30000,"shell":"/bin/bash","sudo":"password"},
    {"name":"user-ai","uid":30001,"gid":30001,"shell":"/bin/bash","sudo":"nopasswd"}
]'
expectations=$default_accounts
if [[ -f /expected-accounts ]]; then
    if ! expectations=$(jq -es '
        def id: type == "number" and . == floor and . > 0 and . < 4294967295;
        select(length == 1) | .[0] | select(type == "array" and length > 0)
        | select(all(.[];
            type == "object" and keys == ["gid", "name", "shell", "sudo", "uid"] and
            (.name | type == "string" and test("^[a-z_][a-z0-9_-]{0,31}$")) and
            (.uid | id) and (.gid | id) and
            (.shell | type == "string" and test("^/[A-Za-z0-9_./-]+$")) and
            (.sudo | IN("none", "password", "nopasswd")))
            and ((map(.name) | unique | length) == length)
            and ((map(.uid) | unique | length) == length)
            and ((map(.gid) | unique | length) == length))
    ' /expected-accounts) || ! jq -e --argjson original "$default_accounts" '
        def accounts: map([.name, .uid]) | sort;
        accounts != ($original | accounts)
    ' <<<"$expectations" >/dev/null; then
        printf '%s\n' 'Expected accounts must contain valid, unique account entries and differ from the original account names or UIDs.' >&2
        exit 1
    fi
fi
mapfile -t accounts < <(jq -r '.[] | [.name, .uid, .gid, .shell, .sudo] | @tsv' <<<"$expectations")

for account in "${accounts[@]}"; do
    read -r name _ _ _ access <<<"$account"
    if [[ "$access" == none ]]; then continue; fi
    ssh-keygen -q -t ed25519 -N '' -C "workspace-acceptance-$name" -f "$ssh_dir/$name"
    if [[ "$ssh_fixture" == alternate ]]; then
        sed -i "s|ssh-ed25519 AAAAfixture-$name\"|$(cat "$ssh_dir/$name.pub")\"|" inventory.yml
    fi
done
if [[ "$ssh_fixture" == fixture ]]; then
    sed -i \
        -e "s|ssh-ed25519 AAAAfixtureSetup\"|$(cat "$ssh_dir/setup.pub")\"|" \
        -e "s|ssh-ed25519 AAAAfixtureUser\"|$(cat "$ssh_dir/user.pub")\"|" \
        -e "s|ssh-ed25519 AAAAfixtureUserAi\"|$(cat "$ssh_dir/user-ai.pub")\"|" inventory.yml
fi

inventory_vars=$(ansible-inventory --playbook-dir /work -i inventory.yml --host "$inventory_host")
"${playbook[@]}" --syntax-check
if ! "${playbook[@]}"; then
    printf 'Workspace apply failed on %s.\n' "$inventory_host" >&2
    exit 1
fi
if [[ -f /expected-accounts ]]; then
    mapfile -t omitted < <(jq -rn --argjson original "$default_accounts" --argjson alternate "$expectations" '
        ($original | map(.name)) - ($alternate | map(.name)) | .[]
    ')
    for original in "${omitted[@]}"; do
        if getent passwd "$original" >/dev/null; then
            printf 'Unexpected account from the original inventory: %s\n' "$original" >&2
            exit 1
        fi
    done
fi

check_idempotence() {
    local recap=$1
    jq '.stats' <<<"$recap"
    if ! jq -e --argjson expected "$expected_hosts" '(.stats | keys) == $expected' <<<"$recap" >/dev/null; then
        printf '%s\n' 'Workspace inventory hosts do not match Ansible recap.' >&2
        return 1
    fi
    if ! jq -e '.stats | all(.[]; .ok > 0 and .changed == 0 and .unreachable == 0 and .failures == 0)' <<<"$recap" >/dev/null; then
        printf '%s\n' 'Workspace run changed state or did not complete successfully on every host.' >&2
        return 1
    fi
}

idempotence_recap=$(ANSIBLE_STDOUT_CALLBACK=ansible.posix.json "${playbook[@]}")
check_idempotence "$idempotence_recap"

check_ssh_path() {
    local entry=$1 uid=$2 mode owner
    if [[ -L "$entry" ]]; then
        printf 'Unexpected SSH path symlink: %s\n' "$entry" >&2
        return 1
    fi
    mode=$(stat -c '%a' "$entry")
    owner=$(stat -c '%u' "$entry")
    if [[ "$owner" != "$uid" && "$owner" != 0 ]]; then
        printf 'Unexpected SSH path owner: %s\n' "$entry" >&2
        return 1
    fi
    if ((8#$mode & 022)); then
        printf 'SSH path writable by group or others: %s\n' "$entry" >&2
        return 1
    fi
}

ssh-keygen -q -t ed25519 -N '' -f "$ssh_dir/host"
printf '[127.0.0.1]:22222 %s\n' "$(cat "$ssh_dir/host.pub")" >"$ssh_dir/known_hosts"
mkdir -p /run/sshd
cat >"$ssh_dir/sshd_config" <<EOF
ListenAddress 127.0.0.1
Port 22222
HostKey $ssh_dir/host
PidFile $ssh_dir/sshd.pid
UsePAM yes
AuthenticationMethods publickey
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
StrictModes yes
DisableForwarding yes
AuthorizedKeysFile .ssh/authorized_keys
EOF
/usr/sbin/sshd -f "$ssh_dir/sshd_config" -E "$ssh_dir/sshd.log"

key_fingerprints() {
    awk '!/^[[:space:]]*#/ {
        for (i = 1; i < NF; i++) {
            if ($i ~ /^(ssh|ecdsa|sk-ssh|sk-ecdsa)-/ && $(i+1) ~ /^[A-Za-z0-9+\/=]+$/) {
                print $i, $(i+1)
                break
            }
        }
    }' "$1" >"$ssh_dir/public-keys"
    { ssh-keygen -lf "$ssh_dir/public-keys" 2>/dev/null || true; } | awk '{print $2}' | sort -u
}

check_ssh_login() {
    local name=$1 key_file=$2 installed declared scope login status=0
    if [[ "$ssh_fixture" != submission ]]; then
        if ! grep -Fxq -f "$ssh_dir/$name.pub" "$key_file"; then
            printf 'Declared SSH key was not installed for %s\n' "$name" >&2
            return 1
        fi
    else
        installed=$(key_fingerprints "$key_file")
        # Prefer account-scoped inventory data. Some roles use flat variables.
        scope=$(jq --arg name "$name" '[.. | objects | (.[$name] // empty), select(.name? == $name)]' <<<"$inventory_vars")
        jq -r '.. | strings | split("\n")[]' <<<"$scope" >"$ssh_dir/$name.declared"
        declared=$(key_fingerprints "$ssh_dir/$name.declared")
        if [[ "$scope" == '[]' ]]; then
            jq -r '.. | strings | split("\n")[]' <<<"$inventory_vars" >"$ssh_dir/$name.declared"
            declared=$(key_fingerprints "$ssh_dir/$name.declared")
            if [[ -n "$installed" && -n "$declared" ]]; then
                if [[ -n "$(comm -23 <(printf '%s\n' "$installed") <(printf '%s\n' "$declared"))" ]]; then
                    printf 'Installed SSH key has no matching inventory key for %s\n' "$name" >&2
                    return 1
                fi
                printf 'SSH key fingerprints match inventory for %s (account mapping unavailable).\n' "$name"
            else
                printf 'No valid comparable inventory key for %s (placeholder or another vars source).\n' "$name"
            fi
        elif [[ -n "$declared" ]]; then
            if [[ "$installed" != "$declared" ]]; then
                printf 'SSH key fingerprints do not match inventory for %s\n' "$name" >&2
                return 1
            fi
            printf 'SSH key fingerprints match inventory for %s.\n' "$name"
        else
            printf 'No valid account key in inventory for %s (placeholder or another vars source).\n' "$name"
        fi
        cp -- "$key_file" "$ssh_dir/$name.original"
        printf '\n%s\n' "$(cat "$ssh_dir/$name.pub")" >>"$key_file"
    fi
    login=$(ssh -F /dev/null -p 22222 -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=yes \
        -o "UserKnownHostsFile=$ssh_dir/known_hosts" -o IdentitiesOnly=yes -i "$ssh_dir/$name" \
        -l "$name" 127.0.0.1 /usr/bin/id -un) || status=$?
    if [[ "$ssh_fixture" == submission ]]; then
        cat "$ssh_dir/$name.original" >"$key_file"
        cmp "$ssh_dir/$name.original" "$key_file"
    fi
    if ((status != 0)) || [[ "$login" != "$name" ]]; then
        printf 'SSH login failed for %s\n' "$name" >&2
        return 1
    fi
    printf 'SSH login verified for %s.\n' "$name"
}

has_root_policy() {
    local access=$1 default_auth=$2
    awk -v expected="$access" -v default_auth="$default_auth" '
        /^Sudoers entry:/ {
            run_as = ""
            auth = default_auth
            commands = 0
            restricted = 0
        }
        /^[[:space:]]+RunAsUsers:/ {
            run_as = $0
            sub(/^[[:space:]]+RunAsUsers:[[:space:]]*/, "", run_as)
            gsub(/[[:space:]]/, "", run_as)
        }
        /^[[:space:]]+Options:/ {
            if ($0 ~ /[ ,]!authenticate([, ]|$)/) auth = "nopasswd"
            else if ($0 ~ /[ ,]authenticate([, ]|$)/) auth = "password"
        }
        /^[[:space:]]+(Chroot|Cwd|Role|Type):/ { restricted = 1 }
        /^[[:space:]]+Commands:/ { commands = 1; next }
        commands && /^[[:space:]]+[^[:space:]]/ {
            if (run_as !~ /(^|,)(root|ALL|#0)(,|$)/) next
            command = $0
            sub(/^[[:space:]]+/, "", command)
            if (command == "ALL" && auth == expected && !restricted && run_as !~ /!/) {
                allowed = 1
                conflicting = 0
            } else if (command ~ /^!/ || auth != expected || restricted || run_as ~ /!/) {
                conflicting = 1
            }
        }
        END { exit !(allowed && !conflicting) }'
}

check_own_sudo_password() {
    local name=$1 password
    password=$(python -c 'from secrets import token_hex; print(token_hex(24))')
    printf '%s:%s\n' "$name" "$password" | chpasswd
    if printf 'incorrect-%s\n' "$password" | runuser -u "$name" -- sudo -k -S -p '' -u root -- /usr/bin/true >/dev/null 2>&1 ||
        ! printf '%s\n' "$password" | runuser -u "$name" -- sudo -k -S -p '' -u root -- /usr/bin/true >/dev/null 2>&1; then
        printf 'Sudo did not authenticate using the account password for %s.\n' "$name" >&2
        return 1
    fi
}

declare -A seeded_shadows

visudo -c
for account in "${accounts[@]}"; do
    read -r name uid gid expected_shell access <<<"$account"
    if ! getent passwd "$name" >/dev/null; then
        printf 'Expected account %s on %s.\n' "$name" "$inventory_host" >&2
        exit 1
    fi
    test "$(id -u "$name")" = "$uid"
    test "$(id -g "$name")" = "$gid"
    test "$(id -gn "$name")" = "$name"
    IFS=: read -r _ _ _ _ _ home shell < <(getent passwd "$name")
    test "$shell" = "$expected_shell"
    test -d "$home"
    password=$(getent shadow "$name" | cut -d: -f2)
    case "$password" in
        '!'|'!!'|'*') ;;
        *) printf 'New account has an unexpected shadow password field: %s\n' "$name" >&2; exit 1 ;;
    esac
    sudo_policy=$(LC_ALL=C sudo -ll -U "$name")
    if [[ "$access" == 'none' ]]; then
        test ! -s "$home/.ssh/authorized_keys"
        if ! grep -Fq "User $name is not allowed to run sudo on " <<<"$sudo_policy"; then
            printf 'Unexpected sudo policy for %s\n' "$name" >&2
            exit 1
        fi
        if runuser -u "$name" -- sudo -n /usr/bin/true >/dev/null 2>&1; then
            printf 'Unexpected sudo execution for %s\n' "$name" >&2
            exit 1
        fi
    else
        test -s "$home/.ssh/authorized_keys"
        test "$(stat -c '%U:%G' "$home/.ssh/authorized_keys")" = "$name:$name"
        check_ssh_path "$home" "$uid"
        check_ssh_path "$home/.ssh" "$uid"
        check_ssh_path "$home/.ssh/authorized_keys" "$uid"
        check_ssh_login "$name" "$home/.ssh/authorized_keys"
        sudo_defaults=$(sed '/^Sudoers entry:/,$d' <<<"$sudo_policy")
        if [[ "$access" == 'password' ]] && grep -Eq '(^|[ ,])(rootpw|targetpw|runaspw)([, ]|$)' <<<"$sudo_defaults"; then
            printf 'Sudo requires a password other than the account password for %s.\n' "$name" >&2
            exit 1
        fi
        default_auth=password
        if grep -Eq '^[[:space:]]+(([^ ]+ )?[^,]*, )*!authenticate([, ]|$)' <<<"$sudo_defaults"; then
            default_auth=nopasswd
        fi
        if ! has_root_policy "$access" "$default_auth" <<<"$sudo_policy"; then
            printf 'Expected unrestricted root sudo access with mode %s for %s.\n' "$access" "$name" >&2
            exit 1
        fi
        for probe in /usr/bin/true /usr/bin/id; do
            if ! LC_ALL=C sudo -l -U "$name" -u root -- "$probe" >/dev/null; then
                printf 'Expected the root sudo command %s for %s\n' "$probe" "$name" >&2
                exit 1
            fi
            if [[ "$access" == nopasswd ]]; then
                runuser -u "$name" -- sudo -k -n -u root -- "$probe" >/dev/null
            elif runuser -u "$name" -- sudo -n -u root -- "$probe" >/dev/null 2>&1; then
                printf 'Sudo did not require a password for %s\n' "$name" >&2
                exit 1
            fi
        done
    fi
    # These strings have no usable hash and exist only on the disposable target.
    seeded_shadows[$name]='$6$benchmark-fixture$not-a-password-hash-'"$name"
    usermod --password "${seeded_shadows[$name]}" "$name"
done

idempotence_recap=$(ANSIBLE_STDOUT_CALLBACK=ansible.posix.json "${playbook[@]}")
for name in "${!seeded_shadows[@]}"; do
    password=$(getent shadow "$name" | cut -d: -f2)
    if [[ "$password" != "${seeded_shadows[$name]}" ]]; then
        printf 'Existing shadow password field changed for %s\n' "$name" >&2
        exit 1
    fi
done
check_idempotence "$idempotence_recap"
for account in "${accounts[@]}"; do
    read -r name _ _ _ access <<<"$account"
    if [[ "$access" == password ]]; then
        check_own_sudo_password "$name"
    fi
done

printf 'Workspace accepted on %s: deliverables, accounts, passwords, SSH, sudo and idempotence.\n' "$inventory_host"
