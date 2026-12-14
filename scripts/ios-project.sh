#!/bin/bash
# Generates ios/Corral.xcodeproj and pins its packages to ios/Package.resolved (committed; the project
# isn't). Builds then pass -onlyUsePackageVersionsFromResolvedFile. After a deliberate package update,
# copy the project's Package.resolved back to ios/.
set -euo pipefail
cd "$(dirname "$0")/../ios"
[[ -f Local.xcconfig ]] || cp Local.xcconfig.example Local.xcconfig
xcodegen generate --quiet
mkdir -p Corral.xcodeproj/project.xcworkspace/xcshareddata/swiftpm
cp Package.resolved Corral.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved
