#!/usr/bin/python
"""Reconcile local password and lock state without passing a hash in argv."""

import ctypes
import pwd
import re

from ansible.module_utils.basic import AnsibleModule


CRYPT_ALPHABET = "./0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
BCRYPT_ALPHABET = "./ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
CRYPT_CHARS = r"[./a-zA-Z0-9]"
SHA_CRYPT = {1: (8, 22, 4), 5: (16, 43, 16), 6: (16, 86, 4)}


def stored_password(module, name):
    rc, output, _error = module.run_command(["/usr/bin/getent", "-s", "files", "shadow", name])
    fields = output.rstrip("\n").split(":")
    if rc == 0 and len(fields) == 9 and fields[0] == name:
        return fields[1]
    if rc == 2 and module.check_mode:
        try:
            pwd.getpwnam(name)
        except KeyError:
            return None
    module.fail_json(msg=f"Cannot verify the local shadow entry for {name}.")


def hash_setting(value, libcrypt):
    """Return a known, bounded setting whose digest can be checked locally."""
    # Unused bits in the last encoded digest character must be zero.
    if re.fullmatch(CRYPT_CHARS + "{13}", value) and value[-1] in CRYPT_ALPHABET[::4]:
        return value[:2]
    bcrypt = r"\$2[aby]\$(?:0[4-9]|1[0-2])\$" + CRYPT_CHARS + "{53}"
    if re.fullmatch(bcrypt, value) and value[-1] in BCRYPT_ALPHABET[::4]:
        return value[:29]
    yescrypt = (
        r"\$(y|gy)\$(" + CRYPT_CHARS + r"{1,32})\$"
        + CRYPT_CHARS + r"{1,86}\$" + CRYPT_CHARS + "{43}"
    )
    match = re.fullmatch(yescrypt, value)
    if match and value[-1] in CRYPT_ALPHABET[:16]:
        libcrypt.crypt_gensalt.argtypes = [ctypes.c_char_p, ctypes.c_ulong, ctypes.c_char_p, ctypes.c_int]
        libcrypt.crypt_gensalt.restype = ctypes.c_char_p
        prefix = f"${match[1]}$".encode("ascii")
        for cost in range(1, 6):
            generated = libcrypt.crypt_gensalt(prefix, cost, b"\0" * 16, 16)
            if generated and match[2].encode("ascii") == generated.split(b"$")[2]:
                return value.rsplit("$", 1)[0] + "$"
        return None
    for scheme, (salt_length, hash_length, digest_tail) in SHA_CRYPT.items():
        rounds = r"(?:rounds=([0-9]{4,9})\$)?" if scheme in (5, 6) else ""
        salt = CRYPT_CHARS + f"{{1,{salt_length}}}"
        digest = CRYPT_CHARS + f"{{{hash_length}}}"
        match = re.fullmatch(r"\$" + str(scheme) + r"\$" + rounds + salt + r"\$" + digest, value)
        if (match and value[-1] in CRYPT_ALPHABET[:digest_tail]
                and (not match.groups() or match[1] is None or 1000 <= int(match[1]) <= 1_000_000)):
            return value.rsplit("$", 1)[0] + "$"
    return None


def usable_hash(value):
    try:
        libcrypt = ctypes.CDLL("libcrypt.so.1")
        setting = hash_setting(value, libcrypt)
        if setting is None:
            return False
        libcrypt.crypt.argtypes = [ctypes.c_char_p, ctypes.c_char_p]
        libcrypt.crypt.restype = ctypes.c_char_p
        result = libcrypt.crypt(b"ansible-setup-format-check", value.encode("ascii"))
        return bool(result and result.startswith(setting.encode("ascii")) and len(result) == len(value))
    except (OSError, AttributeError):
        return False


def main():
    module = AnsibleModule(
        argument_spec=dict(
            name=dict(type="str", required=True),
            new_account=dict(type="bool", default=False),
            password_hash=dict(type="str", no_log=True),
            password_lock=dict(type="bool"),
        ),
        supports_check_mode=True,
    )
    name = module.params["name"]
    new_hash = module.params["password_hash"]
    lock = module.params["password_lock"]
    if not re.fullmatch(r"[a-zA-Z_][a-zA-Z0-9_-]{0,30}\$?", name) or name == "root":
        module.fail_json(msg="Invalid account name.")
    if new_hash is not None and not usable_hash(new_hash):
        module.fail_json(msg=f"Invalid password hash for {name}.")
    if lock is None and new_hash is None:
        module.exit_json(changed=False, would_change=False)

    current = stored_password(module, name)
    old_hash = (current or "").lstrip("!")
    if lock is False and new_hash is None and not usable_hash(old_hash):
        module.fail_json(msg=f"Cannot unlock {name} without a usable password hash.")

    if new_hash is not None:
        want_lock = lock if lock is not None else (
            not module.params["new_account"] and (current or "").startswith(("!", "*"))
        )
        desired = ("!" if want_lock else "") + new_hash
    elif lock:
        desired = current if current in ("!", "*") else "!" + old_hash
    else:
        desired = old_hash

    if desired == current or (current is None and new_hash is None and desired == "!"):
        module.exit_json(changed=False, would_change=False)
    if module.check_mode:
        module.exit_json(changed=True, would_change=True)

    if desired == old_hash:
        # -U removes one marker. Repeating it keeps password age and heals older !! records.
        commands = [("/usr/sbin/usermod", "-U", name)] * (len(current) - len(old_hash))
    elif desired == "!" + current:
        commands = [("/usr/sbin/usermod", "-L", name)]
    else:
        rc, _output, _error = module.run_command(
            ["/usr/sbin/chpasswd", "--encrypted"], data=f"{name}:{desired}",
        )
        if rc:
            module.fail_json(msg=f"Encrypted password update failed for {name}.")
        commands = []
    for command in commands:
        rc, _output, _error = module.run_command(list(command))
        if rc:
            module.fail_json(msg=f"Password lock update failed for {name}.")
    if stored_password(module, name) != desired:
        module.fail_json(msg=f"Password state did not converge for {name}.")
    module.exit_json(changed=True)


if __name__ == "__main__":
    main()
