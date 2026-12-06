#!/bin/sh
# Regenerates the Mac app's icons from the owner's logo files (logo/*.svg). Run it after the logo
# changes and commit the output; the app build only copies it. Needs librsvg (`brew install librsvg`).
#   apps/macos/Resources/AppIcon.icns           the mark on Markha blue, on Apple's macOS icon grid
#   apps/macos/Resources/MenuBarLogo.pdf        menu bar icon (template: macOS tints it)
#   apps/macos/Resources/MenuBarAttention.pdf   menu bar icon while something needs the person
set -eu
root="$(cd "$(dirname "$0")/.." && pwd)"
logo="$root/logo"
res="$root/apps/macos/Resources"
command -v rsvg-convert >/dev/null || { echo "needs rsvg-convert: brew install librsvg" >&2; exit 1; }

rsvg-convert -f pdf "$logo/logotype.svg" -o "$res/MenuBarLogo.pdf"
rsvg-convert -f pdf "$logo/attention.svg" -o "$res/MenuBarAttention.pdf"

# Icon colours carried over from v1's icon. The grid: a 1024 canvas, the body 824 square at 100
# with a 185 corner; the mark (2293 x 1487) 640 wide, centred on the body.
blue="#1C7EF5"
mark="#D6EBFF"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
paths="$(grep '<path' "$logo/logotype.svg" | sed "s/fill=\"#222222\"/fill=\"$mark\"/")"
cat > "$tmp/icon.svg" <<EOF
<svg width="1024" height="1024" viewBox="0 0 1024 1024" xmlns="http://www.w3.org/2000/svg">
<rect x="100" y="100" width="824" height="824" rx="185" fill="$blue"/>
<g transform="translate(192 304.5) scale(0.27911)">
$paths
</g>
</svg>
EOF

set_dir="$tmp/AppIcon.iconset"
mkdir "$set_dir"
for size in 16 32 128 256 512; do
  rsvg-convert -w "$size" -h "$size" "$tmp/icon.svg" -o "$set_dir/icon_${size}x${size}.png"
  double=$((size * 2))
  rsvg-convert -w "$double" -h "$double" "$tmp/icon.svg" -o "$set_dir/icon_${size}x${size}@2x.png"
done
iconutil -c icns "$set_dir" -o "$res/AppIcon.icns"
echo "icons written to $res"
