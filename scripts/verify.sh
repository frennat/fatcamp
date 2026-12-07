#!/bin/sh
#
# Everything that has to be true before a commit reaches Xcode Cloud.
#
# All three checks exist because a build went green — or looked like it would —
# and still failed or shipped something wrong. A passing local build proves
# less than it looks like: Apple's build machine is a clean clone with no Node,
# no network dependency resolution and no working tree to fall back on.
#
# Run by `npm run verify`, and again at the end of `npm run sync`.

FAIL=0

# 1. The iOS bundle carries its own copy of the web app, committed on purpose so
#    Xcode Cloud can archive without a build step. Edit index.html, forget to
#    sync, and the archive ships the previous version of the app while every
#    local check looks fine.
if ! cmp -s index.html ios/App/App/public/index.html; then
  echo "STALE web assets: index.html and ios/App/App/public/index.html differ."
  echo "  Run: npm run sync"
  FAIL=1
fi

# 2. Xcode Cloud disables automatic dependency resolution, so a missing
#    Package.resolved fails the archive outright. Two things delete it: cap sync
#    regenerating the SPM files, and Xcode itself while it has the project open
#    — so it can vanish seconds after being restored, and a later `git add -A`
#    commits the deletion. That is how the 2026-08-07 archive broke. Building
#    from a clean clone does NOT catch it, because local xcodebuild resolves
#    from the network.
if [ ! -f ios/App/App.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved ]; then
  echo "MISSING Package.resolved — Xcode Cloud cannot resolve dependencies without it."
  echo "  Run: (cd ios/App && xcodebuild -resolvePackageDependencies -project App.xcodeproj -scheme App)"
  FAIL=1
fi

# 3. A "server" block points the native shell at a URL instead of the bundled
#    copy. That is exactly what you want for live reload against a local server
#    while working — and catastrophic if it ships, because a TestFlight build
#    would try to load the app from a dev machine that is not listening. Both
#    capacitor.config.json files are committed (Capacitor gitignores them by
#    default; they are committed deliberately), so nothing else would stop it.
for CFG in capacitor.config.json ios/App/App/capacitor.config.json; do
  [ -f "$CFG" ] || continue
  if node -e "process.exit(require('./$CFG').server ? 1 : 0)" 2>/dev/null; then
    :
  else
    echo "LIVE-RELOAD config in $CFG — it has a \"server\" block."
    echo "  This must never be committed: a TestFlight build would load the app"
    echo "  from a dev server instead of its own bundle. Remove the block and"
    echo "  run: npm run sync"
    FAIL=1
  fi
done

if [ "$FAIL" -ne 0 ]; then
  exit 1
fi

echo "ios assets in sync, Package.resolved present, no live-reload config"
