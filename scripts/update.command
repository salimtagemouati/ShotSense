#!/bin/zsh
set -eu
script_dir=${0:A:h}
exec /opt/homebrew/opt/python@3.13/bin/python3.13 "$script_dir/update.py" "$@"
