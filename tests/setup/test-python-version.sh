#!/usr/bin/env bash
# Exercise the controller Python check without installing packages or creating a venv.
set -e
root="$(cd "$(dirname "$0")/../.." && pwd)"

run_setup() (
    set +e
    local minor="$1"
    id() { echo 1000; }
    sudo() { :; }
    virtualenv() { echo "virtualenv $*"; exit 0; }

    # Run the actual Python probe with a controlled version on either side of the cutoff.
    controller_python() {
        python3 -c "import sys; sys.version_info = (3, $minor, 0); $2"
    }
    PYTHON_BIN=controller_python
    source "$root/scripts/setup.sh"
)

if output=$(run_setup 9 2>&1); then
    echo "Python 3.9 reached virtualenv" >&2
    exit 1
fi
[[ "$output" == *"Python 3.10"* && "$output" == *"PYTHON_BIN"* ]]

output=$(run_setup 10 2>&1)
[[ "$output" == *"--python=controller_python"* ]]
