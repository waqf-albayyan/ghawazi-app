#!/usr/bin/env bash
# Fails when a SwiftUI view in the shipping source set has a meaningful number of interactive
# controls but carries ZERO .accessibility* modifiers -- i.e. VoiceOver has nothing but raw
# control types to go on anywhere in that file.
#
# Why this exists: a 2026-07-28 sweep found 25 views across `iOS App/Ghawazi` and `comp/` with
# >=6 interactive controls (Button, Toggle, TextField, Picker, Menu, ...) and not a single
# `.accessibility*` call -- from the 65-control Settings root (`SettingsHubView.swift`) down to
# single-screen setup forms. Several are money-in/money-out flows (manual entry, salary setup,
# bill splitting, liabilities) where an unlabeled icon button or an un-announced amount is a real
# usability failure for a VoiceOver user, not a cosmetic gap. This is the ratchet that keeps the
# fix in place.
#
# It is a RATCHET, mirroring check-localization.sh / check-warning-text.sh / check-semantic-
# palette.sh: BASELINE records the count of known-violating files. CI fails if the count goes up.
# This pass took it to 0 -- any view that grows to 6+ interactive controls must pick up at least
# one real `.accessibility*` modifier before it ships. A file that is fixed for good should never
# cause BASELINE to rise again; if the count is ever legitimately reduced below 0 that's not
# possible, but a file dropping out of the violating set for good is simply expected going forward.
#
# Heuristic, not a full audit: this counts *instantiations* of interactive control types
# (`Button(`/`Button {`, `Toggle(`, `TextField(`, `Menu(`, `NavigationLink(`, ...) as a proxy for
# "controls a screen-reader user must navigate", and treats a file with zero `.accessibility*(`
# calls anywhere in it as "nothing labeled at all". It does NOT verify that every individual
# control has a label (a file with one labeled icon button and five unlabeled ones passes), and it
# does not walk into extracted subviews in other files. Use --list to see every in-scope file's
# raw counts and audit by hand.
#
# Usage:
#   scripts/check-accessibility.sh          # ratchet check (CI)
#   scripts/check-accessibility.sh --list   # print every in-scope file's control/accessibility counts
set -uo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

# Shipping SwiftUI: the app tree plus comp/, which project.yml compiles into the app target by
# path glob -- same carve-out as check-localization.sh's SOURCES=("iOS App/Ghawazi" "comp").
SOURCES=("iOS App/Ghawazi" "comp")
# Not shipping UI: the test targets, and the seed/preview harness (never rendered to a real user).
EXCLUDE_PATH_RE='/GhawaziTests/|Resources/SampleData\.swift'

# Interactive SwiftUI control initializers/trailing-closure openers. `[[:space:]]*[({]` matches
# both `Button("x") {` / `Button(action:` (paren form) and `Button { ... }` (trailing-closure-only
# form), which is how ToolsHubView.swift's `Button { ... } label: { ... }` calls are written.
CONTROL_RE='\b(Button|Toggle|TextField|SecureField|Picker|Stepper|Slider|Menu|NavigationLink|DatePicker|TextEditor|ColorPicker)[[:space:]]*[({]'
MIN_CONTROLS=6

# Known-violating file count. DO NOT RAISE -- it is 0, and a new 6+-control, zero-accessibility
# view must fail the build.
BASELINE=0

counts=$(mktemp); violators=$(mktemp)
trap 'rm -f "$counts" "$violators"' EXIT

for dir in "${SOURCES[@]}"; do
  [ -d "$dir" ] || continue
  find "$dir" -name '*.swift' | grep -vE "$EXCLUDE_PATH_RE" | while read -r f; do
    ctrl=$(grep -oE "$CONTROL_RE" "$f" 2>/dev/null | wc -l | tr -d ' ')
    acc=$(grep -oE '\.accessibility[A-Za-z]*\(' "$f" 2>/dev/null | wc -l | tr -d ' ')
    printf '%s\t%s\t%s\n' "$f" "$ctrl" "$acc"
  done
done | sort > "$counts"

if [ "${1:-}" = "--list" ]; then
  printf '%-70s %8s %8s\n' "FILE" "CONTROLS" "A11Y"
  while IFS=$'\t' read -r f ctrl acc; do
    [ -z "$f" ] && continue
    printf '%-70s %8s %8s\n' "$f" "$ctrl" "$acc"
  done < "$counts"
  echo
fi

violations=0
while IFS=$'\t' read -r f ctrl acc; do
  [ -z "$f" ] && continue
  if [ "$ctrl" -ge "$MIN_CONTROLS" ] && [ "$acc" -eq 0 ]; then
    violations=$((violations + 1))
    echo "$f  ($ctrl interactive controls, 0 accessibility modifiers)" >> "$violators"
  fi
done < "$counts"

if [ "$violations" -gt 0 ]; then
  echo "Unlabeled views (>= $MIN_CONTROLS interactive controls, 0 .accessibility* modifiers):"
  sort "$violators"
fi

echo "Unlabeled views: $violations (baseline $BASELINE)"
if [ "$violations" -gt "$BASELINE" ]; then
  echo "FAIL: $((violations - BASELINE)) NEW unlabeled view(s) since the baseline."
  echo "Add at least one real .accessibilityLabel/.accessibilityValue/.accessibilityHint/"
  echo ".accessibilityElement to the view (icon-only buttons and hand-assembled money amounts are"
  echo "the usual offenders -- route amounts through Money.displayString(locale:showCode:) rather"
  echo "than hand-formatting). Localize any new label text via String(localized:) and add it to"
  echo "BOTH Localizable.strings catalogs (scripts/check-localization.sh enforces parity)."
  exit 1
fi
if [ "$violations" -lt "$BASELINE" ]; then
  echo "Baseline is stale: $violations < $BASELINE. Lower BASELINE in this script to $violations to lock the gain in."
fi
exit 0
