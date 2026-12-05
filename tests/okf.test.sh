#!/usr/bin/env bash
# harness/okf.py is the one reader and writer of panel frontmatter (OKF v0.3). Its cases live
# in okf_cases.py; this file runs them and reports each in the suite's format.
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

out="$(python3 "$(dirname "${BASH_SOURCE[0]}")/okf_cases.py" 2>&1)"
while IFS= read -r line; do
  case "$line" in
    *" ... ok") ok "${line% ... ok}" ;;
    *" ... FAIL"|*" ... ERROR") fail "${line% ... *}" ;;
  esac
done <<< "$out"
ran="$(printf '%s\n' "$out" | sed -n 's/^Ran \([0-9]*\) test.*/\1/p')"
[ -n "$ran" ] && [ "$ran" = "$((TESTS_PASSED + TESTS_FAILED))" ] \
  || fail "every case is counted (ran ${ran:-?}, counted $((TESTS_PASSED + TESTS_FAILED)))" "$(printf '%s' "$out" | tail -5)"
[ "$TESTS_FAILED" = 0 ] || printf '%s\n' "$out" | grep -A12 -E '^(FAIL|ERROR):' | head -60
summary
