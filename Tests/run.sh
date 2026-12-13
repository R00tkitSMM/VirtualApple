#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"

if (( $# > 1 )) || [[ -n "${1:-}" && "$1" != --boot ]]; then
    echo "Usage: Tests/run.sh [--boot]" >&2
    exit 2
fi

work=$(mktemp -d /private/tmp/VirtualAppleTests.XXXXXXXX)
trap 'rm -rf "$work"' EXIT
compiler=(xcrun swiftc -parse-as-library -target arm64-apple-macos26.0 -swift-version 5)
model=(VirtualApple/{SharedFolder,ConcurrencyShims,VirtualMachine,BootSettings}.swift)

for name in SharedFolderTests MachineTests BootSettingsTests SharingDeviceTests; do
    sources=("${model[@]}")
    if [[ "$name" == SharedFolderTests ]]; then
        sources=(VirtualApple/SharedFolder.swift)
    fi
    "${compiler[@]}" "${sources[@]}" "Tests/$name.swift" -o "$work/$name"
    if [[ "$name" == SharingDeviceTests ]]; then
        echo '{"com.apple.security.virtualization":true}' | plutil -convert xml1 -o "$work/test.entitlements" -
        codesign --force --sign - --entitlements "$work/test.entitlements" "$work/$name"
    fi
    TMPDIR="$work/" CFFIXED_USER_HOME="$work" "$work/$name"
done

# Use separate app identities so these tests never touch VirtualApple's preferences.
make_test_app() {
    local name="$1" identifier="$2" info="$work/$1.app/Contents/Info.plist"
    mkdir -p "$work/$name.app/Contents/MacOS"
    plutil -create xml1 "$info"
    plutil -insert CFBundleIdentifier -string "$identifier" "$info"
    plutil -insert CFBundleExecutable -string "$name" "$info"
    plutil -insert CFBundlePackageType -string APPL "$info"
}

make_test_app LibraryTests "org.virtualapple.LibraryTests.$(uuidgen)"
app="$work/LibraryTests.app"
sources=(VirtualApple/*.swift)
"${compiler[@]}" "${sources[@]:#VirtualApple/main.swift}" Tests/LibraryTests.swift -o "$app/Contents/MacOS/LibraryTests"
codesign --force --sign - "$app"
"$app/Contents/MacOS/LibraryTests"

if [[ "${1:-}" == --boot ]]; then
    make_test_app SandboxSharingTests org.virtualapple.SandboxSharingTests
    app="$work/SandboxSharingTests.app"
    "${compiler[@]}" "${model[@]}" Tests/SandboxSharingTests.swift -o "$app/Contents/MacOS/SandboxSharingTests"
    codesign --force --sign - --entitlements VirtualApple/VirtualApple.entitlements "$app"
    mkdir "$work/External"
    "$app/Contents/MacOS/SandboxSharingTests" "$work/External"
fi
