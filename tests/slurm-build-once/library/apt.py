#!/usr/bin/python
# WANT_JSON
# Stand-in for the apt module in tests/slurm-build-once, found first through
# the library path in the tests' ansible.cfg. Every installed package is a
# file named after it in $TEST_PACKAGES. state=absent removes that file and
# appends "removed <name>" to $TEST_PACKAGES.log; other states change nothing.
import json
import os
import sys

with open(sys.argv[1]) as f:
    args = json.load(f)
names = args.get("name") or []
if not isinstance(names, list):
    names = [names]
packages = os.environ["TEST_PACKAGES"]
changed = False
if args.get("state", "present") == "absent":
    for name in names:
        path = os.path.join(packages, name)
        if os.path.exists(path):
            os.remove(path)
            with open(packages + ".log", "a") as log:
                log.write("removed %s\n" % name)
            changed = True
print(json.dumps({"changed": changed}))
