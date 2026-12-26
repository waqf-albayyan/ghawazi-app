#!/usr/bin/env bash
# A-2 (audit 2026-08-05) — a STRICTER, allow-listed accessibility ratchet for the money screens.
#
# WHY THIS EXISTS ALONGSIDE check-accessibility.sh
# ------------------------------------------------
# The repo-wide gate is deliberately coarse: it fails a file only when that file has >= 6 interactive
# controls and ZERO `.accessibility*` modifiers anywhere in it. Its own header says so. That proves
# "not entirely unlabeled" — which is what it was scoped to prove — and nothing more.
#
# The audit measured what that leaves behind on the screens where it matters most:
#
#     ManualEntryView.swift        11 controls,  1 accessibility modifier,  0 accessibilityValue
#     TransactionDetailView.swift  21 controls,  1 accessibility modifier,  0 accessibilityValue
#     BillSplitViews.swift         15 controls,  2 accessibility modifiers, 0 accessibilityValue
#
# Every one of those PASSES the repo-wide gate. These are the screens where a VoiceOver user types an
# amount, confirms a parsed transaction, or splits a bill — the places where an unannounced control is
# a money error, not a cosmetic gap. `accessibilityValue` at zero is the sharpest signal: it is the
# modifier that announces *a value*, and none of the money screens had one.
#
# WHAT THIS CHECKS
# ----------------
# For each allow-listed file: the count of `.accessibility*` modifiers must not fall below its recorded
# baseline, and files marked `needs_value=1` must keep at least one `accessibilityValue`. It is a
# RATCHET, like every other check-*.sh here: it locks in what has been fixed and forces any NEW control
# on these screens to arrive with annotation. Raise the baselines as coverage improves — never lower
# them to make the build pass.
#
# It is a heuristic, not an audit: it counts modifier occurrences, so it cannot prove each individual
# control is annotated. Use `--list` to see the raw numbers and audit by hand.
#
# Usage:
#   scripts/check-money-screen-accessibility.sh          # ratchet check (CI)
#   scripts/check-money-screen-accessibility.sh --list    # print current counts for every file
set -uo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

# Allow-list: file<TAB>min_accessibility_modifiers<TAB>needs_at_least_one_accessibilityValue
#
# The money-in/money-out surfaces named in the audit. A screen belongs here when a VoiceOver user can
# enter, confirm, or divide an AMOUNT on it.
ALLOWLIST=$(cat <<'EOF'
iOS App/Ghawazi/UI/Transactions/ManualEntryView.swift	3	1
iOS App/Ghawazi/UI/Transactions/TransactionDetailView.swift	1	0
iOS App/Ghawazi/UI/Sharing/BillSplitViews.swift	2	0
iOS App/Ghawazi/UI/Liabilities/PayoffPlannerView.swift	0	0
iOS App/Ghawazi/UI/Liabilities/InstallmentScheduleView.swift	0	0
iOS App/Ghawazi/UI/Liabilities/LiabilityListView.swift	2	0
EOF
)

CONTROL_RE='\b(Button|Toggle|TextField|SecureField|Picker|Stepper|Slider|Menu|NavigationLink|DatePicker|TextEditor|ColorPicker)[[:space:]]*[({]'

failures=0
listing="${1:-}"

[ "$listing" = "--list" ] && printf '%-58s %8s %6s %6s %8s\n' "FILE" "CONTROLS" "A11Y" "MIN" "VALUES"

while IFS=$'\t' read -r file min_acc needs_value; do
  [ -z "$file" ] && continue

  if [ ! -f "$file" ]; then
    # A renamed or deleted money screen must not silently drop out of the ratchet.
    echo "MISSING: $file is allow-listed but does not exist."
    echo "  If it was renamed, update the allow-list in this script — do not just delete the row,"
    echo "  or the screen leaves the stricter gate without anyone noticing."
    failures=$((failures + 1))
    continue
  fi

  # NOTE: `grep -c` already prints 0 on no-match and exits 1, so a `|| echo 0` fallback would emit a
  # SECOND zero and produce the two-line value "0\n0", which then fails `[ ... -lt ... ]` with
  # "integer expression expected". Let the non-zero exit pass through instead.
  ctrl=$(grep -coE "$CONTROL_RE" "$file" 2>/dev/null); ctrl=${ctrl:-0}
  acc=$(grep -coE '\.accessibility[A-Za-z]*\(' "$file" 2>/dev/null); acc=${acc:-0}
  values=$(grep -coE '\.accessibilityValue\(' "$file" 2>/dev/null); values=${values:-0}

  [ "$listing" = "--list" ] && printf '%-58s %8s %6s %6s %8s\n' "$(basename "$file")" "$ctrl" "$acc" "$min_acc" "$values"

  if [ "$acc" -lt "$min_acc" ]; then
    echo "REGRESSION: $file has $acc accessibility modifier(s), baseline is $min_acc."
    echo "  Annotation was REMOVED from a money screen. Restore it rather than lowering the baseline."
    failures=$((failures + 1))
  fi

  if [ "$needs_value" -eq 1 ] && [ "$values" -lt 1 ]; then
    echo "REGRESSION: $file has no .accessibilityValue."
    echo "  This screen announces an amount; \`accessibilityValue\` is the modifier that speaks a value."
    echo "  Route the spoken figure through Money.displayString(locale:showCode:) so the currency and"
    echo "  OMR's three baisa digits survive — never hand-format money into an accessibility string."
    failures=$((failures + 1))
  fi
done <<< "$ALLOWLIST"

if [ "$failures" -gt 0 ]; then
  echo
  echo "FAIL: $failures money-screen accessibility regression(s)."
  echo "These screens are where a VoiceOver user enters or confirms an amount. Localize any new label"
  echo "text via String(localized:) and add it to BOTH catalogs (scripts/check-localization.sh)."
  exit 1
fi

echo "Money-screen accessibility OK (${failures} regressions)."
exit 0
