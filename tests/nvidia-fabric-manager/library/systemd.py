#!/usr/bin/python3
"""Fake systemd module for the offline harness.

The unit exists only once a Fabric Manager package is "installed" in
$FAKE_STATE/dpkg.json; like the real module, a missing unit fails, in check
mode too. The service state is kept in service.json; check mode reports a
change without saving it. Calls are logged to calls.log.
"""
import json
import os

from ansible.module_utils.basic import AnsibleModule


def load(path, default):
    if not os.path.exists(path):
        return default
    with open(path) as f:
        return json.load(f)


def main():
    module = AnsibleModule(
        argument_spec=dict(
            name=dict(type="str", required=True),
            state=dict(type="str"),
            enabled=dict(type="bool"),
            daemon_reload=dict(type="bool", default=False),
        ),
        supports_check_mode=True,
    )
    state = os.environ["FAKE_STATE"]
    params = module.params
    with open(os.path.join(state, "calls.log"), "a") as log:
        log.write("systemd %s %s check=%s\n" % (params["name"], params["state"], module.check_mode))

    installed = load(os.path.join(state, "dpkg.json"), {})
    if not any(p.startswith("nvidia-fabricmanager") for p in installed):
        module.fail_json(msg="Could not find the requested service %s: host" % params["name"])

    path = os.path.join(state, "service.json")
    service = load(path, {"active": False, "enabled": False})
    after = dict(service)
    if params["state"] == "started":
        after["active"] = True
    elif params["state"] == "restarted":
        after["active"] = True
        after["restarts"] = service.get("restarts", 0) + 1
    if params["enabled"] is not None:
        after["enabled"] = params["enabled"]
    changed = after != service
    if changed and not module.check_mode:
        with open(path, "w") as f:
            json.dump(after, f)
    module.exit_json(changed=changed, name=params["name"], status=after)


if __name__ == "__main__":
    main()
