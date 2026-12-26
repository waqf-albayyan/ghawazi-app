#!/usr/bin/env bash
# Fails when a user-facing string is missing from the string catalogs, or when the two catalogs drift.
#
# Why this exists: ~171 shipping strings reached 1.0 without ever entering the catalogs, so English bled
# into the Arabic UI on consent, error, and paywall surfaces — and two screens (the guided-first-parse
# card and the import summary) rendered raw key identifiers like "import.summary.title" to every user.
# Arabic is a launch gate, and a manual pass cannot keep up with a moving tree. This is the ratchet.
#
# It is a RATCHET: BASELINE records the count of known-missing strings. CI fails if the count goes UP.
# The 2026-07-16 pass took it to 0, so today it is effectively a clean gate — any new unlocalized string
# fails CI. Lower the baseline if it is ever legitimately reduced; never raise it to make CI pass.
#
# Usage:
#   scripts/check-localization.sh            # ratchet check (CI)
#   scripts/check-localization.sh --list     # print every missing string with file:line
set -uo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

BASE="iOS App/Ghawazi/Resources/Base.lproj/Localizable.strings"
AR="iOS App/Ghawazi/Resources/ar.lproj/Localizable.strings"
# Shipping Swift: the app tree plus comp/, which project.yml compiles into the app target by path glob.
SOURCES=("iOS App/Ghawazi" "comp")
# Not user-facing shipping copy: SampleData is the seed/preview harness, and PrivacyBlur's literals live
# in #Preview blocks as stand-in "sensitive content" that never renders to a user.
EXCLUDE='Resources/SampleData.swift|UI/Security/PrivacyBlur.swift'

# Known-missing count. DO NOT RAISE — it is 0, and a new unlocalized string must fail the build.
BASELINE=0

keys=$(mktemp); missing=$(mktemp)
trap 'rm -f "$keys" "$missing"' EXIT

# ── 1. Catalog parity ────────────────────────────────────────────────────────────────────────────
base_keys=$(grep -oE '^"([^"\\]|\\.)*"' "$BASE" | sort -u)
ar_keys=$(grep -oE '^"([^"\\]|\\.)*"' "$AR" | sort -u)
if ! diff <(echo "$base_keys") <(echo "$ar_keys") >/dev/null; then
  echo "FAIL: Base and ar catalogs have different key sets."
  diff <(echo "$base_keys") <(echo "$ar_keys") | head -20
  exit 1
fi
echo "$base_keys" | tr -d '"' > "$keys"
echo "Catalog parity OK ($(wc -l < "$keys" | tr -d ' ') keys in both)."

# ── 2. Referenced-but-absent dotted keys ─────────────────────────────────────────────────────────
# A dotted key with no catalog entry renders its DEFAULT — or, with no default, the raw identifier.
# This is the class that shipped "import.summary.title" on screen.
for dir in "${SOURCES[@]}"; do
  [ -d "$dir" ] || continue
  grep -rhoE '(String\(localized:|NSLocalizedString\(|LocalizedStringKey\()[[:space:]]*"[a-z][a-zA-Z0-9]*(\.[a-zA-Z0-9]+)+"' "$dir" 2>/dev/null \
    | grep -oE '"[^"]+"' | tr -d '"' | sort -u
done | sort -u > "$missing.dotted"

while read -r k; do
  [ -z "$k" ] && continue
  grep -qxF "$k" "$keys" || echo "MISSING KEY   $k"
done < "$missing.dotted" > "$missing.keys"

# ── 3. English literals used as keys ─────────────────────────────────────────────────────────────
# Two shapes, same bug:
#   a) `String(localized: "Some English sentence")` uses the sentence AS the key.
#   b) `Text("Some English sentence")` / Button / navigationTitle auto-localize via LocalizedStringKey,
#      so the literal is also a key.
# Absent from the catalog, both render English in Arabic. Together these are the largest class, and the
# one the 07-16 audit's "literals in Text()" framing only half-described.
for dir in "${SOURCES[@]}"; do
  [ -d "$dir" ] || continue
  grep -rEl '.' "$dir" --include='*.swift' 2>/dev/null | grep -vE "$EXCLUDE" | while read -r f; do
    grep -hoE 'String\(localized:[[:space:]]*"[A-Z][^"]{3,}"' "$f" 2>/dev/null | grep -oE '"[^"]+"$'
    grep -hoE '(Text|Button|Label|Toggle|navigationTitle|confirmationDialog)\([[:space:]]*"[A-Z][^"]{3,}"' "$f" 2>/dev/null | grep -oE '"[^"]+"$'
  done | tr -d '"' | sort -u
done | sort -u > "$missing.literals"

while read -r s; do
  [ -z "$s" ] && continue
  # Skip what plain text-matching provably cannot judge. These are LIMITS OF THIS CHECK, not
  # exemptions — such strings still need catalog entries; the check just can't confirm them:
  #   \(…)      interpolation → compiles to a %-specifier key, so the raw text never matches
  #   \" \u{…}  escapes       → the source text and the resolved runtime key differ
  case "$s" in *'\'*) continue ;; esac
  grep -qxF "$s" "$keys" || echo "MISSING STRING   $s"
done < "$missing.literals" > "$missing.lits"

cat "$missing.keys" "$missing.lits" > "$missing"
count=$(grep -c . "$missing" || true)

if [ "${1:-}" = "--list" ]; then
  sort "$missing"
  echo
fi

echo "Missing user-facing strings: $count (baseline $BASELINE)"
if [ "$count" -gt "$BASELINE" ]; then
  echo "FAIL: $((count - BASELINE)) NEW unlocalized string(s) since the baseline."
  echo "Add them to BOTH catalogs (MSA for ar), or run with --list to see them all."
  exit 1
fi
if [ "$count" -lt "$BASELINE" ]; then
  echo "Baseline is stale: $count < $BASELINE. Lower BASELINE in this script to $count to lock the gain in."
fi
exit 0
