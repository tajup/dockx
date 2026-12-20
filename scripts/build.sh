#!/bin/zsh
# Builds DockX (Release) into ./build/Build/Products/Release/DockX.app
#   ./scripts/build.sh --adhoc                 # quickest; permissions must be re-granted after every rebuild
#   ./scripts/build.sh --identity <sha1-hash>  # stable signature (see scripts/create-signing-identity.sh)
# Optional: --version 1.0
set -e
cd "$(dirname "$0")/.."
VERSION=1.0; MODE=""; IDENTITY=""
while [ $# -gt 0 ]; do
  case "$1" in
    --adhoc) MODE=adhoc ;;
    --identity) MODE=identity; IDENTITY="$2"; shift ;;
    --version) VERSION="$2"; shift ;;
    *) echo "Unknown option $1"; exit 1 ;;
  esac; shift
done
[ -n "$MODE" ] || { echo "Choose --adhoc or --identity <hash>"; exit 1; }

# Hardened runtime is off because the bundled Sparkle framework is signed by a different team,
# and the runtime would refuse to load it into a self-signed app.
COMMON=(-project DockDoor.xcodeproj -scheme DockDoor -configuration Release -derivedDataPath build
        MARKETING_VERSION="$VERSION" CURRENT_PROJECT_VERSION=1 ENABLE_HARDENED_RUNTIME=NO DEVELOPMENT_TEAM=)
if [ "$MODE" = adhoc ]; then
  xcodebuild "${COMMON[@]}" CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO build
else
  security unlock-keychain -p "$(cat "$HOME/.dockx-signing-pw")" "$HOME/Library/Keychains/dockx-signing.keychain-db"
  xcodebuild "${COMMON[@]}" CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$IDENTITY" \
    OTHER_CODE_SIGN_FLAGS="--keychain $HOME/Library/Keychains/dockx-signing.keychain-db" build
fi
echo; echo "Built: $(pwd)/build/Build/Products/Release/DockX.app"
