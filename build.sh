#!/bin/bash
# ./build.sh        the app as a plain binary, 068-panes, to run from here
# ./build.sh app    Panes.app, with its icon
# ./build.sh dmg    Panes.app in Panes.dmg, to drag into Applications
set -euo pipefail
cd "$(dirname "$0")"

# The oldest macOS it runs on: glass's display link needs 14 (libghostty-vt
# is built for 13). Odin would otherwise build for the macOS it runs on,
# which only that one or newer runs.
MACOS=14.0

# Without the old binary, a build that fails can't pass for one that worked.
build() { rm -f "$1"; odin build . -out:"$1" -o:speed -minimum-os-version:$MACOS 2>&1 | grep -v "duplicate libraries" || true; test -x "$1"; }

case "${1:-}" in
"")
	build 068-panes
	;;
app | dmg)
	# The icon is an Icon Composer document: only Xcode's actool compiles it.
	export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
	if ! xcrun --find actool >/dev/null 2>&1; then
		echo "The icon needs Xcode 26 or newer: set DEVELOPER_DIR to its Contents/Developer." >&2
		exit 1
	fi
	rm -rf Panes.app
	mkdir -p Panes.app/Contents/MacOS Panes.app/Contents/Resources
	sed "s/MACOS_VERSION/$MACOS/" assets/Info.plist > Panes.app/Contents/Info.plist
	# Assets.car holds the Liquid Glass icon; Panes.icns is the flat one older macOS shows.
	xcrun actool assets/Panes.icon --compile Panes.app/Contents/Resources \
		--app-icon Panes --platform macosx --target-device mac \
		--minimum-deployment-target $MACOS --output-partial-info-plist /dev/null >/dev/null
	test -s Panes.app/Contents/Resources/Assets.car
	build Panes.app/Contents/MacOS/Panes
	codesign --force --sign - Panes.app
	codesign --verify --strict Panes.app
	echo Panes.app
	[[ $1 == dmg ]] || exit 0
	rm -rf dmg Panes.dmg
	mkdir dmg
	cp -R Panes.app dmg/
	ln -s /Applications dmg/Applications
	hdiutil create -volname Panes -srcfolder dmg -format UDZO -quiet Panes.dmg
	rm -rf dmg
	echo Panes.dmg
	;;
*)
	echo "usage: $0 [app|dmg]" >&2
	exit 1
	;;
esac
