#!/usr/bin/env bash
# Guards the S17/#96 color-blind-safe semantic palette against regressing back to a near-total no-op.
#
# Why this exists: `AppearancePreferences.SemanticPalette` + `ThemeTokens.selectedCredit`/`selectedDebit`
# let a user opt into a color-blind-safe (blue/orange) credit/debit palette, but as of the 2026-07-20
# audit only 7 files actually read those palette-aware tokens while 56 files rendered real money
# direction with the FIXED `ThemeTokens.semanticCredit`/`semanticDebit` colors instead — so the setting
# did nothing for almost every screen. That audit migrated every genuine credit/debit money-amount or
# direction render to `selectedCredit`/`selectedDebit` (or routed it through `MoneyDirectionStatus`,
# which itself resolves to the same palette-aware tokens). What is left below is deliberately NOT money
# direction — success/error/status/action-affordance colors that happen to reuse the same green/red hues
# for unrelated reasons — documented file-by-file with a reason.
#
# It is a RATCHET, mirroring check-localization.sh: ALLOWLIST (below) pins the known-remaining
# `semanticCredit`/`semanticDebit` reference count per file. CI fails if:
#   (a) the grand total exceeds BASELINE (a new fixed-palette call site appeared somewhere), or
#   (b) any individual file's count exceeds its allowlisted count (a migrated site reverted, or a new
#       non-decorative use crept into an already-allowlisted file).
# A file whose count is genuinely reduced (e.g. a "leave" site is later migrated too, or deleted) should
# have its allowlist entry lowered to lock the gain in — never raise a number to make this pass.
#
# Deliberately POSIX-ish / no bash associative arrays: the local dev shell and (historically) macOS CI
# runners default to bash 3.2, which lacks `declare -A`. The allowlist below is a plain newline table
# instead, parsed with grep/awk.
#
# Usage:
#   scripts/check-semantic-palette.sh          # ratchet check (CI)
#   scripts/check-semantic-palette.sh --list   # print every counted reference with file:line
set -uo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

ROOT="iOS App/Ghawazi"

# Excluded entirely — not consuming call sites, so they don't belong in either the ratchet or the
# allowlist below:
#   UI/Theme/ThemeTokens.swift        the `static let semanticCredit`/`semanticDebit` DEFINITIONS
#                                      themselves, plus the internal token-swatch preview that renders
#                                      the fixed palette on purpose (a design-token reference view, not a
#                                      money-direction render).
#   UI/Theme/AppearanceTokens.swift   only mentions "semanticCredit/semanticDebit" in a doc comment
#                                      explaining what `selectedCredit`/`selectedDebit` replace — no
#                                      actual `ThemeTokens.semanticCredit`/`semanticDebit` usage.
#   UI/Theme/MoneyDirectionStatus.swift   same: doc comment on `.tint` explains it deliberately resolves
#                                      to `selectedCredit`/`selectedDebit`, NOT the fixed tokens; the
#                                      words appear only in prose.
EXCLUDE_REGEX='^(UI/Theme/ThemeTokens\.swift|UI/Theme/AppearanceTokens\.swift|UI/Theme/MoneyDirectionStatus\.swift):'

# path<TAB>expected-count — every remaining `semanticCredit`/`semanticDebit` reference, grouped by why it
# was deliberately left on the fixed palette instead of migrated to `selectedCredit`/`selectedDebit`.
#
# Action-button / swipe-action affordance tint (green = the row's positive/confirm action). Not a
# rendering of a credit/debit amount or direction — every list's "confirm / mark paid / restore / log
# payment / unarchive / keep it" action reuses the same accent regardless of the row's own transaction
# direction.
#
# Success / saved / completion confirmation (checkmark icon or "Saved."/status note text) — confirms an
# action succeeded, not a money amount or its direction.
#
# Form validation / security error text (invalid input, PIN/passphrase mismatch, export failure) — an
# error state, not a money direction. Includes amount-range and currency-pick validation, which is about
# the FORM being invalid, not about a specific credit/debit figure.
# (LiabilityListView.swift's count of 3 spans two categories: one "Log payment" action tint plus two
# form-validation error messages — kept as a single line entry since this table is per-file.)
#
# Generic status/selection indicator unrelated to a money amount: category-picker selection checkmark,
# transaction-status pill ("Reversed"), parser self-check pass/fail, import-decision status (will-import
# vs. duplicate vs. skipped), and a generic per-insight-card icon accent used regardless of whether the
# insight is positive or negative.
#
# Due-date urgency badge — colored by days-until-due, not by a money amount or its sign.
#
# Privacy-cover lock icon on the app-switcher blur screen — decorative icon styling, unrelated to money.
ALLOWLIST='
UI/Accounts/AccountListView.swift	1
UI/Recurring/RecurringListView.swift	1
UI/Transactions/RecentlyDeletedView.swift	1
UI/Help/UnknownMessageReportView.swift	1
UI/Onboarding/OnboardingFlowView.swift	2
UI/Onboarding/ParseTestDriveView.swift	2
UI/Settings/CustomRegexEditorView.swift	1
UI/Settings/FieldMappingPresetsView.swift	1
UI/Settings/MerchantDirectionOverridesView.swift	1
UI/Settings/RuleManagerView.swift	1
UI/Transactions/RawMessageView.swift	1
UI/Merchants/ATMReconciliationView.swift	1
App/RootTabView.swift	1
UI/Budgets/BudgetListView.swift	1
UI/Liabilities/LiabilityListView.swift	3
UI/Security/DuressPINSetupView.swift	2
UI/Security/PrivacyTrustView.swift	2
UI/Settings/SalarySetupView.swift	1
UI/Settings/SmartFiltersView.swift	1
UI/Travel/TravelSubviews.swift	4
UI/Help/ParsingSelfCheckView.swift	2
UI/Import/ImportPreviewView.swift	2
UI/Liabilities/StatementTrackerView.swift	2
UI/Security/PrivacyBlur.swift	1
'

BASELINE=36

hits=$(mktemp); trap 'rm -f "$hits"' EXIT

grep -rn --include='*.swift' -E 'semanticCredit|semanticDebit' "$ROOT" 2>/dev/null \
  | sed "s#^$ROOT/##" \
  | grep -vE "$EXCLUDE_REGEX" > "$hits" || true

if [ "${1:-}" = "--list" ]; then
  sort "$hits"
  echo
fi

total=$(wc -l < "$hits" | tr -d ' ')
fail=0

# Per-file check: each file's actual count must not exceed its allowlisted count. A file with hits but
# no allowlist entry (expected defaults to 0) is a brand-new fixed-palette call site.
for path in $(cut -d: -f1 "$hits" | sort -u); do
  actual=$(grep -c "^$path:" "$hits")
  expected=$(printf '%s\n' "$ALLOWLIST" | awk -F'\t' -v p="$path" '$1 == p { print $2 }')
  expected=${expected:-0}
  if [ "$actual" -gt "$expected" ]; then
    echo "FAIL: $path has $actual semanticCredit/semanticDebit reference(s), allowlisted for $expected."
    grep "^$path:" "$hits"
    fail=1
  fi
done

echo "Total non-excluded semanticCredit/semanticDebit references: $total (baseline $BASELINE)"
if [ "$total" -gt "$BASELINE" ]; then
  echo "FAIL: $((total - BASELINE)) NEW semanticCredit/semanticDebit reference(s) since the baseline."
  echo "Migrate genuine money-direction renders to ThemeTokens.selectedCredit/selectedDebit (or route"
  echo "through MoneyDirectionStatus). If a new site is genuinely decorative, add it to ALLOWLIST above"
  echo "with a one-line reason and raise BASELINE by the same amount — never raise it silently."
  fail=1
fi
if [ "$total" -lt "$BASELINE" ]; then
  echo "Baseline is stale: $total < $BASELINE. Lower BASELINE (and the relevant ALLOWLIST entry) to lock the gain in."
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
