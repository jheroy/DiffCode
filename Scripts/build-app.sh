#!/bin/bash
# Builds DiffCode.app.
#
#   Scripts/build-app.sh                     the direct download, signed with a project-local dev cert (SIGN_IDENTITY=- for ad-hoc), into ./dist (release)
#   Scripts/build-app.sh --dev               fast incremental debug build + in-place .app update (seconds instead of minutes)
#   Scripts/build-app.sh --dev --install     …and install/update /Applications/DiffCode.app incrementally
#   Scripts/build-app.sh --install           release build and copy to /Applications, linking the `dif` command
#   CONFIG=debug Scripts/build-app.sh        same incremental debug build via env var (INCREMENTAL=1, STRIP=0 by default)
#   EDITION=appstore Scripts/build-app.sh    the sandboxed Mac App Store edition (no Sparkle, no terminal), into ./dist/appstore
#   ARCH=x86_64 Scripts/build-app.sh         for Intel Macs only (ARCH=arm64: Apple Silicon only; unset: this Mac's)
#   UNIVERSAL=1 Scripts/build-app.sh         an arm64 + x86_64 binary
#   STRIP=0 Scripts/build-app.sh             keep the symbols in the binary (otherwise they go to DiffCode.app.dSYM)
#   INCREMENTAL=1 Scripts/build-app.sh       reuse existing .app skeleton/Sparkle/icon when updating binary in-place
#
# The release scripts (release/macos, release/appstore) call it with:
#   SIGN_IDENTITY="Developer ID Application: …"   sign with that certificate, inside out, never with --deep
#   HARDENED_RUNTIME=1                            hardened runtime and a secure timestamp (notarization needs both)
#   ENTITLEMENTS=path                             the app's entitlements ($(PRODUCT_BUNDLE_IDENTIFIER) is expanded)
#   PROVISIONING_PROFILE=path                     embedded as Contents/embedded.provisionprofile
#   OUTPUT_DIR=path                               where DiffCode.app goes
#
# Version and build number come from release/version.env. The direct download looks for updates only when
# SPARKLE_FEED_URL and SPARKLE_PUBLIC_ED_KEY are set, from the environment or release/macos/AppInfo.local.env.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

# Values from a KEY=value file, without overriding what the environment already set.
load_defaults() {
    [ -f "$1" ] || return 0
    local line key
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line#"${line%%[![:space:]]*}"}"
        [[ -z "$line" || "$line" == \#* ]] && continue
        if [[ "$line" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]]; then
            key="${BASH_REMATCH[1]}"
            [ -z "${!key+x}" ] && export "$key=${BASH_REMATCH[2]}"
        fi
    done < "$1"
}

INSTALL=0
DEV_MODE=0
for arg in "$@"; do
    case "$arg" in
        --install) INSTALL=1 ;;
        --dev) DEV_MODE=1 ;;
        *) echo "error: unknown argument: $arg" >&2; exit 1 ;;
    esac
done

CONFIG="${CONFIG:-$([ "$DEV_MODE" = "1" ] && echo debug || echo release)}"
case "$CONFIG" in
    debug|release) ;;
    *) echo "error: CONFIG must be debug or release" >&2; exit 1 ;;
esac
if [ "$CONFIG" = "debug" ]; then
    STRIP="${STRIP:-0}"
    INCREMENTAL="${INCREMENTAL:-1}"
else
    STRIP="${STRIP:-1}"
    INCREMENTAL="${INCREMENTAL:-0}"
fi

EDITION="${EDITION:-direct}"
case "$EDITION" in
    direct) PRODUCT="Dif"; DEFAULT_OUTPUT="$ROOT/dist" ;;
    appstore) PRODUCT="DifAppStore"; DEFAULT_OUTPUT="$ROOT/dist/appstore" ;;
    *) echo "error: EDITION must be direct or appstore" >&2; exit 1 ;;
esac
load_defaults "$ROOT/release/version.env"
[ "$EDITION" = direct ] && load_defaults "$ROOT/release/macos/AppInfo.local.env"

NAME="DiffCode"
BUNDLE_ID="com.nanshanbei.DiffCode"
VERSION="${VERSION:-${MARKETING_VERSION:-0.1.0}}"
BUILD="${BUILD_NUMBER:-1}"
OUTPUT_DIR="${OUTPUT_DIR:-$DEFAULT_OUTPUT}"
APP="$OUTPUT_DIR/$NAME.app"
SIGN_IDENTITY="${SIGN_IDENTITY:-}"
SIGN_KEYCHAIN="${SIGN_KEYCHAIN:-}"
HARDENED_RUNTIME="${HARDENED_RUNTIME:-0}"

ensure_local_signing_keychain() {
    local sign_dir git_common=""
    if git_common="$(git -C "$ROOT" rev-parse --git-common-dir 2>/dev/null)" && [ -n "$git_common" ]; then
        [[ "$git_common" = /* ]] || git_common="$ROOT/$git_common"
        sign_dir="$git_common/local-signing"
    else
        sign_dir="$ROOT/release/macos/local-signing"
    fi
    local keychain="$sign_dir/DiffCode-Local-Dev.keychain-db"
    local pass_file="$sign_dir/.keychain-pass"
    local cn="DiffCode Local Dev"
    local unlocked=0

    if [ ! -f "$keychain" ] || [ ! -s "$pass_file" ]; then
        command -v openssl >/dev/null 2>&1 || return 1
        local tmp_dir pass tmp_pass
        tmp_dir="$(mktemp -d)" || return 1
        pass="$(openssl rand -hex 24)" || { rm -rf "$tmp_dir"; return 1; }
        tmp_pass="$tmp_dir/.keychain-pass"
        (umask 077 && printf '%s\n' "$pass" > "$tmp_pass") || { rm -rf "$tmp_dir"; return 1; }

        cat > "$tmp_dir/cert.cnf" <<EOF || { rm -rf "$tmp_dir"; return 1; }
[ req ]
distinguished_name = req_distinguished_name
x509_extensions = v3_codesign
prompt = no

[ req_distinguished_name ]
CN = $cn

[ v3_codesign ]
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
basicConstraints = critical, CA:false
subjectKeyIdentifier = hash
EOF
        openssl req -x509 -newkey rsa:2048 -nodes \
            -keyout "$tmp_dir/key.pem" \
            -out "$tmp_dir/cert.pem" \
            -days 3650 \
            -config "$tmp_dir/cert.cnf" >/dev/null 2>&1 || { rm -rf "$tmp_dir"; return 1; }

        local p12_args=(pkcs12 -export -inkey "$tmp_dir/key.pem" -in "$tmp_dir/cert.pem" -out "$tmp_dir/cert.p12" -passout "file:$tmp_pass")
        openssl "${p12_args[@]}" -legacy >/dev/null 2>&1 || openssl "${p12_args[@]}" >/dev/null 2>&1 || { rm -rf "$tmp_dir"; return 1; }

        mkdir -p "$sign_dir" && chmod 700 "$sign_dir" || { rm -rf "$tmp_dir"; return 1; }
        rm -f "$keychain" "$pass_file"
        mv "$tmp_pass" "$pass_file" || { rm -rf "$tmp_dir"; return 1; }

        if ! {
            security create-keychain -p "$pass" "$keychain" \
                && security set-keychain-settings "$keychain" \
                && security unlock-keychain -p "$pass" "$keychain" \
                && security import "$tmp_dir/cert.p12" -k "$keychain" -P "$pass" -T /usr/bin/codesign >/dev/null \
                && security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$pass" "$keychain" >/dev/null
        }; then
            rm -rf "$tmp_dir" "$keychain" "$pass_file"
            return 1
        fi
        rm -rf "$tmp_dir"
        unlocked=1
        echo "Created project-local code signing identity ($cn) in $keychain"
    fi

    if [ "$unlocked" = "0" ]; then
        local pass
        pass="$(<"$pass_file")" || return 1
        security unlock-keychain -p "$pass" "$keychain" || return 1
    fi

    local sha1
    sha1="$(security find-identity -p codesigning "$keychain" 2>/dev/null | awk -v cn="$cn" '!found && index($0, "\"" cn "\"") { for (i = 1; i <= NF; i++) if ($i ~ /^[0-9A-Fa-f]{40}$/) { print $i; found = 1; break } }')"
    [ -n "$sha1" ] || return 1
    SIGN_IDENTITY="$sha1"
    SIGN_KEYCHAIN="$keychain"
}

if [ "$EDITION" = direct ] && [ -z "$SIGN_IDENTITY" ] && [ -z "$SIGN_KEYCHAIN" ]; then
    if ! ensure_local_signing_keychain; then
        echo "warning: failed to set up project-local signing certificate; falling back to ad-hoc signing" >&2
        SIGN_IDENTITY=""
        SIGN_KEYCHAIN=""
    fi
fi
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
ENTITLEMENTS="${ENTITLEMENTS:-}"
# The App Store edition is nothing without its sandbox.
if [ "$EDITION" = appstore ] && [ -z "$ENTITLEMENTS" ]; then
    ENTITLEMENTS="$ROOT/release/appstore/DiffCode.entitlements"
fi
PROVISIONING_PROFILE="${PROVISIONING_PROFILE:-}"
FEED_URL=""
PUBLIC_KEY=""
if [ "$EDITION" = direct ]; then
    FEED_URL="${SPARKLE_FEED_URL:-}"
    PUBLIC_KEY="${SPARKLE_PUBLIC_ED_KEY:-}"
fi

# CommandLineTools on macOS 27 Beta ships MacOSX27.0.sdk whose SwiftUI @State macro needs
# SwiftUIMacros (absent from CLT plugins). When SDKROOT is unset under CLT, fall back to the
# newest sibling MacOSX26*.sdk if present so local builds succeed out of the box.
if [ -z "${SDKROOT:-}" ] && [ "$(xcode-select -p 2>/dev/null || true)" = "/Library/Developer/CommandLineTools" ]; then
    DEFAULT_SDK="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)"
    if [ -n "$DEFAULT_SDK" ] \
       && [ ! -e "/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/libSwiftUIMacros.dylib" ] \
       && grep -q 'type: "StateMacro"' "$DEFAULT_SDK/System/Library/Frameworks/SwiftUICore.framework/Versions/A/Modules/SwiftUICore.swiftmodule/arm64e-apple-macos.swiftinterface" 2>/dev/null; then
        for candidate in $(ls -d /Library/Developer/CommandLineTools/SDKs/MacOSX26.*.sdk /Library/Developer/CommandLineTools/SDKs/MacOSX15.*.sdk 2>/dev/null | sort -Vr); do
            if [ -d "$candidate" ]; then
                export SDKROOT="$candidate"
                break
            fi
        done
    fi
fi

BUILD_SYSTEM_ARGS=()
# SwiftTerm >= 1.12 ships Shaders.metal; SwiftPM's default swiftbuild backend invokes `metal`,
# which is absent from CommandLineTools or an Xcode install missing the Metal Toolchain component.
# Fall back to `--build-system native` when `metal` cannot actually run.
if ! xcrun metal --version >/dev/null 2>&1; then
    BUILD_SYSTEM_ARGS=(--build-system native)
fi

ARCH_ARGS=()
if [ "${UNIVERSAL:-0}" = "1" ]; then
    ARCH_ARGS=(--arch arm64 --arch x86_64)
elif [ -n "${ARCH:-}" ]; then
    case "$ARCH" in
        arm64|x86_64) ;;
        *) echo "error: ARCH must be arm64 or x86_64" >&2; exit 1 ;;
    esac
    ARCH_ARGS=(--arch "$ARCH")
fi

RELEASE_LINK_ARGS=()
if [ "$CONFIG" = "release" ]; then
    RELEASE_LINK_ARGS=(-Xlinker -exported_symbol -Xlinker _main)
fi

swift build ${BUILD_SYSTEM_ARGS[@]+"${BUILD_SYSTEM_ARGS[@]}"} -c "$CONFIG" --product "$PRODUCT" ${ARCH_ARGS[@]+"${ARCH_ARGS[@]}"} ${RELEASE_LINK_ARGS[@]+"${RELEASE_LINK_ARGS[@]}"}
if [ "$EDITION" = direct ]; then
    swift build ${BUILD_SYSTEM_ARGS[@]+"${BUILD_SYSTEM_ARGS[@]}"} -c "$CONFIG" --product dif-cli ${ARCH_ARGS[@]+"${ARCH_ARGS[@]}"}
fi
BIN_DIR="$(swift build ${BUILD_SYSTEM_ARGS[@]+"${BUILD_SYSTEM_ARGS[@]}"} -c "$CONFIG" --product "$PRODUCT" ${ARCH_ARGS[@]+"${ARCH_ARGS[@]}"} --show-bin-path)"

REUSE_BUNDLE=0
if [ "$INCREMENTAL" = "1" ] && [ -d "$APP/Contents/MacOS" ] && [ -f "$APP/Contents/Info.plist" ]; then
    REUSE_BUNDLE=1
fi
if [ "$REUSE_BUNDLE" = "0" ]; then
    rm -rf "$APP"
fi
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
rm -f "$APP/Contents/MacOS/$NAME"
cp "$BIN_DIR/$PRODUCT" "$APP/Contents/MacOS/$NAME"
# Back-deployment libraries come from the system; the toolchain's own folder means nothing on another Mac.
while IFS= read -r rpath; do
    case "$rpath" in
        /usr/lib/swift|@loader_path|@executable_path/*) ;;
        *) install_name_tool -delete_rpath "$rpath" "$APP/Contents/MacOS/$NAME" ;;
    esac
# (A universal binary lists each path once per architecture; one delete removes it from all of them.)
done < <(otool -l "$APP/Contents/MacOS/$NAME" | awk '/LC_RPATH/ { getline; getline; print $2 }' | sort -u)
# Symbols stay beside the app, not in it: the dSYM turns crash reports back into function names, and the stripped
# binary is about half the size (7.3 → 3.4 MB on arm64). STRIP=0 keeps them in, e.g. to profile a local build.
DSYM="$OUTPUT_DIR/$NAME.app.dSYM"
if [ "$STRIP" = "1" ]; then
    rm -rf "$DSYM"
    dsymutil "$APP/Contents/MacOS/$NAME" -o "$DSYM" >/dev/null || echo "warning: no dSYM for $PRODUCT; crash reports will show addresses only" >&2
    strip -rSTx "$APP/Contents/MacOS/$NAME"
elif [ "$REUSE_BUNDLE" = "0" ]; then
    rm -rf "$DSYM"
fi
SPARKLE_COPIED=0
if [ "$EDITION" = direct ]; then
    if [ "$REUSE_BUNDLE" = "0" ] || [ ! -d "$APP/Contents/Frameworks/Sparkle.framework" ] || [ -d "$APP/Contents/Frameworks/Sparkle.framework/Versions/B/Headers" ]; then
        mkdir -p "$APP/Contents/Frameworks"
        rm -rf "$APP/Contents/Frameworks/Sparkle.framework"
        ditto "$BIN_DIR/Sparkle.framework" "$APP/Contents/Frameworks/Sparkle.framework"
        SPARKLE_VER="$APP/Contents/Frameworks/Sparkle.framework/Versions/B"
        if [ "${UNIVERSAL:-0}" != "1" ]; then
            TARGET_ARCH="${ARCH:-$(uname -m)}"
            for sp_bin in \
                "$SPARKLE_VER/Sparkle" \
                "$SPARKLE_VER/Autoupdate" \
                "$SPARKLE_VER/Updater.app/Contents/MacOS/Updater" \
                "$SPARKLE_VER/XPCServices/Downloader.xpc/Contents/MacOS/Downloader" \
                "$SPARKLE_VER/XPCServices/Installer.xpc/Contents/MacOS/Installer"; do
                if [ -f "$sp_bin" ] && lipo -archs "$sp_bin" 2>/dev/null | grep -qw "$TARGET_ARCH" && [ "$(lipo -archs "$sp_bin" | wc -w)" -gt 1 ]; then
                    lipo -thin "$TARGET_ARCH" "$sp_bin" -output "${sp_bin}.thin"
                    mv "${sp_bin}.thin" "$sp_bin"
                fi
            done
        fi
        # Remove build-time headers/modulemaps unused at runtime.
        rm -rf "$SPARKLE_VER/Headers" "$SPARKLE_VER/PrivateHeaders" "$SPARKLE_VER/Modules"
        rm -f "$APP/Contents/Frameworks/Sparkle.framework/Headers" \
              "$APP/Contents/Frameworks/Sparkle.framework/PrivateHeaders" \
              "$APP/Contents/Frameworks/Sparkle.framework/Modules"
        # Keep only localizations used by DiffCode (English via Base.lproj + Chinese variants).
        find "$SPARKLE_VER/Resources" -maxdepth 1 -name '*.lproj' \
            ! -name 'Base.lproj' ! -name 'zh_CN.lproj' ! -name 'zh_TW.lproj' ! -name 'zh_HK.lproj' -exec rm -rf {} +
        SPARKLE_COPIED=1
    fi
fi
# Third-party notices: the MIT licenses of SwiftTerm and Sparkle ask for their text to go with every copy. Taken from
# the resolved packages, so they always match the versions linked in; the About panel shows them (Acknowledgements).
# No license, no build: an app without them must not ship.
LICENSES="$APP/Contents/Resources/Licenses"
if [ "$REUSE_BUNDLE" = "0" ] || [ ! -s "$LICENSES/SwiftTerm.txt" ] || { [ "$EDITION" = direct ] && [ ! -s "$LICENSES/Sparkle.txt" ]; }; then
    mkdir -p "$LICENSES"
    copy_license() {
        [ -s "$2" ] || { echo "error: the license of $1 is missing ($2); run 'swift package resolve'" >&2; exit 1; }
        cp "$2" "$LICENSES/$1.txt"
    }
    copy_license SwiftTerm "$ROOT/.build/checkouts/SwiftTerm/LICENSE"
    if [ "$EDITION" = direct ]; then
        copy_license Sparkle "$ROOT/.build/artifacts/sparkle/Sparkle/LICENSE"
    fi
fi
# The `dif` command links into /usr/local/bin, which the App Store edition can neither do nor offer.
if [ "$EDITION" = direct ]; then
    cp "$ROOT/Scripts/dif" "$APP/Contents/Resources/dif"
    chmod +x "$APP/Contents/Resources/dif"
    rm -f "$APP/Contents/Resources/dif-cli"
    cp "$BIN_DIR/dif-cli" "$APP/Contents/Resources/dif-cli"
    while IFS= read -r rpath; do
        case "$rpath" in
            /usr/lib/swift|@loader_path|@executable_path/*) ;;
            *) install_name_tool -delete_rpath "$rpath" "$APP/Contents/Resources/dif-cli" ;;
        esac
    done < <(otool -l "$APP/Contents/Resources/dif-cli" | awk '/LC_RPATH/ { getline; getline; print $2 }' | sort -u)
    if [ "$STRIP" = "1" ]; then
        strip -rSTx "$APP/Contents/Resources/dif-cli"
    fi
    chmod +x "$APP/Contents/Resources/dif-cli"
fi

CACHED_ICON="$ROOT/.build/AppIcon.icns"
if [ ! -s "$CACHED_ICON" ] || [ "$ROOT/Scripts/make-icon.swift" -nt "$CACHED_ICON" ] || [ "$ROOT/Scripts/optimize-icns.py" -nt "$CACHED_ICON" ]; then
    mkdir -p "$ROOT/.build"
    ICONSET="$(mktemp -d)/AppIcon.iconset"
    swift "$ROOT/Scripts/make-icon.swift" "$ICONSET"
    iconutil -c icns "$ICONSET" -o "$CACHED_ICON"
    rm -rf "$(dirname "$ICONSET")"
    if command -v python3 >/dev/null 2>&1 && [ -f "$ROOT/Scripts/optimize-icns.py" ]; then
        python3 "$ROOT/Scripts/optimize-icns.py" "$CACHED_ICON"
    fi
fi
if [ "$REUSE_BUNDLE" = "0" ] || [ ! -s "$APP/Contents/Resources/AppIcon.icns" ] || [ "$CACHED_ICON" -nt "$APP/Contents/Resources/AppIcon.icns" ]; then
    cp "$CACHED_ICON" "$APP/Contents/Resources/AppIcon.icns"
fi

# A smaller heap for the app's own process (see AppEnvironment.ownProcessOnlyKeys; git and the terminal do not get
# it): measured on a 4,800-file repository, 30 instead of 38 MB at launch and 49 instead of 74 MB after browsing the
# Log, the graph and a search, for about 2 ms more to open a 7,700-line diff. LaunchServices applies it, so it holds
# for Finder, the Dock, `open` and the `dif` command, not for the binary run directly.
EXTRA_KEYS="    <key>LSEnvironment</key><dict><key>MallocSpaceEfficient</key><string>1</string></dict>
"
if [ "$EDITION" = direct ]; then
    EXTRA_KEYS+="    <key>NSLocalNetworkUsageDescription</key><string>DiffCode uses the local network for optional T3 Connect mobile pairing.</string>
    <key>NSBonjourServices</key><array><string>_t3connect._tcp</string><string>_http._tcp</string></array>
    <key>NSScreenCaptureUsageDescription</key><string>DiffCode uses screen capture when you attach a screenshot to an AI agent prompt.</string>
"
fi
# Keys that only one edition has.
if [ -n "$FEED_URL" ] && [ -n "$PUBLIC_KEY" ]; then
    EXTRA_KEYS+="    <key>SUFeedURL</key><string>$FEED_URL</string>
    <key>SUPublicEDKey</key><string>$PUBLIC_KEY</string>
"
fi
if [ "$EDITION" = appstore ]; then
    # What Xcode records about the build; App Store Connect checks the SDK and toolchain from these.
    SDK_VERSION="$(xcrun --sdk macosx --show-sdk-version)"
    SDK_BUILD="$(xcrun --sdk macosx --show-sdk-build-version)"
    XCODE_VERSION="$(xcodebuild -version | awk '/^Xcode/ { print $2 }')"
    XCODE_BUILD="$(xcodebuild -version | awk '/^Build version/ { print $3 }')"
    XCODE_NUMBER="$(printf '%s' "$XCODE_VERSION" | awk -F. '{ printf "%02d%d%d", $1, $2, $3 }')"
    EXTRA_KEYS+="    <key>ITSAppUsesNonExemptEncryption</key><false/>
    <key>CFBundleSupportedPlatforms</key><array><string>MacOSX</string></array>
    <key>DTPlatformName</key><string>macosx</string>
    <key>DTPlatformVersion</key><string>$SDK_VERSION</string>
    <key>DTPlatformBuild</key><string>$SDK_BUILD</string>
    <key>DTSDKName</key><string>macosx$SDK_VERSION</string>
    <key>DTSDKBuild</key><string>$SDK_BUILD</string>
    <key>DTXcode</key><string>$XCODE_NUMBER</string>
    <key>DTXcodeBuild</key><string>$XCODE_BUILD</string>
    <key>DTCompiler</key><string>com.apple.compilers.llvm.clang.1_0</string>
    <key>BuildMachineOSBuild</key><string>$(sw_vers -buildVersion)</string>
"
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>$NAME</string>
    <key>CFBundleDisplayName</key><string>$NAME</string>
    <key>CFBundleExecutable</key><string>$NAME</string>
    <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$BUILD</string>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleLocalizations</key><array><string>en</string><string>zh-Hans</string></array>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
    <key>NSHumanReadableCopyright</key><string>© $(date +%Y) DiffCode</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>NSSupportsAutomaticGraphicsSwitching</key><true/>
$EXTRA_KEYS    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key><string>Folder</string>
            <key>CFBundleTypeRole</key><string>Viewer</string>
            <key>LSHandlerRank</key><string>Alternate</string>
            <key>LSItemContentTypes</key><array><string>public.folder</string></array>
        </dict>
    </array>
    <key>CFBundleURLTypes</key>
    <array>
        <dict>
            <key>CFBundleURLName</key><string>$BUNDLE_ID</string>
            <key>CFBundleURLSchemes</key>
            <array>
                <string>diffcode</string>
            </array>
        </dict>
    </array>
</dict>
</plist>
PLIST
plutil -lint -s "$APP/Contents/Info.plist"

if [ -n "$PROVISIONING_PROFILE" ]; then
    cp "$PROVISIONING_PROFILE" "$APP/Contents/embedded.provisionprofile"
fi

# Signing, inside out. Never --deep: it would sign Sparkle's helpers with the app's entitlements.
SIGN_ARGS=(--force --sign "$SIGN_IDENTITY")
if [ -n "$SIGN_KEYCHAIN" ] && [ "$SIGN_IDENTITY" != "-" ]; then
    SIGN_ARGS+=(--keychain "$SIGN_KEYCHAIN")
fi
if [ "$HARDENED_RUNTIME" = "1" ]; then
    SIGN_ARGS+=(--options runtime --timestamp)
fi
SPARKLE_NEEDS_RESIGN=0
if [ "$EDITION" = direct ] && { [ "$REUSE_BUNDLE" = "0" ] || [ "$SPARKLE_COPIED" = "1" ]; }; then
    SPARKLE_NEEDS_RESIGN=1
elif [ "$EDITION" = direct ] && [ -d "$APP/Contents/Frameworks/Sparkle.framework" ]; then
    if [ "$SIGN_IDENTITY" = "-" ]; then
        if codesign -dvv "$APP/Contents/Frameworks/Sparkle.framework" 2>&1 | grep '^Authority=' >/dev/null; then
            SPARKLE_NEEDS_RESIGN=1
        fi
    elif [[ "$SIGN_IDENTITY" =~ ^[0-9A-Fa-f]{40}$ ]]; then
        CURRENT_SPARKLE_HASH="$(codesign -d -r- "$APP/Contents/Frameworks/Sparkle.framework" 2>&1 | sed -nE 's/.*certificate leaf = H"([0-9A-Fa-f]{40})".*/\1/p')"
        if [ "$(printf '%s' "$CURRENT_SPARKLE_HASH" | tr '[:upper:]' '[:lower:]')" != "$(printf '%s' "$SIGN_IDENTITY" | tr '[:upper:]' '[:lower:]')" ]; then
            SPARKLE_NEEDS_RESIGN=1
        fi
    else
        CURRENT_SPARKLE_AUTH="$(codesign -dvv "$APP/Contents/Frameworks/Sparkle.framework" 2>&1 | awk -F= '!found && /^Authority=/{print $2; found = 1}')"
        if [ "$CURRENT_SPARKLE_AUTH" != "$SIGN_IDENTITY" ]; then
            SPARKLE_NEEDS_RESIGN=1
        fi
    fi
fi
if [ "$SPARKLE_NEEDS_RESIGN" = "1" ]; then
    SPARKLE="$APP/Contents/Frameworks/Sparkle.framework/Versions/B"
    codesign "${SIGN_ARGS[@]}" "$SPARKLE/XPCServices/Installer.xpc"
    codesign "${SIGN_ARGS[@]}" --preserve-metadata=entitlements "$SPARKLE/XPCServices/Downloader.xpc"
    codesign "${SIGN_ARGS[@]}" "$SPARKLE/Autoupdate"
    codesign "${SIGN_ARGS[@]}" "$SPARKLE/Updater.app"
    codesign "${SIGN_ARGS[@]}" "$APP/Contents/Frameworks/Sparkle.framework"
fi
if [ "$EDITION" = direct ] && [ -f "$APP/Contents/Resources/dif-cli" ]; then
    codesign "${SIGN_ARGS[@]}" "$APP/Contents/Resources/dif-cli"
fi
APP_SIGN_ARGS=("${SIGN_ARGS[@]}")
if [ -n "$ENTITLEMENTS" ]; then
    EXPANDED="$(mktemp -t dif-entitlements)"
    sed "s|\$(PRODUCT_BUNDLE_IDENTIFIER)|$BUNDLE_ID|g" "$ENTITLEMENTS" > "$EXPANDED"
    APP_SIGN_ARGS+=(--entitlements "$EXPANDED")
fi
codesign "${APP_SIGN_ARGS[@]}" "$APP"
[ -n "$ENTITLEMENTS" ] && rm -f "$EXPANDED"
if [ "$REUSE_BUNDLE" = "0" ] || [ "$CONFIG" = "release" ]; then
    codesign --verify --deep --strict "$APP"
fi

echo "Built $APP ($EDITION/$CONFIG, $VERSION ($BUILD), $(du -sh "$APP" | cut -f1))"

if [ "$INSTALL" = "1" ]; then
    [ "$EDITION" = direct ] || { echo "error: --install is for the direct download" >&2; exit 1; }
    if [ "$INCREMENTAL" = "1" ] && [ -d "/Applications/$NAME.app" ]; then
        rsync -a --delete "$APP/" "/Applications/$NAME.app/"
    else
        rm -rf "/Applications/$NAME.app"
        cp -R "$APP" "/Applications/$NAME.app"
    fi
    echo "Installed /Applications/$NAME.app"
    LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
    if [ -x "$LSREGISTER" ]; then
        "$LSREGISTER" -u "$APP" >/dev/null 2>&1 || true
        "$LSREGISTER" -f "/Applications/$NAME.app" >/dev/null 2>&1 || true
    fi
    # The app was called Dif before; a copy under the old name has the same identifier and would compete with this one.
    [ -d "/Applications/Dif.app" ] && echo "note: /Applications/Dif.app is the same app under its old name; delete it."
    INSTALL_BIN_DIR="${DIF_BIN_DIR:-/usr/local/bin}"
    DIF_TARGET="/Applications/$NAME.app/Contents/Resources/dif"
    DIF_LINK="$INSTALL_BIN_DIR/dif"
    if [ -L "$DIF_LINK" ] && [ "$(readlink "$DIF_LINK")" = "$DIF_TARGET" ]; then
        echo "Skipped $DIF_LINK (already linked)"
    elif [ -w "$INSTALL_BIN_DIR" ] || mkdir -p "$INSTALL_BIN_DIR" 2>/dev/null; then
        ln -sf "$DIF_TARGET" "$DIF_LINK"
        echo "Linked $DIF_LINK"
    else
        echo "To get the \`dif\` command:  sudo ln -sf $DIF_TARGET $DIF_LINK"
    fi
fi
