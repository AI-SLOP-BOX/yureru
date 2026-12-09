#!/bin/bash
set -euo pipefail

# Release is currently arm64-only (see Flutter-Release.xcconfig). Some bundled
# plugin frameworks are universal binaries, so remove slices that the app
# itself cannot run. Keep this driven by ARCHS so future universal builds are
# left intact.
if [[ "${CONFIGURATION:-}" != "Release" ]]; then
  exit 0
fi

frameworks_dir="${TARGET_BUILD_DIR:?}/${FULL_PRODUCT_NAME:?}/Contents/Frameworks"
[[ -d "$frameworks_dir" ]] || exit 0

while IFS= read -r -d '' binary; do
  architectures=$(lipo -archs "$binary" 2>/dev/null) || continue
  for architecture in $architectures; do
    case " ${ARCHS:-} " in
      *" $architecture "*) ;;
      *)
        temporary="$binary.thin"
        mode=$(stat -f '%Lp' "$binary")
        lipo -remove "$architecture" "$binary" -output "$temporary"
        chmod "$mode" "$temporary"
        mv "$temporary" "$binary"
        ;;
    esac
  done
done < <(find "$frameworks_dir" -type f -print0)
