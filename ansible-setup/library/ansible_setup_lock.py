#!/usr/bin/python
"""Serialize provisioning of a Linux target."""

import os
import re
import secrets
import stat
from pathlib import Path

from ansible.module_utils.basic import AnsibleModule


LOCK = Path("/run/ansible-setup.lock")


def acquire(module):
    busy = "Ansible setup is locked on this host. Check the other run before clearing /run/ansible-setup.lock."
    if module.check_mode:
        if os.path.lexists(LOCK):
            module.fail_json(msg=busy)
        module.exit_json(changed=False)

    token = secrets.token_hex(16)
    try:
        descriptor = os.open(LOCK, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    except FileExistsError:
        module.fail_json(msg=busy)
    try:
        with os.fdopen(descriptor, "w", encoding="ascii") as output:
            output.write(token + "\n")
    except OSError:
        LOCK.unlink()
        raise
    module.exit_json(changed=False, token=token)


def release(module):
    token = module.params["token"]
    if not token or not re.fullmatch(r"[a-f0-9]{32}", token):
        module.fail_json(msg="Missing or invalid provisioning lock token.")
    with os.fdopen(os.open(LOCK, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as source:
        metadata = os.fstat(source.fileno())
        if not stat.S_ISREG(metadata.st_mode) or metadata.st_uid != 0:
            module.fail_json(msg="Cannot release an invalid provisioning lock.")
        if source.read(34) != (token + "\n").encode("ascii"):
            module.fail_json(msg="Cannot release another run's provisioning lock.")
    LOCK.unlink()
    module.exit_json(changed=False)


def main():
    module = AnsibleModule(
        argument_spec=dict(
            state=dict(type="str", choices=["acquire", "release"], required=True),
            token=dict(type="str", no_log=True),
        ),
        supports_check_mode=True,
    )
    try:
        if module.params["state"] == "acquire":
            acquire(module)
        else:
            release(module)
    except OSError as error:
        module.fail_json(msg=f"Cannot manage the provisioning lock: {error.strerror}.")


if __name__ == "__main__":
    main()
