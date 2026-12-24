#!/bin/zsh
# Lints the Swift against the rules turned on in .swift-format, but not swift-format's own
# layout, which this codebase doesn't follow; then what swift-format has no rule for.
#
#   scripts/lint.sh
set -euo pipefail
cd ${0:A:h:h}
swift=(App/Sources Widget Packages/YTMKit/Sources Packages/YTMKit/Tests Packages/YTMKit/Package.swift)

# CI keeps the Swift files that passed, by content, in $LINT_PASSED, and has only the others linted.
changed=($swift)
if [[ -n ${LINT_PASSED:-} ]]; then
  touch $LINT_PASSED
  git -c core.quotePath=false ls-files -s -- $swift | grep '\.swift$' | cut -d' ' -f2- | sort > $LINT_PASSED.new
  changed=(${(f)"$(comm -23 $LINT_PASSED.new $LINT_PASSED | cut -f2)"})
fi

rules=$(grep -oE '"[A-Za-z]+": true' .swift-format | cut -d'"' -f2 | paste -sd'|' -)
report=
if (( $#changed )); then
  report=$(xcrun swift-format lint --recursive --parallel $changed 2>&1) || { print -r -- $report; exit 1 }
fi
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
  # AltStore shows the permissions its source lists, so they must be the ones the app asks for
  comm -3 <(grep -oE 'NS[A-Za-z]+UsageDescription' App/Info.plist | sort -u) \
    <(jq -r '.apps[].appPermissions.privacy | keys[]' docs/source.json | sort -u) |
    sed 's|^[[:space:]]*|docs/source.json and App/Info.plist disagree on |'
)

for script in scripts/*.sh; do zsh --no-exec $script; done
plutil -convert json -o /dev/null docs/source.json

if [[ -n $problems ]]; then
  print -r -- $problems
  exit 1
fi
[[ -z ${LINT_PASSED:-} ]] || mv $LINT_PASSED.new $LINT_PASSED
print "Lint passed"
