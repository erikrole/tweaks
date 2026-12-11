#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

PROJECT="Tweaks.xcodeproj"
SCHEME="Tweaks"
CONFIGURATION="Release"
REPOSITORY="erikrole/tweaks"
PACKAGES_PATH="$ROOT_DIR/build/release-packages"
SPARKLE_BIN="$PACKAGES_PATH/artifacts/sparkle/Sparkle/bin"
MODE="${1:---stage}"
case "$MODE:$#:${2:-}" in
    --stage:0:|--stage:1:|--notarize:1:|--preflight:2:?*) ;;
    *) echo "usage: $0 [--stage | --notarize | --preflight APP]" >&2; exit 2 ;;
esac

require_command() {
    command -v "$1" >/dev/null 2>&1 || {
        echo "Missing required command: $1" >&2
        exit 1
    }
}

resolve_sparkle_tools() {
    xcodebuild -resolvePackageDependencies -project "$PROJECT" -scheme "$SCHEME" \
        -clonedSourcePackagesDirPath "$PACKAGES_PATH" -onlyUsePackageVersionsFromResolvedFile
    if [[ ! -x "$SPARKLE_BIN/generate_keys" || ! -x "$SPARKLE_BIN/sign_update" ]]; then
        echo "Sparkle signing tools are missing from $SPARKLE_BIN." >&2
        exit 1
    fi
}

check_sparkle_key() {
    local app_key keychain_key
    app_key="$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' "$1/Contents/Info.plist")"
    keychain_key="$("$SPARKLE_BIN/generate_keys" -p)"
    if [[ -z "$app_key" || "$app_key" != "$keychain_key" ]]; then
        echo "Built app's SUPublicEDKey does not match the Sparkle key in the login Keychain." >&2
        exit 1
    fi
    echo "Sparkle public key matches the login Keychain."
}

if [[ "$MODE" == "--preflight" ]]; then
    require_command xcodebuild
    resolve_sparkle_tools
    check_sparkle_key "$2"
    exit 0
fi

for command in xcodegen xcodebuild security codesign ditto xcrun shasum lipo git python3 spctl tar; do
    require_command "$command"
done

TEAM_ID="${TEAM_ID:-}"
if [[ -z "$TEAM_ID" ]]; then
    echo "TEAM_ID is required for Developer ID distribution." >&2
    exit 2
fi

DEVELOPER_IDENTITY="${DEVELOPER_IDENTITY:-}"
if [[ -z "$DEVELOPER_IDENTITY" ]]; then
    DEVELOPER_IDENTITY="$(security find-identity -v -p codesigning \
        | sed -n 's/.*"\(Developer ID Application: .*\)".*/\1/p' \
        | head -n 1)"
fi
if [[ -z "$DEVELOPER_IDENTITY" ]]; then
    echo "No Developer ID Application certificate is installed." >&2
    echo "Install one from the Apple Developer account before creating a release." >&2
    exit 2
fi

NOTARY_PROFILE="${NOTARY_PROFILE:-}"
ASC_PROFILE="${ASC_PROFILE:-}"
NOTARY_KEY_ID="${NOTARY_KEY_ID:-}"
NOTARY_ISSUER_ID="${NOTARY_ISSUER_ID:-}"
NOTARY_PRIVATE_KEY_PATH="${NOTARY_PRIVATE_KEY_PATH:-}"
if [[ "$MODE" == "--notarize" && -z "$ASC_PROFILE" && -z "$NOTARY_PROFILE" && ( -z "$NOTARY_KEY_ID" || -z "$NOTARY_ISSUER_ID" || -z "$NOTARY_PRIVATE_KEY_PATH" ) ]]; then
    echo "Provide ASC_PROFILE, NOTARY_PROFILE, or NOTARY_KEY_ID, NOTARY_ISSUER_ID, and NOTARY_PRIVATE_KEY_PATH." >&2
    exit 2
fi
if [[ "$MODE" == "--notarize" && -n "$ASC_PROFILE" ]]; then require_command asc; fi
if [[ "$MODE" == "--notarize" ]]; then
    RELEASE_NOTES_FILE="${RELEASE_NOTES_FILE:-}"
    if [[ ! -f "$RELEASE_NOTES_FILE" || ! -s "$RELEASE_NOTES_FILE" ]]; then
        echo "Set RELEASE_NOTES_FILE to a nonempty Markdown file with release notes." >&2
        exit 2
    fi
fi

xcodegen generate
if [[ -n "$(git status --porcelain)" ]]; then
    echo "Commit the reviewed source before creating release artifacts." >&2
    exit 1
fi
SOURCE_COMMIT="$(git rev-parse HEAD)"
if [[ "$MODE" == "--notarize" ]]; then resolve_sparkle_tools; fi
BUILD_SETTINGS="$(xcodebuild -project "$PROJECT" -scheme "$SCHEME" \
    -configuration "$CONFIGURATION" -clonedSourcePackagesDirPath "$PACKAGES_PATH" \
    -onlyUsePackageVersionsFromResolvedFile -showBuildSettings -json)"
read -r VERSION BUILD_NUMBER < <(python3 -c '
import json, sys
settings = next(item["buildSettings"] for item in json.load(sys.stdin) if item["target"] == "Tweaks")
print(settings["MARKETING_VERSION"], settings["CURRENT_PROJECT_VERSION"])
' <<< "$BUILD_SETTINGS")
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$BUILD_NUMBER" =~ ^[0-9]+$ ]] || {
    echo "Could not read the release version and build number." >&2
    exit 1
}
TAG="v$VERSION"

SUFFIX=""
if [[ "$MODE" == "--notarize" ]]; then SUFFIX="-notarized"; fi
OUTPUT_DIR="${OUTPUT_DIR:-$ROOT_DIR/.release/${VERSION}-${SOURCE_COMMIT:0:7}${SUFFIX}}"
mkdir -p "$OUTPUT_DIR"
OUTPUT_DIR="$(cd "$OUTPUT_DIR" && pwd -P)"
if [[ -n "$(ls -A "$OUTPUT_DIR")" ]]; then
    echo "Use an empty OUTPUT_DIR; existing release evidence will not be overwritten: $OUTPUT_DIR" >&2
    exit 2
fi
ARCHIVE_PATH="$OUTPUT_DIR/Tweaks.xcarchive"
EXPORT_PATH="$OUTPUT_DIR/Tweaks-export"

ZIP_PATH="$OUTPUT_DIR/Tweaks-${VERSION}-arm64.zip"
SHA_PATH="$ZIP_PATH.sha256"
NOTARY_ZIP="$OUTPUT_DIR/notarization-upload.zip"
NOTARY_RESULT="$OUTPUT_DIR/notarization.json"
APPCAST_PATH="$OUTPUT_DIR/appcast.xml"
NOTES_PATH="$OUTPUT_DIR/release-notes.md"
if [[ "$MODE" == "--notarize" ]]; then cp "$RELEASE_NOTES_FILE" "$NOTES_PATH"; fi

# Build an immutable committed snapshot, so edits or commits in the working
# checkout during the archive cannot make its provenance manifest inaccurate.
SOURCE_PATH="$OUTPUT_DIR/source"
mkdir "$SOURCE_PATH"
git archive --format=tar "$SOURCE_COMMIT" | tar -xf - -C "$SOURCE_PATH"
PROJECT="$SOURCE_PATH/Tweaks.xcodeproj"

xcodebuild archive \
    -project "$PROJECT" \
    -scheme "$SCHEME" \
    -configuration "$CONFIGURATION" \
    -destination "generic/platform=macOS" \
    -clonedSourcePackagesDirPath "$PACKAGES_PATH" \
    -onlyUsePackageVersionsFromResolvedFile \
    -archivePath "$ARCHIVE_PATH" \
    DEVELOPMENT_TEAM="$TEAM_ID" \
    CODE_SIGN_IDENTITY="$DEVELOPER_IDENTITY" \
    CODE_SIGN_STYLE=Manual \
    TWEAKS_SOURCE_REVISION="$SOURCE_COMMIT" \
    ENABLE_HARDENED_RUNTIME=YES \
    ARCHS=arm64

EXPORT_OPTIONS="$OUTPUT_DIR/ExportOptions.plist"
cat > "$EXPORT_OPTIONS" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key>
    <string>developer-id</string>
    <key>signingStyle</key>
    <string>manual</string>
    <key>signingCertificate</key>
    <string>Developer ID Application</string>
    <key>teamID</key>
    <string>${TEAM_ID}</string>
</dict>
</plist>
PLIST

xcodebuild -exportArchive \
    -archivePath "$ARCHIVE_PATH" \
    -exportPath "$EXPORT_PATH" \
    -exportOptionsPlist "$EXPORT_OPTIONS"

APP_PATH="$EXPORT_PATH/Tweaks.app"

test -d "$APP_PATH" || {
    echo "Export did not produce $APP_PATH" >&2
    exit 1
}

codesign --verify --deep --strict --verbose=2 "$APP_PATH"
SIGNING_DETAILS="$(codesign -dvvv "$APP_PATH" 2>&1)"
[[ "$SIGNING_DETAILS" == *"Authority=Developer ID Application"* ]] || {
    echo "Export is not signed with Developer ID Application: $DEVELOPER_IDENTITY" >&2
    exit 1
}
[[ "$SIGNING_DETAILS" == *"Timestamp="* ]] || {
    echo "Export does not contain a secure signing timestamp." >&2
    exit 1
}
[[ "$SIGNING_DETAILS" == *"TeamIdentifier=$TEAM_ID"* && "$SIGNING_DETAILS" == *"runtime"* ]] || {
    echo "Export has the wrong signing team or lacks Hardened Runtime." >&2
    exit 1
}

ARCHITECTURES="$(lipo -archs "$APP_PATH/Contents/MacOS/Tweaks")"
[[ "$ARCHITECTURES" == "arm64" ]] || {
    echo "Export contains unexpected architectures: $ARCHITECTURES" >&2
    exit 1
}

if [[ "$MODE" == "--notarize" ]]; then
    check_sparkle_key "$APP_PATH"
    ditto -c -k --keepParent "$APP_PATH" "$NOTARY_ZIP"
    if [[ -n "$ASC_PROFILE" ]]; then
        asc --profile "$ASC_PROFILE" notarization submit --file "$NOTARY_ZIP" --wait --output json > "$NOTARY_RESULT"
    elif [[ -n "$NOTARY_PROFILE" ]]; then
        xcrun notarytool submit "$NOTARY_ZIP" --keychain-profile "$NOTARY_PROFILE" --wait --output-format json > "$NOTARY_RESULT"
    else
        xcrun notarytool submit "$NOTARY_ZIP" \
            --key "$NOTARY_PRIVATE_KEY_PATH" \
            --key-id "$NOTARY_KEY_ID" \
            --issuer "$NOTARY_ISSUER_ID" \
            --wait --output-format json > "$NOTARY_RESULT"
    fi
    python3 -c '
import json, sys
result = json.load(open(sys.argv[1]))
status = result.get("status") or result.get("data", {}).get("attributes", {}).get("status")
if status != "Accepted":
    sys.exit("Notarization was not accepted; inspect " + sys.argv[1])
' "$NOTARY_RESULT"
    xcrun stapler staple "$APP_PATH"
    xcrun stapler validate "$APP_PATH"
fi
ditto -c -k --keepParent "$APP_PATH" "$ZIP_PATH"
(
    cd "$(dirname "$ZIP_PATH")"
    shasum -a 256 "$(basename "$ZIP_PATH")"
) > "$SHA_PATH"

# Verify the shipped ZIP after extraction, rather than relying on the export alone.
VERIFY_PATH="$OUTPUT_DIR/verification"
mkdir "$VERIFY_PATH"
ditto -x -k "$ZIP_PATH" "$VERIFY_PATH"
VERIFIED_APP="$VERIFY_PATH/Tweaks.app"
codesign --verify --deep --strict --verbose=2 "$VERIFIED_APP"
if [[ "$MODE" == "--notarize" ]]; then
    xcrun stapler validate "$VERIFIED_APP"
    spctl --assess --type execute --verbose=2 "$VERIFIED_APP"
fi
(
    cd "$OUTPUT_DIR"
    shasum -a 256 -c "$(basename "$SHA_PATH")"
)
python3 - "$SOURCE_COMMIT" "$VERSION" "$BUILD_NUMBER" "$TEAM_ID" "$OUTPUT_DIR" "$MODE" <<'PY'
import hashlib, json, pathlib, plistlib, subprocess, sys
source, version, build, team, directory, mode = sys.argv[1:]
root = pathlib.Path(directory)
with (root / "verification/Tweaks.app/Contents/Info.plist").open("rb") as file:
    info = plistlib.load(file)
assert info["CFBundleIdentifier"] == "com.erole.Tweaks"
assert info["CFBundleShortVersionString"] == version
assert info["CFBundleVersion"] == build
assert info["LSMinimumSystemVersion"] == "27.0"
assert info["TweaksSourceRevision"] == source
extension_root = root / "verification/Tweaks.app/Contents/PlugIns/TweaksFinderSync.appex"
with (extension_root / "Contents/Info.plist").open("rb") as file:
    extension = plistlib.load(file)
assert extension["CFBundleIdentifier"] == "com.erole.Tweaks.FinderSync"
assert extension["CFBundleShortVersionString"] == version
assert extension["CFBundleVersion"] == build
assert (extension_root / "Contents/Resources/TweaksMedia.bundle").is_dir()
binary = root / "verification/Tweaks.app/Contents/MacOS/Tweaks"
build_info = subprocess.check_output(["xcrun", "vtool", "-show-build", str(binary)], text=True)
assert any(line.split() == ["minos", "27.0"] for line in build_info.splitlines()), build_info
artifact = root / f"Tweaks-{version}-arm64.zip"
notarized = mode == "--notarize"
notary_id, notary_status = None, "Not submitted"
if notarized:
    notary = json.loads((root / "notarization.json").read_text())
    notary_id = notary.get("id") or notary.get("data", {}).get("id")
    notary_status = notary.get("status") or notary.get("data", {}).get("attributes", {}).get("status")
    assert notary_id and notary_status == "Accepted"
manifest = {
    "source_commit": source, "version": version, "build": build,
    "bundle_identifier": info["CFBundleIdentifier"], "minimum_macos": info["LSMinimumSystemVersion"],
    "architecture": "arm64", "team_id": team,
    "notarization": {"id": notary_id, "status": notary_status},
    "verification": {"signature": True, "stapled_ticket": notarized, "gatekeeper": True if notarized else None, "checksum": True},
    "artifact": {"name": artifact.name, "sha256": hashlib.sha256(artifact.read_bytes()).hexdigest()},
}
(root / "release-manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
PY

if [[ "$MODE" == "--notarize" ]]; then
    check_sparkle_key "$VERIFIED_APP"
    SIGNATURE="$("$SPARKLE_BIN/sign_update" -p "$ZIP_PATH")"
    "$SPARKLE_BIN/sign_update" --verify "$ZIP_PATH" "$SIGNATURE"
    python3 - "$REPOSITORY" "$TAG" "$ZIP_PATH" "$NOTES_PATH" "$APPCAST_PATH" "$SIGNATURE" <<'PY'
import json, pathlib, sys, xml.etree.ElementTree as ET

repo, tag, archive, notes, appcast, signature = sys.argv[1:]
archive, notes, appcast = map(pathlib.Path, (archive, notes, appcast))
manifest = json.loads((appcast.parent / "release-manifest.json").read_text())
version, build = manifest["version"], manifest["build"]
sparkle = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ET.register_namespace("sparkle", sparkle)
rss = ET.Element("rss", {"version": "2.0"})
channel = ET.SubElement(rss, "channel")
ET.SubElement(channel, "title").text = "Tweaks Updates"
ET.SubElement(channel, "link").text = f"https://github.com/{repo}/releases"
ET.SubElement(channel, "description").text = "Release notes and downloads for Tweaks."
item = ET.SubElement(channel, "item")
ET.SubElement(item, "title").text = f"Tweaks {version}"
ET.SubElement(item, f"{{{sparkle}}}version").text = build
ET.SubElement(item, f"{{{sparkle}}}shortVersionString").text = version
ET.SubElement(item, f"{{{sparkle}}}minimumSystemVersion").text = manifest["minimum_macos"]
ET.SubElement(item, "description", {f"{{{sparkle}}}format": "markdown"}).text = notes.read_text(encoding="utf-8")
ET.SubElement(item, "enclosure", {
    "url": f"https://github.com/{repo}/releases/download/{tag}/{archive.name}",
    "length": str(archive.stat().st_size),
    "type": "application/octet-stream",
    f"{{{sparkle}}}edSignature": signature,
})
ET.indent(rss)
xml = ET.tostring(rss, encoding="utf-8", xml_declaration=True)
ET.fromstring(xml)
appcast.write_bytes(xml + b"\n")
PY
fi

echo "Release artifacts:"
echo "  $ZIP_PATH"
echo "  $SHA_PATH"
echo "  $OUTPUT_DIR/release-manifest.json"
if [[ "$MODE" == "--stage" ]]; then
    echo "Signed local candidate only; notarization has not been submitted."
else
    echo "  $APPCAST_PATH"
fi
echo "Prepared from $SOURCE_COMMIT; GitHub publication is a separate step."
