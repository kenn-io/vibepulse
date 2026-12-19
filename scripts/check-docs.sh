#!/usr/bin/env bash
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
base=$(git rev-parse --verify --end-of-options "${1-HEAD}^{commit}")

# Keep git's exit status and preserve whitespace in filenames on macOS Bash.
paths=$(mktemp)
trap 'rm -f "$paths"' EXIT
git diff --name-only --diff-filter=ACMRT -z "$base" -- '*.md' > "$paths"
docs=()
while IFS= read -r -d '' file; do
  docs+=("$file")
done < "$paths"

# Without explicit paths kennlint checks every tracked document.
if ((${#docs[@]})); then
  if ! go run go.kenn.io/kit/cmd/kennlint@v0.71.0 frontmatter -changed "$base" -- "${docs[@]}"; then
    echo "Check the reported files against Kit's profile in AGENTS.md. Add missing headers or update generated.at for substantive edits." >&2
    exit 1
  fi
fi
