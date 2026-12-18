# shellcheck shell=bash
# bin/bundle sources it.

# Copies the vendored Mermaid folder at `from` to `to`. It fails unless the
# copy holds mermaid.min.js as a non-empty regular file.
copy_mermaid() {
  local from="$1" to="$2"
  cp -R "$from" "$to"
  local script="$to/mermaid.min.js"
  [ -f "$script" ] && [ -s "$script" ] || { echo "bin/bundle: $from/mermaid.min.js is missing" >&2; return 1; }
}
