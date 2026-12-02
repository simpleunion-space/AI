#!/usr/bin/python
"""Verify that system changes can preserve the current administrative session."""

import os
import pwd
import subprocess
from pathlib import Path

from ansible.module_utils.basic import AnsibleModule
from ansible.module_utils.service import is_systemd_managed


CAP_SYS_ADMIN = 1 << 21


def command(argv, **kwargs):
    return subprocess.run(argv, capture_output=True, check=False, text=True, timeout=10, **kwargs)


def sudo_policy(host_args, bootstrap):
    result = command(["/usr/bin/sudo", "-n", *host_args, "-ll", "-U", bootstrap], env={**os.environ, "LC_ALL": "C"})
    if result.returncode:
        return []
    # Keep effective Defaults and grants while dropping the host-labelled headings.
    return [line for line in result.stdout.splitlines()
            if line.startswith((" ", "\t", "Sudoers entry:"))]


def can_set_active_hostname(process):
    status = Path(f"/proc/{process}/status").read_text().splitlines()
    capabilities = next((line.split()[1] for line in status if line.startswith("CapEff:")), "0")
    return bool(int(capabilities, 16) & CAP_SYS_ADMIN)


def check_hostname(module, hostname, bootstrap):
    if hostname == os.uname().nodename:
        return
    if bootstrap != "root":
        result = command([
            "/usr/bin/sudo", "-n", "-h", hostname, "-l", "-U", bootstrap, "-u", "root",
            "--", "/bin/sh", "-c", "exec /usr/bin/id -u",
        ])
        current_policy = sudo_policy([], bootstrap)
        if (result.returncode or not result.stdout.strip() or not current_policy
                or current_policy != sudo_policy(["-h", hostname], bootstrap)):
            raise ValueError("Cannot verify bootstrap sudo on the requested hostname. Rerun as root or a separate administrator.")
    if is_systemd_managed(module):
        result = command(["/usr/bin/hostnamectl", "--transient"])
        if result.returncode or not result.stdout.strip():
            raise ValueError("Cannot contact the systemd backend for changing the active hostname.")
        owner = command([
            "/usr/bin/busctl", "--system", "call", "org.freedesktop.DBus", "/org/freedesktop/DBus",
            "org.freedesktop.DBus", "GetConnectionUnixProcessID", "s", "org.freedesktop.hostname1",
        ])
        fields = owner.stdout.split()
        if owner.returncode or len(fields) != 2 or fields[0] != "u" or not fields[1].isdigit():
            raise ValueError("Cannot identify the systemd backend for changing the active hostname.")
        if not can_set_active_hostname(fields[1]):
            raise ValueError("The systemd backend lacks the capability to change the active hostname.")
    elif not os.access("/bin/hostname", os.X_OK) or not can_set_active_hostname("self"):
        raise ValueError("Cannot change the active hostname with the available process capabilities.")


def check_shell(shell, bootstrap):
    identity = pwd.getpwnam(bootstrap)
    if (identity.pw_shell or "/bin/sh") == shell:
        return
    message = "Cannot verify SSH command execution with the requested bootstrap shell. Rerun as root or a separate administrator."
    try:
        listed_shells = set(Path("/etc/shells").read_text().splitlines())
        if shell not in listed_shells:
            raise ValueError(message)
        result = command(
            [shell, "-c", "printf '%s' ansible-setup-shell"],
            cwd=identity.pw_dir,
            env={"HOME": identity.pw_dir, "USER": bootstrap, "LOGNAME": bootstrap, "SHELL": shell,
                 "PATH": "/usr/bin:/bin", "LC_ALL": "C"},
            user=identity.pw_uid, group=identity.pw_gid,
            extra_groups=os.getgrouplist(bootstrap, identity.pw_gid),
        )
    except (OSError, subprocess.TimeoutExpired) as error:
        raise ValueError(message) from error
    if result.returncode or result.stdout != "ansible-setup-shell":
        raise ValueError(message)


def main():
    module = AnsibleModule(
        argument_spec=dict(
            bootstrap_user=dict(type="str", required=True),
            hostname=dict(type="str"),
            shell=dict(type="path"),
        ),
        required_one_of=[("hostname", "shell")],
        mutually_exclusive=[("hostname", "shell")],
        supports_check_mode=True,
    )
    params = module.params
    if os.geteuid() != 0:
        module.fail_json(msg="System prerequisites must be checked as root.")
    try:
        if params["hostname"]:
            check_hostname(module, params["hostname"], params["bootstrap_user"])
        else:
            check_shell(params["shell"], params["bootstrap_user"])
    except ValueError as error:
        module.fail_json(msg=str(error))
    except (OSError, KeyError, subprocess.TimeoutExpired):
        module.fail_json(msg="Cannot verify the active hostname backend or bootstrap access. Review the target and use root or a separate administrator.")
    module.exit_json(changed=False)


if __name__ == "__main__":
    main()
