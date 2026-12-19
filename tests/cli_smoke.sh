#!/usr/bin/env bash
set -euo pipefail

cli=${1:-./src/thm}
if [[ ! -x "$cli" && -x "$cli.exe" ]]; then
  cli="$cli.exe"
fi
tmpdir=$(mktemp -d)
tmp="$tmpdir/main.thm"
trap 'rm -rf "$tmpdir"' EXIT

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

printf 'value = 42\n' > "$tmpdir/pure_module.thm"
printf 'import pure_module\nwrite(pure_module.value)\n' > "$tmp"
[[ $("$cli" "$tmp") == "42" ]] || {
  echo "pure Thm imports should work without --allow-native" >&2
  exit 1
}

mkdir -p "$tmpdir/lib"
printf 'value = 43\n' > "$tmpdir/lib/local_lib_module.thm"
printf 'import local_lib_module\nwrite(local_lib_module.value)\n' > "$tmp"
[[ $("$cli" "$tmp") == "43" ]] || {
  echo "script-local lib imports should work without --allow-native" >&2
  exit 1
}

mkdir -p "$tmpdir/home/.thm/lib"
printf 'value = 44\n' > "$tmpdir/home/.thm/lib/home_lib_module.thm"
printf 'import home_lib_module\nwrite(home_lib_module.value)\n' > "$tmp"
[[ $(HOME="$tmpdir/home" "$cli" "$tmp") == "44" ]] || {
  echo "~/.thm/lib imports should work without --allow-native" >&2
  exit 1
}

if command -v cc >/dev/null 2>&1; then
  printf 'const char *thm_init(void) { return "value = 42\\n"; }\n' \
    > "$tmpdir/native_module.c"
  cc -shared -fPIC -o "$tmpdir/native_module.so" "$tmpdir/native_module.c"
  printf 'import native_module\nwrite(native_module.value)\n' > "$tmp"
  if error=$("$cli" "$tmp" 2>&1); then
    echo "native imports unexpectedly succeeded without --allow-native" >&2
    exit 1
  fi
  [[ "$error" == *"requires --allow-native"* ]] || {
    echo "native import error did not explain --allow-native: $error" >&2
    exit 1
  }
  [[ $("$cli" --allow-native "$tmp") == "42" ]] || {
    echo "native import failed with --allow-native" >&2
    exit 1
  }
fi
