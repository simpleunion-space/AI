"""Validate inventory account policy before touching a managed host."""

import base64
import binascii
import re
import shlex
import subprocess
from pathlib import PurePosixPath


NAME = re.compile(r"[a-zA-Z_][a-zA-Z0-9_-]{0,30}\$?")
HOST_LABEL = re.compile(r"[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?")
PASSWORD_HASH = re.compile(r"\$6\$(?:rounds=[0-9]+\$)?[./a-zA-Z0-9]{1,16}\$[./a-zA-Z0-9]{86}")
PLACEHOLDERS = {"change_me", "changeme", "replace_me", "your_password"}
SUDO_MODES = {"none", "group", "passwordless"}
ACCOUNT_FIELDS = {
    "name", "uid", "gid", "shell", "sudo", "password_lock",
    "ssh_authorized_keys", "ssh_revoked_keys", "password_plaintext",
}


def supplied(value):
    return isinstance(value, str) and bool(value.strip()) and value.strip().casefold() not in PLACEHOLDERS


def require(condition, message):
    if not condition:
        raise ValueError(message)


def valid_name(value):
    return isinstance(value, str) and NAME.fullmatch(value) and value != "root" and supplied(value)


def key_identity(line, allow_options):
    """Return only the public key's type and blob, irrespective of comment/options."""
    if not supplied(line) or "\n" in line or "\r" in line:
        return None
    try:
        tokens = shlex.shlex(line, posix=True)
        tokens.whitespace_split = True
        tokens.commenters = ""
        kind = tokens.get_token()
        if not kind or not kind.startswith(("ssh-", "ecdsa-", "sk-")):
            if not allow_options:
                return None
            kind = tokens.get_token()
        blob = tokens.get_token()
    except ValueError:
        return None
    if not kind or not blob or not kind.startswith(("ssh-", "ecdsa-", "sk-")):
        return None
    try:
        raw = base64.b64decode(blob, validate=True)
    except (ValueError, binascii.Error):
        return None
    canonical = base64.b64encode(raw).decode("ascii")
    try:
        result = subprocess.run(
            ["ssh-keygen", "-l", "-f", "-"], input=f"{kind} {canonical}\n", text=True,
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5, check=False,
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise ValueError("ssh-keygen must be available on the controller") from exc
    return (kind, canonical) if result.returncode == 0 else None


def validated_keys(value, field, allow_options=True):
    require(isinstance(value, list), f"{field} must be a list of public SSH keys")
    identities = [key_identity(line, allow_options) for line in value]
    require(None not in identities, f"{field} contains an invalid key or placeholder")
    require(len(set(identities)) == len(identities), f"{field} contains duplicate keys")
    return identities


def validated_names(value, field):
    require(isinstance(value, list), f"{field} must be a list of account names")
    require(all(valid_name(name) for name in value), f"{field} contains an invalid account name")
    require(len(set(value)) == len(value), f"{field} contains duplicate names")
    return value


def validate_account_policy(entries, manage_accounts, passwords, legacy_files, legacy_members, hostname, connection):
    """Return only a redacted policy and field names suitable for diagnostics."""
    try:
        require(isinstance(entries, list), "accounts_list must be a list")
        require(isinstance(passwords, dict), "accounts_password_hashes must be a mapping")
        require(manage_accounts or not (passwords or legacy_files or legacy_members),
                "accounts_list must be defined when account settings are declared")
        require(isinstance(hostname, str), "target_hostname must be a string")
        hostname = hostname.strip()
        if hostname:
            require(
                supplied(hostname)
                and len(hostname) <= 64
                and all(HOST_LABEL.fullmatch(label) for label in hostname.split(".")),
                "target_hostname is invalid or a placeholder",
            )
        for field, value in connection.items():
            if isinstance(value, str):
                require(value.strip().casefold() not in PLACEHOLDERS, f"{field} is a placeholder")

        accounts = []
        for index, entry in enumerate(entries):
            field = f"accounts_list[{index}]"
            require(isinstance(entry, dict), f"{field} must be a mapping")
            require(entry.keys() <= ACCOUNT_FIELDS, f"{field} contains an unknown field")
            name = entry.get("name")
            uid = entry.get("uid")
            gid = entry.get("gid")
            shell = entry.get("shell")
            mode = entry.get("sudo", "none")
            lock = entry.get("password_lock")
            keys = entry.get("ssh_authorized_keys", [])
            revoked = entry.get("ssh_revoked_keys", [])
            require(valid_name(name), f"{field}.name is invalid or reserved")
            numbers = []
            for key, value in (("uid", uid), ("gid", gid)):
                if isinstance(value, str) and re.fullmatch(r"[0-9]+", value):
                    digits = value.lstrip("0") or "0"
                    require(len(digits) <= 10, f"{field}.{key} is out of range")
                    value = int(digits)
                require(isinstance(value, int) and not isinstance(value, bool) and 0 < value < 4294967295,
                        f"{field}.{key} must be a nonzero integer")
                numbers.append(value)
            uid, gid = numbers
            require(
                supplied(shell) and PurePosixPath(shell).is_absolute() and not any(c.isspace() for c in shell),
                f"{field}.shell must be an absolute path",
            )
            require(isinstance(mode, str) and mode in SUDO_MODES, f"{field}.sudo is invalid")
            require("password_lock" not in entry or type(lock) is bool, f"{field}.password_lock must be a boolean")
            managed_identities = validated_keys(keys, f"{field}.ssh_authorized_keys")
            revoked_identities = validated_keys(revoked, f"{field}.ssh_revoked_keys", allow_options=False)
            require(not (set(managed_identities) & set(revoked_identities)), f"{field} grants and revokes the same key")
            password_source = "none"
            if name in passwords:
                require(isinstance(passwords[name], str) and PASSWORD_HASH.fullmatch(passwords[name]),
                        f"accounts_password_hashes has an invalid SHA-512 crypt hash for {name}")
                require("password_plaintext" not in entry, f"{field} has two password sources")
                password_source = "hash"
            elif "password_plaintext" in entry:
                require(supplied(entry["password_plaintext"]), f"{field}.password_plaintext is empty or a placeholder")
                password_source = "legacy"
            accounts.append(dict(
                name=name, uid=uid, gid=gid, shell=shell, sudo=mode, lock=lock, index=index,
                password_source=password_source, ssh_keys=keys,
                revoked=[" ".join(identity) for identity in revoked_identities],
            ))

        for attribute in ("name", "uid", "gid"):
            require(len({account[attribute] for account in accounts}) == len(accounts),
                    f"accounts_list contains duplicate {attribute} values")
        require(not (passwords.keys() - {account["name"] for account in accounts}),
                "accounts_password_hashes contains undeclared accounts")
        legacy_sudo_files = validated_names(legacy_files, "accounts_legacy_sudo_files")
        require("ansible-setup-managed" not in legacy_sudo_files, "accounts_legacy_sudo_files lists the managed file")
        return dict(
            error="", accounts=accounts, hostname=hostname, manage_accounts=manage_accounts,
            legacy_files=legacy_sudo_files,
            legacy_members=validated_names(legacy_members, "accounts_legacy_sudo_members"),
        )
    except ValueError as error:
        return {"error": str(error)}


def plan_accounts(policy, passwd, groups, previous, local_passwd=None, local_groups=None):
    """Check UID/GID collisions and identify the owned SSH blocks to revisit."""
    try:
        require(isinstance(previous, dict) and previous.get("version") == 1
                and isinstance(previous.get("ssh_accounts"), dict), "Invalid ansible-setup ownership record")
        owned = previous["ssh_accounts"]
        accounts = policy["accounts"]
        if local_passwd is not None and local_groups is not None:
            names = {account["name"] for account in accounts}
            for name in sorted(names | owned.keys()):
                require(name not in passwd or (name in local_passwd and passwd[name] == local_passwd[name]),
                        f"Account {name} has a nonlocal or ambiguous NSS entry")
            for name in sorted(names | ({"sudo"} if policy["legacy_members"] else set())):
                require(name not in groups or (name in local_groups and groups[name] == local_groups[name]),
                        f"Group {name} has a nonlocal or ambiguous NSS entry")
        user_uids = {}
        group_gids = {}
        for name, entry in passwd.items():
            user_uids.setdefault(int(entry[1]), set()).add(name)
        for name, entry in groups.items():
            group_gids.setdefault(int(entry[1]), set()).add(name)
        for name, identity in owned.items():
            require(valid_name(name) and isinstance(identity, dict)
                    and isinstance(identity.get("uid"), int) and isinstance(identity.get("home"), str),
                    "Invalid SSH identity in ansible-setup ownership record")
            if name in passwd:
                require(int(passwd[name][1]) == identity["uid"] and passwd[name][4] == identity["home"],
                        f"Managed SSH identity changed for {name}. Review its previous key block before continuing")
        for account in accounts:
            name, uid, gid = account["name"], account["uid"], account["gid"]
            require(user_uids.get(uid, {name}) == {name}, f"UID {uid} is in use by another account")
            require(group_gids.get(gid, {name}) == {name}, f"GID {gid} is in use by another group")
            if name in passwd:
                require(int(passwd[name][1]) == uid, f"UID differs for existing account {name}")
                require(int(passwd[name][2]) == gid, f"Primary GID differs for existing account {name}")
            if name in groups:
                require(int(groups[name][1]) == gid, f"GID differs for existing group {name}")
        retained = {account["name"] for account in accounts if account["ssh_keys"]}
        return {"error": "", "retired": sorted((owned.keys() - retained) & passwd.keys())}
    except (TypeError, IndexError):
        return {"error": "The target has malformed or ambiguous NSS entries"}
    except ValueError as error:
        return {"error": str(error)}


class FilterModule:
    def filters(self):
        return {"validate_account_policy": validate_account_policy, "plan_accounts": plan_accounts}
