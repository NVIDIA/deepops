#!/usr/bin/env python3
"""Write a runnable copy of one shell task from an Ansible task file.

The copy is what Ansible would run on the host: the task's environment:
exported, a cd into args.chdir, and the shell body run with -c by
args.executable (/bin/sh when unset). Jinja in the body, the environment and
chdir is rendered with the variables given as JSON, so the same harness can
run older versions of the task that interpolated variables into the shell.

Usage:
  extract.py script TASKS_FILE TASK_NAME VARS_JSON   # print the runnable copy
  extract.py body TASKS_FILE TASK_NAME               # print the raw shell body
  extract.py env-keys TASKS_FILE TASK_NAME           # print environment: keys
  extract.py task TASKS_FILE TASK_NAME               # print the task as a YAML list
  extract.py names TASKS_FILE                        # print the task names in order
"""
import json
import shlex
import sys

import jinja2
import yaml


def load_tasks(tasks_file):
    with open(tasks_file, encoding="utf-8") as f:
        tasks = yaml.safe_load(f) or []
    return [t for t in tasks if isinstance(t, dict)]


def find_task(tasks_file, name):
    matches = [t for t in load_tasks(tasks_file) if t.get("name") == name]
    if len(matches) != 1:
        sys.exit(f"{tasks_file}: expected one task named {name!r}, found {len(matches)}")
    return matches[0]


def shell_body(task):
    body = task.get("shell", task.get("ansible.builtin.shell"))
    if not isinstance(body, str):
        sys.exit(f"task {task.get('name')!r} has no shell body")
    return body


def runnable(task, variables):
    env = jinja2.Environment(undefined=jinja2.StrictUndefined, keep_trailing_newline=True)
    env.filters["quote"] = shlex.quote

    def render(value):
        return env.from_string(str(value)).render(**variables)

    args = task.get("args") or {}
    lines = []
    for key, value in (task.get("environment") or {}).items():
        lines.append(f"export {key}={shlex.quote(render(value))}")
    if "chdir" in args:
        lines.append(f"cd {shlex.quote(render(args['chdir']))} || exit 97")
    executable = args.get("executable", "/bin/sh")
    lines.append(f"exec {shlex.quote(executable)} -c {shlex.quote(render(shell_body(task)))}")
    return "\n".join(lines) + "\n"


def main(argv):
    if len(argv) == 2 and argv[0] == "names":
        sys.stdout.write("".join(f"{t.get('name', '')}\n" for t in load_tasks(argv[1])))
        return
    if len(argv) < 3:
        sys.exit(__doc__)
    mode, tasks_file, name = argv[0], argv[1], argv[2]
    task = find_task(tasks_file, name)
    if mode == "script" and len(argv) == 4:
        sys.stdout.write(runnable(task, json.loads(argv[3])))
    elif mode == "body":
        sys.stdout.write(shell_body(task))
    elif mode == "env-keys":
        sys.stdout.write("".join(f"{k}\n" for k in (task.get("environment") or {})))
    elif mode == "task":
        sys.stdout.write(yaml.safe_dump([task], sort_keys=False))
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main(sys.argv[1:])
