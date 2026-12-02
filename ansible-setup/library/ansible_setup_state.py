#!/usr/bin/python
"""Read the ownership registry from a protected root-owned path."""

import json
import os
import stat
from pathlib import Path

from ansible.module_utils.basic import AnsibleModule


EMPTY_STATE = {"version": 1, "ssh_accounts": {}}
MAX_STATE_BYTES = 4 * 1024 * 1024


def read_state(path):
    if not path.is_absolute() or ".." in path.parts:
        raise ValueError("The SSH ownership registry needs an absolute, normalized path.")
    for directory in reversed(path.parents):
        try:
            info = directory.lstat()
        except FileNotFoundError:
            return False, EMPTY_STATE
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != 0 or info.st_mode & 0o022:
            raise ValueError("The SSH ownership registry parent must be a protected root-owned directory.")
    try:
        descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except FileNotFoundError:
        return False, EMPTY_STATE
    except OSError as error:
        raise ValueError("Cannot safely open the SSH ownership registry.") from error
    with os.fdopen(descriptor, "rb") as source:
        info = os.fstat(source.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_uid != 0 or info.st_mode & 0o022:
            raise ValueError("The SSH ownership registry must be a protected regular root-owned file.")
        data = source.read(MAX_STATE_BYTES + 1)
    if len(data) > MAX_STATE_BYTES:
        raise ValueError("The SSH ownership registry exceeds its size limit.")
    try:
        return True, json.loads(data)
    except (UnicodeError, json.JSONDecodeError) as error:
        raise ValueError("The SSH ownership registry contains invalid JSON.") from error


def main():
    module = AnsibleModule(
        argument_spec=dict(path=dict(type="path", required=True)),
        supports_check_mode=True,
    )
    try:
        exists, ownership = read_state(Path(module.params["path"]))
    except (OSError, ValueError) as error:
        module.fail_json(msg=str(error))
    module.exit_json(changed=False, exists=exists, ownership=ownership)


if __name__ == "__main__":
    main()
