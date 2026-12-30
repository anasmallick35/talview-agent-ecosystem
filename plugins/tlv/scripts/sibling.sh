#!/usr/bin/env bash
# Print the scripts directory of another plugin in this marketplace.
#
#   "$(sibling.sh talview-learn)"/lesson.sh queue list
#
# A checkout keeps plugins side by side (plugins/<name>/scripts). The install cache adds a
# version directory (<name>/<version>/scripts), so a path that works in one does not exist
# in the other. Several installed versions: the highest wins.

set -uo pipefail
: "${CLAUDE_PLUGIN_ROOT:=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
plugin="${1:?plugin name}"

d="$(dirname "$CLAUDE_PLUGIN_ROOT")/$plugin/scripts"
[ -d "$d" ] || d="$(ls -d "$(dirname "$(dirname "$CLAUDE_PLUGIN_ROOT")")/$plugin"/*/scripts 2>/dev/null | sort -V | tail -1)"
[ -n "$d" ] || { echo "$plugin is not installed: claude plugin install $plugin@talview" >&2; exit 1; }
printf '%s\n' "$d"
