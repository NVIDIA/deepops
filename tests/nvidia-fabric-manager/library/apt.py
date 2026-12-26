#!/usr/bin/python3
"""Fake apt module for the offline harness; no package is touched.

$FAKE_STATE/dpkg.json holds the installed packages ({name: version}) and
repo.json the versions the repositories offer ({name: [version, ...]}). It
follows the apt behaviour the role relies on: a bare name keeps an installed
package or installs the newest candidate, "name=version" needs a candidate
or an installed package that matches the version exactly (apt also takes a
glob such as "610.57.04*"), and a downgrade fails without allow_downgrade. Check mode reports the change
without saving it. Calls are logged to calls.log.
"""
import fnmatch
import json
import os
import re

from ansible.module_utils.basic import AnsibleModule


def vkey(version):
    return [int(p) if p.isdigit() else p for p in re.split(r"(\d+)", version)]


def load(state, name, default):
    path = os.path.join(state, name)
    if not os.path.exists(path):
        return default
    with open(path) as f:
        return json.load(f)


def main():
    module = AnsibleModule(
        argument_spec=dict(
            name=dict(type="list", elements="str", default=[]),
            state=dict(type="str", default="present"),
            update_cache=dict(type="bool", default=False),
            cache_valid_time=dict(type="int", default=0),
            allow_downgrade=dict(type="bool", default=False),
        ),
        supports_check_mode=True,
    )
    state = os.environ["FAKE_STATE"]
    names = module.params["name"]
    with open(os.path.join(state, "calls.log"), "a") as log:
        log.write("apt %s check=%s\n" % (" ".join(names) or "update_cache", module.check_mode))

    installed = load(state, "dpkg.json", {})
    repo = load(state, "repo.json", {})
    after = dict(installed)
    changes = []
    for spec in names:
        pkg, _, want = spec.partition("=")
        current = installed.get(pkg)
        if want and current and fnmatch.fnmatchcase(current, want):
            continue  # apt knows the installed version even if no repository has it
        offered = sorted(repo.get(pkg, []), key=vkey, reverse=True)
        if want:
            matches = [v for v in offered if fnmatch.fnmatchcase(v, want)]
        elif pkg in installed:
            continue
        else:
            matches = offered
        if not matches:
            module.fail_json(msg="E: Version '%s' for '%s' was not found" % (want, pkg) if want
                             else "E: Unable to locate package %s" % pkg)
        target = matches[0]
        if current == target:
            continue
        if current and vkey(target) < vkey(current) and not module.params["allow_downgrade"]:
            module.fail_json(msg="E: Packages were downgraded and -y was used without --allow-downgrades.")
        after[pkg] = target
        changes.append("%s=%s" % (pkg, target))

    if changes and not module.check_mode:
        with open(os.path.join(state, "dpkg.json"), "w") as f:
            json.dump(after, f)
    module.exit_json(changed=bool(changes), changes=changes)


if __name__ == "__main__":
    main()
