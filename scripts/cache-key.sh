#!/bin/zsh
# Prints a cache's key and the prefix older ones share, as step outputs. The prefix names Xcode
# and the contents of the paths before --, the key adds the contents of those after it.
#
#   scripts/cache-key.sh name [path ...] -- path ...
set -euo pipefail
cd ${0:A:h:h}
split=${@[(i)--]}
contents() { git rev-parse HEAD:$^@ | shasum -a 256 | cut -c1-16 }
xcode=$(/usr/libexec/PlistBuddy -c 'Print :ProductBuildVersion' $DEVELOPER_DIR/../version.plist)
shared=$(contents ${@[2,split-1]})
own=$(contents ${@[split+1,-1]})
prefix=$1-$RUNNER_OS-$RUNNER_ARCH-$xcode-$shared-
print "prefix=$prefix\nkey=$prefix$own"
