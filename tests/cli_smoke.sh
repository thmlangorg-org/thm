#!/usr/bin/env bash
set -euo pipefail

cli=${1:-./src/thm}
if [[ ! -x "$cli" && -x "$cli.exe" ]]; then
  cli="$cli.exe"
fi
tmp=$(mktemp --suffix=.thm)
trap 'rm -f "$tmp"' EXIT

"$cli" --help >/dev/null
[[ $("$cli" --version) == "Thm version 0.1.0" ]]
if "$cli" --unknown >/dev/null 2>&1; then
  echo "unknown option unexpectedly succeeded" >&2
  exit 1
fi
if "$cli" >/dev/null 2>&1; then
  echo "missing source unexpectedly succeeded" >&2
  exit 1
fi

printf 'import sys\nwrite(sys.argv[0])\nwrite("|")\nwrite(sys.argv[1])\nwrite("|")\nwrite(sys.argv[2])\nwrite("|")\nwrite(sys.argv[3])\nwrite("|")\nwrite(sys.argv[4])\n' > "$tmp"
actual=$("$cli" "$tmp" hello 123 -- -dash --version)
expected=$(printf '%s\n|\nhello\n|\n123\n|\n-dash\n|\n--version' "$tmp")
[[ "$actual" == "$expected" ]] || {
  echo "unexpected sys.argv output: $actual" >&2
  exit 1
}
