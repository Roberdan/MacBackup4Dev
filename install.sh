#!/bin/bash
set -euo pipefail

# MacBackup4Dev — In-place installer
# Updates /Applications/MacBackup4Dev.app WITHOUT removing it,
# so macOS FDA (Full Disk Access) permission is preserved.

APP_NAME="MacBackup4Dev"
INSTALL_PATH="/Applications/$APP_NAME.app"
BUILD_PATH="build/$APP_NAME.app"

# Build first.
# build-pkg.sh, not build.sh: it builds the app once and *also* emits the .pkg and
# .app.zip we sync to the backup disk below. Those exist so the app is recoverable
# from the backup itself, and when install.sh merely copied "the newest .pkg lying
# around" they silently went stale — the recovery artifact on the disk sat at 1.0.0
# for five months while the installed app moved on. The only moment we can be sure
# they match is the moment we build them.
./build-pkg.sh

if [ ! -d "$BUILD_PATH" ]; then
    echo "❌ Build failed — no .app found"
    exit 1
fi

# Never replace the app under a running backup: a scheduled run would be killed mid-snapshot.
if pgrep -f "$APP_NAME.app/Contents/MacOS/$APP_NAME (backup|restore|new-mac)" >/dev/null 2>&1; then
    echo "❌ C'è un backup o un ripristino in corso: riprova quando è finito."
    exit 1
fi

# Close the menu bar app (pgrep may list more than one copy: kill each)
PIDS=$(pgrep -f "$APP_NAME.app/Contents/MacOS/$APP_NAME\$" 2>/dev/null || true)
if [ -n "$PIDS" ]; then
    echo "  Chiudo $APP_NAME..."
    for PID in $PIDS; do kill "$PID" 2>/dev/null || true; done
    sleep 1
fi

if [ -d "$INSTALL_PATH" ]; then
    # UPDATE in-place: only replace Contents, keep .app wrapper
    echo "  Aggiornamento in-place..."
    rsync -a --delete "$BUILD_PATH/Contents/" "$INSTALL_PATH/Contents/"
else
    # First install: copy whole .app
    echo "  Prima installazione..."
    cp -R "$BUILD_PATH" "$INSTALL_PATH"
fi

echo "  ✅ Installato: $INSTALL_PATH"

# No copy into the backup destination: the app keeps its own recovery copy at the top of the
# backup disk (EnvironmentSnapshot.refreshRecoveryApp). Copying here wrote a second .app and a
# .pkg inside the encrypted store, half-written when the store was busy (2026-12-30, NAS).

# Leave exactly one copy behind. Hand-made staging/rollback copies next to the app
# (/Applications/.MacBackup4Dev-*.app) and old local installers each show up as another
# "MacBackup4Dev" in macOS app lists. The updater already removes its own copies; this
# catches the rest, plus anything an interrupted update left. CLEANUP_APPS_DIR is for tests.
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
APPS_DIR="${CLEANUP_APPS_DIR:-/Applications}"
CURRENT=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" \
    "$BUILD_PATH/Contents/Info.plist" 2>/dev/null || true)
find "$APPS_DIR" -maxdepth 1 -name ".${APP_NAME}-*.app" -print0 | while IFS= read -r -d '' old; do
    "$LSREGISTER" -u "$old" 2>/dev/null || true
    rm -rf "$old" && echo "  🧹 Rimossa copia vecchia: $(basename "$old")"
done
if [ -n "$CURRENT" ]; then
    find . -maxdepth 1 \( -name "${APP_NAME}-*.pkg" -o -name "${APP_NAME}-*.app.zip" \
        -o -name "RustyMacBackup-*.pkg" -o -name "RustyMacBackup-*.app.zip" \) \
        ! -name "*-${CURRENT}-arm64.pkg" ! -name "*-${CURRENT}.app.zip" -print -delete \
        | sed 's|^\./|  🧹 Rimosso installer vecchio: |'
fi
"$LSREGISTER" -u "$BUILD_PATH" 2>/dev/null || true

# Relaunch
echo "  Avvio $APP_NAME..."
open "$INSTALL_PATH"

echo ""
echo "🎉 Installazione completata!"
echo "   I permessi FDA sono preservati."
