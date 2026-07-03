#!/bin/bash
# install-all-reqs.sh — installs requirements_all.txt one package at a time,
# logging but not failing on packages that can't be built on armv7/cp314.
# Usage: bash install-all-reqs.sh <requirements_file> <constraints_file>
set -uo pipefail

REQ_FILE="${1:?need requirements file}"
CONSTRAINT_FILE="${2:?need constraints file}"
FAILURES_FILE="/tmp/failed-integration-reqs.txt"
SKIPPED_FILE="/tmp/skipped-integration-reqs.txt"

touch "$FAILURES_FILE" "$SKIPPED_FILE"

total=0
success=0
failed=0
skipped=0

while IFS= read -r line; do
    # Skip comments, blank lines, and pip directive lines (-r, -c, --hash, etc.)
    case "$line" in
        '#'*|'') continue ;;
        -*) echo "--- skipping directive line: $line ---"; continue ;;
    esac

    req="$line"
    total=$((total + 1))

    echo "--- [${total}] Installing: $req ---"
    if uv pip install \
        --constraint "$CONSTRAINT_FILE" \
        "$req" \
        2>&1; then
        success=$((success + 1))
    else
        # Check if it's already satisfied (installed by an earlier dep)
        pkg_name=$(echo "$req" | sed 's/[>=<!].*//')
        if uv pip show "$pkg_name" >/dev/null 2>&1; then
            echo "  (already installed as transitive dep — OK)"
            skipped=$((skipped + 1))
            echo "$req" >> "$SKIPPED_FILE"
        else
            echo "  FAILED to install: $req"
            failed=$((failed + 1))
            echo "$req" >> "$FAILURES_FILE"
        fi
    fi
done < "$REQ_FILE"

echo ""
echo "=== Integration requirements install summary ==="
echo "  Total:    $total"
echo "  Success:  $success"
echo "  Pre-sat:  $skipped"
echo "  Failed:   $failed"
echo ""
if [ -s "$FAILURES_FILE" ]; then
    echo "Failed packages (saved to $FAILURES_FILE):"
    cat "$FAILURES_FILE"
fi
