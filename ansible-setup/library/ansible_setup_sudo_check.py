#!/usr/bin/python
"""Use sudo's parser to compare managed grants against the local policy."""

import grp
import json
import os
import pwd
import re
import shlex
import socket
import tempfile
from pathlib import Path

from ansible.module_utils.basic import AnsibleModule


INCLUDE = re.compile(r"^[ \t]*[#@](include|includedir)\b(.*)$")
MANAGED_RULE = re.compile(r"^(\S+) ALL=\(ALL\) (PASSWD|NOPASSWD): ALL$")
POLICY_DIRECTORY = Path("/etc/sudoers.d")
AUTH_DEFAULTS = {"authenticate", "exempt_group"}


def build_snapshot(directory, excluded):
    root = Path(directory)
    count = 0
    has_managed_include = False

    def snapshot(source, active):
        nonlocal count, has_managed_include
        canonical = source.resolve(strict=True)
        if source in excluded or canonical in excluded:
            return None
        if canonical in active or len(active) >= 128:
            raise ValueError("Recursive sudoers include")
        count += 1
        entry = root / f"policy-{count}"
        result = []
        for line in source.read_text().splitlines(keepends=True):
            directive = INCLUDE.match(line)
            if not directive:
                result.append(line)
                continue
            kind, raw_path = directive.groups()
            fields = shlex.split(raw_path, comments=True)
            if len(fields) != 1 or "%" in fields[0]:
                raise ValueError("Unsupported sudoers include path")
            path = source.parent / fields[0]
            if kind == "includedir":
                if path.resolve(strict=True) == POLICY_DIRECTORY.resolve(strict=True):
                    has_managed_include = True
                sources = sorted(
                    (item for item in path.iterdir()
                     if "." not in item.name and not item.name.endswith("~") and item.is_file()),
                    key=lambda item: os.fsencode(item.name),
                )
            else:
                sources = [path]
            for included in sources:
                saved = snapshot(included, active | {canonical})
                if saved is not None:
                    result.append(f'@include "{saved}"\n')
        entry.write_text("".join(result))
        entry.chmod(0o440)
        return entry

    entry = snapshot(Path("/etc/sudoers"), set())
    if not has_managed_include:
        raise ValueError("The sudoers file needs an /etc/sudoers.d includedir")
    return entry


def parsed_rules(module, entry, defaults_scope=None):
    flags = ["-d", defaults_scope, "-s", "privileges,aliases"] if defaults_scope else []
    rc, output, _error = module.run_command(
        ["/usr/bin/cvtsudoers", "-e", "-f", "json", *flags, str(entry)],
    )
    if rc:
        raise ValueError("The external sudo policy could not be evaluated safely.")
    if defaults_scope and not output.strip():
        return {}
    return json.loads(output)


def authentication_defaults(module, entry, policy):
    def options(spec):
        return {key: value for item in spec.get("Options", []) for key, value in item.items()
                if key in AUTH_DEFAULTS}

    if not any(options(spec) for spec in policy.get("Defaults", [])):
        return []
    selected = []
    # cvtsudoers JSON represents user and runas bindings with the same keys.
    for scope in ("global", "user", "host", "runas", "command"):
        for spec in parsed_rules(module, entry, scope).get("Defaults", []):
            values = options(spec)
            if values:
                selected.append((scope, spec.get("Binding", []), values))
    return selected


def could_match(selectors, match):
    states = {False}
    for selector in selectors:
        matched = match({key: value for key, value in selector.items() if key != "negated"})
        if matched is not False:
            selected = not selector.get("negated", False)
            states = {selected} if matched else states | {selected}
    return True in states


def user_matcher(grant, legacy_members):
    name = grant["name"]
    gids = {grant["gid"]}
    names = {name}
    try:
        user = pwd.getpwnam(name)
    except KeyError:
        user = None
    if user is not None:
        gids.update(os.getgrouplist(name, user.pw_gid))
        if name in legacy_members:
            sudo_gid = grp.getgrnam("sudo").gr_gid
            if sudo_gid != user.pw_gid:
                gids.discard(sudo_gid)
    for gid in gids:
        try:
            names.add(grp.getgrgid(gid).gr_name)
        except KeyError:
            pass

    def matches(selector):
        if "username" in selector:
            return selector["username"] in ("ALL", name)
        if "userid" in selector:
            return selector["userid"] == grant["uid"]
        if "usergroup" in selector:
            return selector["usergroup"] in names
        if "usergid" in selector:
            return selector["usergid"] in gids
        return None  # External group plugins, netgroups and unexpanded aliases.

    return matches


def host_matcher(host):
    def matches(selector):
        pattern = selector.get("hostname", "").casefold()
        if pattern == "all" or pattern == host or pattern == host.split(".", 1)[0]:
            return True
        if re.fullmatch(r"[a-z0-9.-]+", pattern):
            return False
        return None  # Network, netgroup and wildcard matching depend on runtime state.

    return matches


def protects_bootstrap(parameters):
    name = parameters["bootstrap_user"]
    desired = next((grant["sudo"] for grant in parameters["grants"] if grant["name"] == name), "none")
    if name == "root" or desired == "passwordless":
        return True
    if name in parameters["legacy_members"] or name in parameters["legacy_files_present"]:
        return False
    path = Path(parameters["managed_file"])
    if not path.exists():
        return True
    rules = [MANAGED_RULE.fullmatch(line) for line in path.read_text().splitlines()[1:] if line.strip()]
    if None in rules:
        raise ValueError("Unrecognized managed sudo rule")
    return not any(rule[1] == name and (rule[2] == "NOPASSWD" or desired == "none") for rule in rules)


def authentication_limits(defaults, matches_user, matches_host):
    exempt = False
    no_auth_default = False
    for scope, binding, options in defaults:
        if scope == "user" and not could_match(binding, matches_user):
            continue
        if scope == "host" and not could_match(binding, matches_host):
            continue
        # A managed rule permits ALL run-as users and commands. Scoped rules
        # can therefore affect part of the grant even when other scopes differ.
        if scope in ("runas", "command") and not could_match(binding, lambda _: None):
            continue
        group = options.get("exempt_group")
        exempt |= bool(group and matches_user({"usergroup": group}))
        no_auth_default |= options.get("authenticate") is False
    return exempt, no_auth_default


def same_grant(spec, passwordless, no_auth_default):
    options = {key: value for entry in spec.get("Options", []) for key, value in entry.items()}
    return (
        spec.get("runasusers", []) == [{"username": "ALL"}]
        and not spec.get("runasgroups")
        and spec.get("Commands") == [{"command": "ALL"}]
        and options.keys() <= {"authenticate", "setenv"}
        and ("authenticate" in options or not no_auth_default)
        and options.get("authenticate", True) is not passwordless
        and options.get("setenv", True) is True
    )


def main():
    module = AnsibleModule(
        argument_spec=dict(
            grants=dict(type="list", elements="dict", required=True),
            managed_file=dict(type="str", required=True),
            legacy_files=dict(type="list", elements="str", default=[]),
            legacy_files_present=dict(type="list", elements="str", default=[]),
            legacy_members=dict(type="list", elements="str", default=[]),
            bootstrap_user=dict(type="str", required=True),
            manage_sudo=dict(type="bool", required=True),
            target_hostname=dict(type="str", default=""),
        ),
        supports_check_mode=True,
    )
    excluded = {Path(module.params["managed_file"])}
    excluded.update(POLICY_DIRECTORY / name for name in module.params["legacy_files"])
    excluded.update(path.resolve() for path in tuple(excluded))
    hosts = {socket.gethostname().casefold(), socket.getfqdn().casefold(),
             module.params["target_hostname"].casefold()} - {""}
    try:
        if not protects_bootstrap(module.params):
            module.fail_json(msg="This run would remove bootstrap sudo access. Rerun as root or a separate administrator.")
        if not module.params["manage_sudo"]:
            module.exit_json(changed=False)
        nsswitch = Path("/etc/nsswitch.conf").read_text()
        source = re.search(r"(?m)^\s*sudoers:[ \t]*([^#\n]*)", nsswitch)
        if source and source[1].split() != ["files"]:
            raise ValueError("External sudoers backends require manual review before applying managed grants.")
        with tempfile.TemporaryDirectory(dir=module.tmpdir) as directory:
            entry = build_snapshot(directory, excluded)
            if not module.params["grants"]:
                module.exit_json(changed=False)
            policy = parsed_rules(module, entry)
            defaults = authentication_defaults(module, entry, policy)
            rules = policy.get("User_Specs", [])
            for grant in module.params["grants"]:
                name = grant["name"]
                passwordless = grant["sudo"] == "passwordless"
                matches_user = user_matcher(grant, module.params["legacy_members"])
                for host in sorted(hosts):
                    matches_host = host_matcher(host)
                    exempt, no_auth_default = authentication_limits(defaults, matches_user, matches_host)
                    if exempt and not passwordless:
                        module.fail_json(msg=f"Conflicting sudo exempt_group for {name}. Review authentication Defaults.")
                    for rule in rules:
                        if not could_match(rule.get("User_List", []), matches_user):
                            continue
                        if not could_match(rule.get("Host_List", []), matches_host):
                            continue
                        if any(not same_grant(spec, passwordless, no_auth_default)
                               for spec in rule.get("Cmnd_Specs", [])):
                            module.fail_json(msg=f"Conflicting manual sudo rule for {name}. Review it before applying this policy.")
    except ValueError as exc:
        module.fail_json(msg=f"Cannot verify the local sudo policy: {exc}.")
    except OSError:
        module.fail_json(msg="Cannot verify the local sudo policy. Review its included files and backend.")
    module.exit_json(changed=False)


if __name__ == "__main__":
    main()
