#!/bin/zsh
# Lints the Swift against the rules turned on in .swift-format, but not swift-format's own
# layout, which this codebase doesn't follow; then what swift-format has no rule for.
#
#   scripts/lint.sh
set -euo pipefail
cd ${0:A:h:h}
swift=(App/Sources Widget Packages/YTMKit/Sources Packages/YTMKit/Tests Packages/YTMKit/Package.swift)

rules=$(grep -oE '"[A-Za-z]+": true' .swift-format | cut -d'"' -f2 | paste -sd'|' -)
report=$(xcrun swift-format lint --recursive --parallel $swift 2>&1) || { print -r -- $report; exit 1 }
problems=$(
  print -r -- $report | grep -E "\[($rules)\]" || :
  grep -rnE '\b(TODO|FIXME)\b' $swift || :
  # CI runs swift test --disable-xctest; forbid XCTest imports so nothing is silently skipped.
  grep -rnE '^\s*import\s+XCTest\b' Packages/YTMKit/Tests || :
  # Untranslated, empty, stale or missing plural forms
  jq -r --argjson forms '{"en":"one other","tr":"one other","de":"one other","es":"many one other","pt":"many one other",
    "fr":"many one other","it":"many one other","ja":"other","ko":"other","zh-Hans":"other","ru":"few many one other"}' '
    .strings | to_entries[] | .key as $key | .value
    | (select(.shouldTranslate != false) | ($forms | keys - ["en"]) - (.localizations // {} | keys)
        | select(. != []) | "lacks \(join(" "))"),
      (select(.extractionState == "stale") | "is stale"),
      (.localizations // {} | to_entries[] | .key as $lang | .value
        | (.. | .stringUnit? | select(.value == "") | "is empty in \($lang)"),
          ((., .substitutions[]?) | .variations.plural // empty | keys | join(" ")
            | select(. != $forms[$lang]) | "has \($lang) plural forms \(.)"))
    | "\(input_filename): \($key) \(.)"' App/*.xcstrings
)

for script in scripts/*.sh; do zsh --no-exec $script; done
plutil -convert json -o /dev/null docs/source.json

if [[ -n $problems ]]; then
  print -r -- $problems
  exit 1
fi
print "Lint passed"
