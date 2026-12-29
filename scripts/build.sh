#!/bin/bash
# Local build; no account, provisioning profile, or model credential required.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ -z "${ORVLET_RUN_DIR:-}" ]]; then
  exec python3 scripts/build_workspace.py "$PWD/scripts/build.sh" "$@"
fi
if [[ "${ORVLET_BUILD_SLOT:-}" != "$ORVLET_RUN_DIR" ]]; then
  exec python3 scripts/build_workspace.py --locked "$PWD/scripts/build.sh" "$@"
fi
configuration="${1:-Release}"
variant="${2:-}"
usage='Usage: scripts/build.sh [Debug|Release] [--experiment|--system-browser]'
case "$configuration" in Debug|Release) ;; *) echo "$usage" >&2; exit 2 ;; esac
build_settings=(CODE_SIGNING_ALLOWED=NO)
signing_entitlements=Orvlet/Orvlet.entitlements
webkit_version=1.16.0
case "$variant" in
  '')
    output_app=dist/Ferrila-WebKit.app
    build_settings+=('EXCLUDED_SOURCE_FILE_NAMES=$(inherited) trace-lab.js')
    ;;
  --experiment)
    output_app='dist/Ferrila 实验版.app'
    build_settings+=("PRODUCT_BUNDLE_IDENTIFIER=app.orvlet.desktop.experiment"
                     'OTHER_SWIFT_FLAGS=$(inherited) -DFERRILA_JAMENDO -DFERRILA_TRACELAB'
                     "INFOPLIST_KEY_CFBundleDisplayName=Ferrila 实验版"
                     "CURRENT_PROJECT_VERSION=14")
    ;;
  --system-browser)
    # Direct local distribution: launching an installed browser cannot inherit App Sandbox.
    # Keep the standard sandboxed build and Chromium's own renderer sandbox unchanged.
    signing_entitlements=Orvlet/OrvletBrowserHost.entitlements
    build_settings=(CODE_SIGNING_ALLOWED=NO ENABLE_APP_SANDBOX=NO "CODE_SIGN_ENTITLEMENTS=$signing_entitlements")
    output_app=dist/Ferrila-Browser.app
    ;;
  *) echo "$usage" >&2; exit 2 ;;
esac
if [[ "${FERRILA_INCLUDE_JAMENDO_CLIENT:-0}" == 1 && "$variant" != --experiment ]]; then
  echo "A bundled Jamendo client is only available in a private experiment build." >&2
  exit 2
fi
if [[ "$variant" != --system-browser ]]; then
  build_settings+=("MARKETING_VERSION=$webkit_version")
  python3 scripts/webkit_editions.py
fi
python3 scripts/credential_check.py
if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app/Contents/Developer ]]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
build_root="${ORVLET_DERIVED_DATA:-$ORVLET_RUN_DIR/webkit}"
if [[ -z "$variant" ]]; then
  python3 scripts/webkit_updates.py prepare
  build_settings+=("FRAMEWORK_SEARCH_PATHS=\$(inherited) $PWD/.local/dependencies/sparkle-2.11.0"
                   "CURRENT_PROJECT_VERSION=114")
  # Empty for a stable release. Beta and stable share a single increasing build number.
  beta_number=3
fi
# Release's whole-module compiler can otherwise use every CPU inside a single job.
xcodebuild -jobs 4 SWIFT_USE_PARALLEL_WHOLE_MODULE_OPTIMIZATION=NO \
  -project Orvlet.xcodeproj -scheme Orvlet \
  -configuration "$configuration" -destination 'platform=macOS' \
  -derivedDataPath "$build_root" "${build_settings[@]}" build
if [[ "$variant" != --system-browser ]]; then
  runtime_identity=-
  if [[ "$configuration" == Release ]]; then runtime_identity="$(python3 scripts/release_signing.py)"; fi
  product="$build_root/Build/Products/$configuration/Ferrila.app"
  python3 scripts/webkit_editions.py --prepare-privacy "$product"
  python3 scripts/bundle_python.py "$product" "$configuration" "$runtime_identity"
  if [[ "$variant" == --experiment ]]; then
    /usr/libexec/PlistBuddy -c 'Set :CFBundleName Ferrila 实验版' "$product/Contents/Info.plist"
    if [[ "${FERRILA_INCLUDE_JAMENDO_CLIENT:-0}" == 1 ]]; then
      python3 scripts/experiment_jamendo.py "$product"
    fi
  else
    signing_entitlements="$ORVLET_RUN_DIR/Ferrila-WebKit.entitlements"
    python3 scripts/webkit_updates.py embed "$product" "$runtime_identity" "$signing_entitlements" "$beta_number"
  fi
fi
if [[ "$configuration" == Debug && -z "${ORVLET_DERIVED_DATA:-}" ]]; then
  product=Build/Products/Debug/Ferrila.app
  debug_app=".build/$product"
  if [[ "$variant" == --experiment ]]; then debug_app=".build/Build/Products/Debug/Ferrila 实验版.app"; fi
  python3 scripts/build_workspace.py --keep-debug "$build_root/$product" "$debug_app"
elif [[ "$configuration" == Release ]]; then
  signing_identity="$(python3 scripts/release_signing.py)"
  mkdir -p dist
  product="$build_root/Build/Products/Release/Ferrila.app"
  if [[ "$variant" != --system-browser ]]; then
    bash scripts/build_selection_service.sh "$product" "$signing_identity"
    bash scripts/build_program_service.sh "$product" "$signing_identity"
  fi
  python3 scripts/credential_check.py --bundle "$product"
  codesign --force --sign "$signing_identity" --entitlements "$signing_entitlements" "$product"
  codesign --verify --deep --strict "$product"
  if [[ "$variant" != --system-browser ]]; then
    python3 Tests/check_card_release.py --candidate-app "$product"
    if [[ -d "$output_app" ]]; then
      python3 scripts/app_backup.py ${variant:+"$variant"} "$output_app"
    fi
    python3 scripts/build_workspace.py --keep-debug "$product" "$output_app"
  else
    ditto "$product" "$output_app"
  fi
  codesign --verify --deep --strict "$output_app"
  echo "Local app: $output_app (locally signed; not notarized)"
fi
