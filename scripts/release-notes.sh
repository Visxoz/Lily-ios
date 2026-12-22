#!/bin/zsh
# Release notes from the commit subjects since the last release, scoped or not: feat under Top Features,
# fix and perf under Changelog, and the rest left out, as they change nothing a user sees. Markdown for the
# GitHub release, or with --plain, the plain text that AltStore, SideStore, Zeus and Feather show under
# What's New. Run by .github/workflows/release.yml, from the commit being released.
#
#   scripts/release-notes.sh [--plain] <version> [<previous-tag>]      from the repo's root
set -euo pipefail

plain=
if [[ ${1:-} == --plain ]]; then
  plain=1
  shift
fi
version=$1
previous=${2:-}
repo=${GITHUB_REPOSITORY:-Visxoz/Lily-ios}

bullet='- '
if [[ -n $plain ]]; then
  bullet='• '
fi
subjects=
if [[ -n $previous ]]; then
  subjects=$(git log --reverse --format=%s "$previous..HEAD")
fi

# Each subject as a sentence, with its type and scope taken off, a capital put on and a full stop added.
section() {
  local lines
  lines=$(printf '%s\n' "$subjects" | grep -E "^($2): " \
    | sed -E -e 's/^[a-z]+(\([a-z]+\))?: //' -e 's/([^.!?])$/\1./' \
    | awk -v bullet="$bullet" '{ print bullet toupper(substr($0, 1, 1)) substr($0, 2) }' || true)
  if [[ -z $lines ]]; then
    return 0
  fi
  found=1
  if [[ -n $plain ]]; then
    printf '%s\n%s\n\n' "$1" "$lines"
  else
    printf '## %s\n\n%s\n\n' "$1" "$lines"
  fi
}

# Images are read from the release's own tag, so old notes keep the artwork they shipped with.
assets=https://raw.githubusercontent.com/$repo/v$version/docs
if [[ -z $plain ]]; then
  printf '<img src="%s/banner.svg" width="100%%" alt="Lily: a native YouTube Music client for iPhone and iPad">\n\n' "$assets"
fi

found=
if [[ -z $previous ]]; then
  printf 'The first release of Lily.\n\n'
else
  # A feature is named once, by what the app or widget shows; the package's share of it is left out.
  section 'Top Features' 'feat(\((app|widget)\))?'
  section Changelog '(fix|perf)(\([a-z]+\))?'
  if [[ -z $found ]]; then
    printf 'Changes behind the scenes, with nothing new to see.\n\n'
  fi
fi

# The stores' own pages need no install steps, nor links they won't open.
if [[ -n $plain ]]; then
  exit 0
fi

if [[ -n $previous ]]; then
  printf 'Full list of changes: https://github.com/%s/compare/%s...v%s\n\n' "$repo" "$previous" "$version"
fi

ios=$(grep -m 1 -oE 'IPHONEOS_DEPLOYMENT_TARGET = [0-9.]+' Lily.xcodeproj/project.pbxproj | cut -d' ' -f3 | sed 's/\.0$//')
source_url=https://github.com/$repo/releases/latest/download/source.json
# GitHub strips a store's own scheme from a link, so each button opens a page of the repo's site that holds it.
pages=https://${(L)repo%%/*}.github.io/${repo#*/}/add
button() {
  printf '<a href="%s/%s.html"><picture><source media="(prefers-color-scheme: light)" srcset="%s/add-%s-light.svg"><img src="%s/add-%s.svg" width="68" alt="Add to %s"></picture></a>' "$pages" "$1" "$assets" "$1" "$assets" "$1" "$2"
}

printf '## Install\n\n**iPhone** (iOS %s or later). ' "$ios"
# Only the source brings updates: an .ipa opened by hand is never offered one.
if [[ -n $previous ]]; then
  printf "Added Lily's source already? Your store offers %s as an update, and your sign-in, library and downloads stay. Otherwise, add" "$version"
else
  printf 'Add'
fi
cat <<EOF
 Lily's source to AltStore, SideStore, Zeus or Feather on your iPhone, then install Lily from it:

<p align="center">$(button altstore AltStore)&nbsp;&nbsp;$(button sidestore SideStore)<br>$(button zeus Zeus)&nbsp;&nbsp;$(button feather Feather)</p>

If a button does nothing, paste \`$source_url\` in the **Sources** tab. Or download \`Lily.ipa\` below and open it with any of the four, though updates only come through the source.

Apps signed with a free Apple ID last seven days. AltStore, SideStore and Zeus refresh them in the background, and **Refresh All** does it by hand.

**Found a bug?** [Open an issue](https://github.com/$repo/issues/new?template=bug_report.yml).
EOF
