#!/usr/bin/python
"""Verify point lookups on hosts where NSS enumeration may omit entries."""

import subprocess

from ansible.module_utils.basic import AnsibleModule


def lookup(database, key, local):
    command = ["/usr/bin/getent"]
    if local:
        command.extend(["-s", "files"])
    result = subprocess.run(
        [*command, database, str(key)],
        capture_output=True, check=False, text=True, timeout=5,
    )
    if result.returncode == 2 and not result.stdout:
        return None
    records = result.stdout.splitlines()
    if result.returncode != 0 or len(records) != 1:
        raise ValueError(f"Cannot verify the {database} lookup for {key}.")
    return records[0].split(":")


def local_lookup(database, key):
    effective = lookup(database, key, False)
    if effective != lookup(database, key, True):
        raise ValueError(f"Nonlocal or ambiguous NSS {database} entry for {key}.")
    return effective


def main():
    module = AnsibleModule(
        argument_spec=dict(
            accounts=dict(type="list", elements="list", required=True),
            previous_users=dict(type="list", elements="str", required=True),
            legacy_sudo=dict(type="bool", required=True),
        ),
        supports_check_mode=True,
    )
    accounts = module.params["accounts"]
    try:
        for name in sorted({item[0] for item in accounts} | set(module.params["previous_users"])):
            local_lookup("passwd", name)
        if module.params["legacy_sudo"]:
            local_lookup("group", "sudo")
        for name, uid, gid in accounts:
            local_lookup("group", name)
            user = local_lookup("passwd", uid)
            group = local_lookup("group", gid)
            if user is not None and user[0] != name:
                raise ValueError(f"UID {uid} is in use by another account.")
            if group is not None and group[0] != name:
                raise ValueError(f"GID {gid} is in use by another group.")
    except (OSError, UnicodeError, subprocess.TimeoutExpired):
        module.fail_json(msg="Cannot query the local and effective NSS databases.")
    except ValueError as error:
        module.fail_json(msg=str(error))
    module.exit_json(changed=False)


if __name__ == "__main__":
    main()
