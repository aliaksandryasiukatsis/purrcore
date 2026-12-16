#!/bin/sh
# A quick, offline smoke check: the same Swift file twice, no deliberate load.
set -eu
cd "$(dirname "$0")/.."
swift build -c release --product purrcorectl >&2
ctl="$(swift build -c release --show-bin-path)/purrcorectl"
/usr/bin/xcrun swiftc -O -c Sources/PurrCoreCore/Models.swift -o /dev/null
echo 'Control: A and B run with no added background job. Expect some timing noise.' >&2
printf 'A\nB\n' | "$ctl" under-load --pairs 1 -- \
    /usr/bin/xcrun swiftc -O -c Sources/PurrCoreCore/Models.swift -o /dev/null
