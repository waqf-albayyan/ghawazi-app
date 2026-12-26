#!/usr/bin/env bash
# Guards the 2026-07-20 warning-text contrast pass against regressing: `ThemeTokens.semanticWarning`
# (`UIColor.systemOrange`) measures only ~2.20:1 as TEXT against light-mode backgrounds — well under
# WCAG AA's 4.5:1 — but was rendered as `.foregroundStyle`/label TEXT (labels, captions, amounts, badge
# text) at 60+ call sites across ~30 files (ConfidenceBadge, ZakatView, PaywallView, onboarding,
# transaction/import flows, ...), the same failure class as the Android low-confidence banner
# (TransactionDetailScreen.kt). That pass migrated every genuine TEXT render to the new, accessible
# `ThemeTokens.warningText` token (or to `textPrimary` where the surrounding pattern already paired a
# tinted icon with neutral text — the Android banner's own fix). What is left below is deliberately NOT
# text — icon tints, swipe-action button backgrounds, and badge fill/wash colors, documented file-by-file
# with a reason. `ThemeContrastTests.swift` no longer walks `semanticWarning` as text at all (see its file
# header); this script is the production-code-side ratchet, mirroring `check-semantic-palette.sh`.
#
# It is a RATCHET, mirroring check-semantic-palette.sh / check-localization.sh: ALLOWLIST (below) pins
# the known-remaining `semanticWarning` reference count per file. CI fails if:
#   (a) the grand total exceeds BASELINE (a new fixed-orange call site appeared somewhere), or
#   (b) any individual file's count exceeds its allowlisted count (a migrated TEXT site reverted, or a
#       new non-icon/non-wash use crept into an already-allowlisted file).
# A file whose count is genuinely reduced (e.g. an icon site is later removed) should have its allowlist
# entry lowered to lock the gain in — never raise a number to make this pass.
#
# Deliberately POSIX-ish / no bash associative arrays: the local dev shell and (historically) macOS CI
# runners default to bash 3.2, which lacks `declare -A`. The allowlist below is a plain newline table
# instead, parsed with grep/awk.
#
# Usage:
#   scripts/check-warning-text.sh          # ratchet check (CI)
#   scripts/check-warning-text.sh --list   # print every counted reference with file:line
set -uo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

ROOT="iOS App/Ghawazi"

# Excluded entirely — not consuming call sites, so they don't belong in either the ratchet or the
# allowlist below:
#   UI/Theme/ThemeTokens.swift   the `static let semanticWarning` DEFINITION itself, its doc comment
#                                 (explaining the token split with `warningText`), and the internal
#                                 token-swatch preview that renders the fixed color on purpose (a
#                                 design-token reference view, not a real screen).
# `iOS App/GhawaziTests/**` is naturally out of scope — ROOT only walks the app target, not the test
# target (ThemeContrastTests.swift's own doc comments/`appForegrounds` mention `semanticWarning` in
# prose/grep-instructions, not a production render).
EXCLUDE_REGEX='^(UI/Theme/ThemeTokens\.swift):'

# path<TAB>expected-count — every remaining `semanticWarning` reference, grouped by why it was
# deliberately left on the fixed (non-text-safe) orange instead of migrated to `warningText`.
#
# Icon-only tint (`Image(systemName:).foregroundStyle(...)`) where the accompanying text already renders
# in `textPrimary`/`textSecondary` — the banner-style pattern (colored icon + neutral text): the color
# itself only needs to clear the lighter non-text bar, and no text run is set in it.
#
# Swipe-action button `.tint(...)` — colors the revealed swipe-action's BACKGROUND fill (the button's
# label renders in system white on top), not a body of text.
#
ALLOWLIST='
UI/Home/HomeView.swift	1
UI/Home/UntrackedBalanceAlertBanner.swift	1
UI/Accounts/AccountListView.swift	1
UI/Transactions/TransactionListView.swift	1
UI/Import/ImportPreviewView.swift	1
UI/Review/ReviewQueueView.swift	1
UI/Islamic/ZakatView.swift	2
UI/Recurring/RecurringListView.swift	1
'

BASELINE=9

hits=$(mktemp); trap 'rm -f "$hits"' EXIT

grep -rn --include='*.swift' -E 'semanticWarning' "$ROOT" 2>/dev/null \
  | sed "s#^$ROOT/##" \
  | grep -vE "$EXCLUDE_REGEX" > "$hits" || true

if [ "${1:-}" = "--list" ]; then
  sort "$hits"
  echo
fi

total=$(wc -l < "$hits" | tr -d ' ')
fail=0

# Per-file check: each file's actual count must not exceed its allowlisted count. A file with hits but
# no allowlist entry (expected defaults to 0) is a brand-new fixed-orange call site.
for path in $(cut -d: -f1 "$hits" | sort -u); do
  actual=$(grep -c "^$path:" "$hits")
  expected=$(printf '%s\n' "$ALLOWLIST" | awk -F'\t' -v p="$path" '$1 == p { print $2 }')
  expected=${expected:-0}
  if [ "$actual" -gt "$expected" ]; then
    echo "FAIL: $path has $actual semanticWarning reference(s), allowlisted for $expected."
    grep "^$path:" "$hits"
    fail=1
  fi
done

echo "Total non-excluded semanticWarning references: $total (baseline $BASELINE)"
if [ "$total" -gt "$BASELINE" ]; then
  echo "FAIL: $((total - BASELINE)) NEW semanticWarning reference(s) since the baseline."
  echo "If it's a TEXT render (label, caption, amount, badge text), use ThemeTokens.warningText instead"
  echo "(semanticWarning measures ~2.20:1 as text in light mode — below WCAG AA's 4.5:1). If it's"
  echo "genuinely icon-only or a background wash/fill, add it to ALLOWLIST above with a one-line reason"
  echo "and raise BASELINE by the same amount — never raise it silently."
  fail=1
fi
if [ "$total" -lt "$BASELINE" ]; then
  echo "Baseline is stale: $total < $BASELINE. Lower BASELINE (and the relevant ALLOWLIST entry) to lock the gain in."
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
