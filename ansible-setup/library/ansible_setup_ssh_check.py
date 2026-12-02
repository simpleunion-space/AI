#!/usr/bin/python
"""Verify managed authorized_keys lines and the SSH daemon's key source."""

import base64
import glob
import grp
import ipaddress
import json
import os
import pwd
import re
import shlex
import stat
import subprocess
import tempfile
from contextlib import suppress
from pathlib import Path

from ansible.module_utils.basic import AnsibleModule


KEY_TYPES = ("ssh-", "ecdsa-", "sk-")
KEY_FLAGS = {
    "restrict", "cert-authority", "no-agent-forwarding", "no-port-forwarding",
    "no-pty", "no-user-rc", "no-x11-forwarding", "agent-forwarding",
    "port-forwarding", "pty", "user-rc", "x11-forwarding", "no-touch-required",
    "verify-required",
}
KEY_OPTION = re.compile(r'([a-zA-Z-]+)(?:="((?:\\"|[^"])*)")?(,|$)')
MANAGED_BEGIN = "# BEGIN ANSIBLE SETUP MANAGED SSH KEYS"
MANAGED_END = "# END ANSIBLE SETUP MANAGED SSH KEYS"
KEY_SETTINGS = {
    "authorizedkeysfile", "pubkeyauthentication", "authenticationmethods",
    "pubkeyacceptedalgorithms", "pubkeyacceptedkeytypes", "casignaturealgorithms",
    "allowusers", "denyusers", "allowgroups", "denygroups",
    "requiredrsasize", "revokedkeys",
}
DEFAULT_KEY_PATHS = (".ssh/authorized_keys", ".ssh/authorized_keys2")
MAX_KEY_FILE = 4 * 1024 * 1024


def split_options(line):
    """Split off the optional first token using authorized_keys quoting."""
    if not line or line.startswith("#"):
        return "", ""
    if line.startswith(KEY_TYPES):
        return "", line
    quoted = False
    escaped = False
    for offset, char in enumerate(line):
        if escaped:
            if char == '"':
                escaped = False
                continue
            escaped = False
        if char == "\\":
            escaped = True
        elif char == '"':
            quoted = not quoted
        elif char.isspace() and not quoted:
            return line[:offset], line[offset:].lstrip()
    return "", ""


def key_record(line):
    options, key = split_options(line.strip())
    fields = key.split(None, 2)
    if len(fields) < 2 or not fields[0].startswith(KEY_TYPES):
        return None
    try:
        return (fields[0], base64.b64decode(fields[1], validate=True)), options
    except ValueError:
        return None


def valid_from(value):
    for entry in value.split(","):
        pattern = entry.removeprefix("!")
        if "/" in pattern:
            try:
                ipaddress.ip_network(pattern)
            except ValueError:
                return False
        elif ":" in pattern:
            try:
                ipaddress.IPv6Address(pattern)
            except ValueError:
                return False
        elif not re.fullmatch(r"[a-zA-Z0-9.*?-]+", pattern):
            return False
    return True


def option_names(options):
    seen = set()
    while options:
        match = KEY_OPTION.match(options)
        if not match:
            return None
        name, value, delimiter = match.groups()
        name = name.casefold()
        if name in seen:
            return None
        if value is None:
            if name not in KEY_FLAGS:
                return None
        elif name == "from":
            if not valid_from(value):
                return None
        elif name != "command":
            return None
        seen.add(name)
        options = options[match.end():]
        if delimiter and not options:
            return None
    return seen


def desired_keys(lines):
    desired = {}
    for line in lines:
        record = key_record(line)
        if "\0" in line or len(line.encode("utf-8")) >= 8192 or not record or option_names(record[1]) is None:
            raise ValueError("Invalid or unsupported options in a managed SSH key")
        identity, options = record
        desired[identity] = options
    return desired


def read_key_file(path):
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except FileNotFoundError:
        return b"", None
    with os.fdopen(fd, "rb") as source:
        info = os.fstat(source.fileno())
        if not stat.S_ISREG(info.st_mode):
            raise ValueError("Authorized keys must be a regular file")
        content = source.read(MAX_KEY_FILE + 1)
        if len(content) > MAX_KEY_FILE:
            raise ValueError("Authorized keys file exceeds the managed size limit")
    return content, info


def inspect_key_lines(lines, desired, allow_managed_block=True, inspect_managed_block=True):
    start = end = None
    for offset, raw in enumerate(lines):
        line = raw.decode("utf-8", errors="surrogateescape").rstrip("\r\n")
        if inspect_managed_block and line == MANAGED_BEGIN and start is None:
            if not allow_managed_block:
                raise ValueError("The home skeleton already contains a managed authorized_keys block")
            start = offset
        elif inspect_managed_block and line == MANAGED_END and start is not None and end is None:
            end = offset + 1
        elif inspect_managed_block and line in (MANAGED_BEGIN, MANAGED_END):
            raise ValueError("Malformed managed authorized_keys block")
        elif start is None or end is not None:
            record = key_record(line)
            if record and record[0] in desired and record[1] != desired[record[0]]:
                raise ValueError("Managed SSH key conflicts with options on a manual line")
    if start is not None and end is None:
        raise ValueError("Malformed managed authorized_keys block")
    return start, end


def check_manual_keys(path, desired, **kwargs):
    content, _ = read_key_file(path)
    inspect_key_lines(content.splitlines(keepends=True), desired, **kwargs)


def inherited_home_mode():
    settings = dict(re.findall(
        r"(?m)^[ \t]*(HOME_MODE|UMASK)[ \t]+([^\s#]+)",
        Path("/etc/login.defs").read_text(),
    ))
    mask = settings.get("HOME_MODE", settings.get("UMASK", "022"))
    if not re.fullmatch(r"0[0-7]{0,3}", mask):
        raise ValueError("Cannot verify home permissions in login.defs")
    mode = int(mask, 8)
    return mode if "HOME_MODE" in settings else 0o777 & ~mode


def check_skeleton(skeleton, desired):
    home_mode = inherited_home_mode()
    if home_mode & 0o022 or home_mode & 0o300 != 0o300:
        raise ValueError("The planned home directory would have unsafe permissions")
    directory = Path(skeleton) / ".ssh"
    try:
        mode = directory.lstat().st_mode
    except FileNotFoundError:
        return
    if not stat.S_ISDIR(mode) or mode & 0o022 or mode & 0o300 != 0o300:
        raise ValueError("The home skeleton contains an unsafe .ssh directory")
    path = directory / "authorized_keys"
    try:
        mode = path.lstat().st_mode
    except FileNotFoundError:
        return
    if not stat.S_ISREG(mode) or mode & 0o022 or not mode & 0o400:
        raise ValueError("The home skeleton contains an unsafe authorized_keys file")
    check_manual_keys(path, desired, allow_managed_block=False)


def inspect_sshd_config(path, inherited=False, active=()):
    """Reject connection-dependent SSH key settings that one probe cannot verify."""
    canonical = path.resolve(strict=True)
    if canonical in active or len(active) >= 16:
        raise ValueError("Recursive sshd Include")
    dependent = inherited
    key_paths = set()
    for line in path.read_text().splitlines():
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        fields = re.split(r"[\s=]+", line.strip(), maxsplit=1)
        keyword = fields[0].casefold()
        if keyword not in {"match", "include", *KEY_SETTINGS}:
            continue
        arguments = shlex.split(fields[1] if len(fields) > 1 else "", comments=True)
        if keyword == "match":
            criteria = [argument.casefold() for argument in arguments]
            dependent = inherited or not (
                criteria == ["all"] or (len(criteria) == 2 and criteria[0] == "user")
            )
        elif keyword == "include":
            for pattern in arguments:
                for included in sorted(glob.glob(str(Path("/etc/ssh") / pattern))):
                    key_paths.update(inspect_sshd_config(Path(included), dependent, (*active, canonical)))
        elif dependent:
            raise ValueError("Connection-dependent sshd Match changes the SSH key source")
        elif keyword == "authorizedkeysfile":
            key_paths.add(tuple(arguments))
    return key_paths


def resolve_key_path_tokens(value, configured_paths):
    # sshd -T serializes path lists without quoting and loses token boundaries.
    candidates = {paths for paths in configured_paths | {DEFAULT_KEY_PATHS, ("none",)}
                  if " ".join(paths) == value}
    if len(candidates) != 1:
        raise ValueError("Cannot determine unambiguous effective sshd AuthorizedKeysFile paths")
    return candidates.pop()


def check_daemon_key_policy(identity, settings, revoked_file):
    key_type, data = identity
    public_key = f"{key_type} {base64.b64encode(data).decode('ascii')}\n"
    if key_type.startswith("ssh-rsa"):
        result = subprocess.run(
            ["/usr/bin/ssh-keygen", "-lf", "-"], input=public_key,
            capture_output=True, check=False, text=True, timeout=5,
        )
        if result.returncode or int(result.stdout.split()[0]) < int(settings.get("requiredrsasize", ["1024"])[0]):
            raise ValueError("Managed RSA key is too short for effective sshd RequiredRSASize")
    if revoked_file is None:
        return
    path, content = revoked_file
    if content.startswith(b"SSHKRL\n\0"):
        result = subprocess.run(
            ["/usr/bin/ssh-keygen", "-Q", "-f", path, "/dev/stdin"], input=public_key,
            capture_output=True, check=False, text=True, timeout=5,
        )
        if result.returncode:
            raise ValueError("Managed key is revoked or the effective sshd key revocation list cannot be verified")
    else:
        for line in content.decode("utf-8", errors="surrogateescape").splitlines():
            record = key_record(line)
            if record and record[0] == identity:
                raise ValueError("Managed key is revoked by the effective sshd RevokedKeys file")


def signature_algorithms(key_type):
    if key_type == "ssh-rsa":
        return {key_type, "rsa-sha2-256", "rsa-sha2-512"}
    if key_type == "ssh-rsa-cert-v01@openssh.com":
        return {key_type, "rsa-sha2-256-cert-v01@openssh.com", "rsa-sha2-512-cert-v01@openssh.com"}
    return {key_type}


def check_access(path, uid, desired):
    if os.geteuid() != uid:
        raise ValueError("The SSH task has a different effective UID than the account")
    directory = Path(path).parent
    home = directory.parent
    if not desired and not directory.exists():
        return
    if not os.access(home, os.X_OK):
        raise ValueError("The account cannot traverse its home directory")
    destination = directory if directory.exists() else home
    if not os.access(destination, os.W_OK | os.X_OK):
        raise ValueError("The account cannot modify its authorized keys directory")
    if Path(path).exists() and not os.access(path, os.R_OK):
        raise ValueError("The account cannot read its authorized keys")


def assume_key_owner(name, path, uid):
    if os.geteuid() != 0:
        raise ValueError("SSH key handling must start as root")
    identity = pwd.getpwnam(name)
    if uid == 0 or identity.pw_uid != uid or path != Path(identity.pw_dir) / ".ssh/authorized_keys":
        raise ValueError("The SSH key path no longer matches the account")
    os.initgroups(name, identity.pw_gid)
    os.setgid(identity.pw_gid)
    os.setuid(uid)


def file_stamp(info):
    if info is not None:
        return info.st_dev, info.st_ino, info.st_ctime_ns, info.st_mtime_ns, info.st_size
    return None


def reconcile_keys(path, desired, keys, revoked, check_mode):
    content, original = read_key_file(path)
    lines = content.splitlines(keepends=True)
    start, end = inspect_key_lines(lines, desired)
    if start is None:
        start = end = len(lines)
    legacy = {key_record(line)[0] for line in revoked}
    for offset, raw in enumerate(lines):
        record = key_record(raw.decode("utf-8", errors="surrogateescape"))
        if record and record[0] in legacy and not record[1]:
            lines[offset] = b""
    before = b"".join(lines[:start])
    block = b""
    if keys:
        if before and not before.endswith(b"\n"):
            before += b"\n"
        block = "\n".join([MANAGED_BEGIN, *keys, MANAGED_END, ""]).encode("utf-8")
    data = before + block + b"".join(lines[end:])
    mode = 0o600 if keys or original is None else stat.S_IMODE(original.st_mode)
    changed = data != content or (original is not None and mode != stat.S_IMODE(original.st_mode))
    if not changed or check_mode:
        return changed

    path.parent.mkdir(mode=0o700, exist_ok=True)
    temporary = None
    try:
        with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as target:
            temporary = Path(target.name)
            if original is not None:
                with suppress(PermissionError):
                    os.fchown(target.fileno(), -1, original.st_gid)
            os.fchmod(target.fileno(), mode)
            target.write(data)
        try:
            current = path.lstat()
        except FileNotFoundError:
            current = None
        if file_stamp(current) != file_stamp(original):
            raise ValueError("Authorized keys changed during reconciliation. Retry after reviewing the file.")
        os.replace(temporary, path)
    finally:
        if temporary is not None:
            temporary.unlink(missing_ok=True)
    return True


def handle_keys_as_owner(module, name, path, uid, desired):
    # Keep the Ansible runtime privileged so it can load its private payload
    # after the child has irreversibly switched to the file owner's UID.
    reader, writer = os.pipe()
    try:
        child = os.fork()
    except OSError:
        os.close(reader)
        os.close(writer)
        raise
    if not child:
        os.close(reader)
        try:
            try:
                assume_key_owner(name, path, uid)
                check_access(path, uid, desired)
                if module.params["write_keys"]:
                    changed = reconcile_keys(
                        path, desired, module.params["keys"], module.params["revoked"], module.check_mode,
                    )
                else:
                    check_manual_keys(path, desired)
                    changed = False
                result = {"changed": changed}
            except ValueError as error:
                result = {"error": str(error)}
            except (KeyError, OSError):
                result = {"error": "Cannot access the verified SSH key file as its owner"}
            os.write(writer, json.dumps(result).encode("utf-8"))
            os._exit(0)
        finally:
            os._exit(1)

    os.close(writer)
    try:
        with os.fdopen(reader) as source:
            response = source.read()
    finally:
        _, status = os.waitpid(child, 0)
    if status or not response:
        raise ValueError("The SSH key helper failed under the file owner's UID")
    result = json.loads(response)
    if "error" in result:
        raise ValueError(result["error"])
    return result["changed"]


def check_planned_ancestor(home, uid, gid):
    result = subprocess.run(
        ["/usr/bin/test", "-x", str(home.parent)], user=uid, group=gid, extra_groups=[],
        check=False, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5,
    )
    if result.returncode:
        raise ValueError("The future account cannot traverse its planned home parent")


def matches_pattern(value, pattern):
    expression = re.escape(pattern).replace(r"\*", ".*").replace(r"\?", ".")
    return re.fullmatch(expression, value) is not None


def matches_login_rule(values, patterns, user_rules=False):
    for pattern in patterns:
        name, _, source = pattern.partition("@") if user_rules else (pattern, "", "")
        if "," in name or name.startswith("!"):
            raise ValueError("Cannot verify a complex sshd access pattern")
        if any(matches_pattern(value, name) for value in values):
            if source:
                raise ValueError("Connection-dependent sshd user permissions require manual review")
            return True
    return False


def check_login_permissions(settings, name, planned_gid):
    groups = {name}
    if planned_gid is None and (settings.get("allowgroups") or settings.get("denygroups")):
        identity = pwd.getpwnam(name)
        for gid in os.getgrouplist(name, identity.pw_gid):
            with suppress(KeyError):
                groups.add(grp.getgrgid(gid).gr_name)
    for suffix, values in (("users", [name]), ("groups", groups)):
        denied = settings.get("deny" + suffix, [])
        allowed = settings.get("allow" + suffix, [])
        if matches_login_rule(values, denied, suffix == "users") or (
            allowed and not matches_login_rule(values, allowed, suffix == "users")
        ):
            raise ValueError(f"Effective sshd Allow/Deny{suffix.capitalize()} policy forbids login")


def authorized_key_paths(settings, home, name, uid):
    substitutions = {"%": "%", "h": str(home), "u": name, "U": str(uid)}
    for configured in settings.get("authorizedkeysfile", []):
        if configured == "none":
            continue
        expanded = re.sub(r"%(.?)", lambda match: substitutions[match[1]], configured)
        yield Path(os.path.normpath(home / expanded))


def check_other_key_files(paths, managed, home, desired, skeleton):
    for path in paths:
        if path == managed:
            continue
        if skeleton is not None and path.is_relative_to(home):
            path = Path(skeleton) / path.relative_to(home)
            check_manual_keys(path, desired, allow_managed_block=False)
        else:
            check_manual_keys(path, desired, inspect_managed_block=False)


def check_daemon(module, name, desired, home, uid, planned_gid, skeleton):
    configured_paths = inspect_sshd_config(Path("/etc/ssh/sshd_config"))
    rc, output, _error = module.run_command([
        "/usr/sbin/sshd", "-T", "-C", f"user={name},host=localhost,addr=127.0.0.1,laddr=127.0.0.1,lport=22",
    ])
    if rc:
        raise ValueError("Cannot verify effective sshd configuration")
    settings = {}
    revoked_file = None
    for line in output.splitlines():
        setting, _, value = line.partition(" ")
        if setting == "authorizedkeysfile":
            settings[setting] = resolve_key_path_tokens(value, configured_paths)
        elif setting == "revokedkeys" and value.lower() != "none":
            content, info = read_key_file(value)
            if info is None:
                raise ValueError("Cannot read the effective sshd RevokedKeys file")
            revoked_file = value, content
        elif value:
            settings.setdefault(setting, []).extend(value.split())
    managed_file = home / ".ssh/authorized_keys"
    paths = tuple(dict.fromkeys(authorized_key_paths(settings, home, name, uid)))
    if settings.get("pubkeyauthentication") != ["yes"] or managed_file not in paths:
        raise ValueError("Effective sshd settings do not allow the managed authorized_keys file")
    methods = settings.get("authenticationmethods", [])
    if "any" not in methods and not any("publickey" in chain.split(",") for chain in methods):
        raise ValueError("Effective sshd AuthenticationMethods excludes public-key authentication")
    for identity, options in desired.items():
        key_type, _ = identity
        is_ca = "cert-authority" in option_names(options)
        setting = "casignaturealgorithms" if is_ca else "pubkeyacceptedalgorithms"
        accepted = [part for field in settings.get(setting, []) for part in field.split(",")]
        if not signature_algorithms(key_type).intersection(accepted):
            raise ValueError(f"Effective sshd settings do not accept managed {key_type} keys")
        check_daemon_key_policy(identity, settings, revoked_file)
    check_login_permissions(settings, name, planned_gid)
    check_other_key_files(paths, managed_file, home, desired, skeleton)


def main():
    module = AnsibleModule(
        argument_spec=dict(
            name=dict(type="str", required=True),
            keys=dict(type="list", elements="str", required=True),
            path=dict(type="path"),
            skeleton=dict(type="path"),
            home=dict(type="path"),
            expected_uid=dict(type="int"),
            planned_gid=dict(type="int"),
            verify_access=dict(type="bool", default=False),
            write_keys=dict(type="bool", default=False),
            revoked=dict(type="list", elements="str", default=[]),
            daemon=dict(type="bool", default=False),
        ),
        supports_check_mode=True,
    )
    name = module.params["name"]
    try:
        keys = module.params["keys"]
        desired = desired_keys(keys)
        path = Path(module.params["path"]) if module.params["path"] else None
        home = Path(module.params["home"]) if module.params["home"] else None
        uid = module.params["expected_uid"]
        gid = module.params["planned_gid"]
        skeleton = module.params["skeleton"]
        if module.params["daemon"]:
            if Path("/usr/sbin/sshd").exists():
                check_daemon(module, name, desired, home, uid, gid, skeleton)
            else:
                module.warn("OpenSSH server is absent. Only the managed SSH key lines and files will be verified.")
        changed = False
        if module.params["verify_access"] or module.params["write_keys"]:
            changed = handle_keys_as_owner(module, name, path, uid, desired)
        elif path:
            check_manual_keys(path, desired)
        if skeleton:
            check_planned_ancestor(home, uid, gid)
            check_skeleton(skeleton, desired)
    except KeyError:
        module.fail_json(msg=f"Cannot resolve the effective SSH paths or groups for {name}.")
    except subprocess.TimeoutExpired:
        module.fail_json(msg=f"Checking the planned SSH path for {name} timed out.")
    except ValueError as exc:
        module.fail_json(msg=f"{exc} for {name}.")
    except OSError:
        module.fail_json(msg=f"Cannot verify the SSH configuration for {name}.")
    module.exit_json(changed=changed)


if __name__ == "__main__":
    main()
