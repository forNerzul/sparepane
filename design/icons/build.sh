#!/bin/bash
# Regenerates every Sparepane icon asset from src/mark.part (the single design source).
# Tools: bash, sed, swiftc (render via AppKit SVG), sips, iconutil. Nothing to install.
set -euo pipefail
cd "$(dirname "$0")"
OUT=.   # outputs live next to this script
BIN="$(mktemp -d)"; trap 'rm -rf "$BIN"' EXIT
swiftc -O src/render.swift -o "$BIN/render"
swiftc -O src/preview.swift -o "$BIN/preview"
render() { "$BIN/render" "$@"; }   # svg out w h

# mark <MAC> <MACSCREEN> <TABLET> <CUT> <STAND-opacity>
mark() { sed -e "s|@MAC@|$1|g" -e "s|@MACSCREEN@|$2|g" -e "s|@TABLET@|$3|g" -e "s|@CUT@|$4|g" -e "s|@STAND@|$5|g" src/mark.part; }
svg() { # svg <viewBox size> ; body on stdin
  printf '<svg xmlns="http://www.w3.org/2000/svg" width="%s" height="%s" viewBox="0 0 %s %s">\n' "$1" "$1" "$1" "$1"; cat; echo '</svg>'; }

# ---- 1. macOS app icon master (824 plate on 1024 canvas, Apple grid) ----
{
cat <<'X'
  <defs>
    <linearGradient id="plate" x1="0" y1="0" x2="0.35" y2="1">
      <stop offset="0" stop-color="#3B4A8C"/><stop offset="1" stop-color="#171C3F"/>
    </linearGradient>
    <linearGradient id="screen" x1="0" y1="0" x2="1" y2="1">
      <stop offset="0" stop-color="#1D2552"/><stop offset="1" stop-color="#0F1330"/>
    </linearGradient>
    <linearGradient id="tablet" x1="0" y1="0" x2="1" y2="1">
      <stop offset="0" stop-color="#5CF0CF"/><stop offset="1" stop-color="#2AA7E8"/>
    </linearGradient>
  </defs>
  <rect x="100" y="100" width="824" height="824" rx="185" fill="url(#plate)"/>
X
mark '#F2F5FF' 'url(#screen)' 'url(#tablet)' '#232C5F' 1
} | svg 1024 > sparepane.svg
render sparepane.svg sparepane.png 1024 1024

# ---- 2. menu bar template icons (black + alpha). viewBox 52x36 = 26x18 pt @2x ----
mkdir -p menubar
menubar() { # name tablet-markup
  cat > "menubar/menubar-$1.svg" <<X
<svg xmlns="http://www.w3.org/2000/svg" width="52" height="36" viewBox="0 0 52 36">
  <g fill="none" stroke="#000" stroke-width="3" stroke-linejoin="round" stroke-linecap="round">
    <rect x="3.5" y="5.5" width="28" height="19" rx="3.5"/>
    <path d="M12 30.5h12"/>
$2
  </g>
</svg>
X
  render "menubar/menubar-$1.svg" "menubar/menubar-$1.png" 26 18
  render "menubar/menubar-$1.svg" "menubar/menubar-$1@2x.png" 52 36
}
menubar stopped   '    <rect x="37.5" y="11.5" width="11" height="17" rx="3" opacity="0.4"/>'
menubar waiting   '    <rect x="37.5" y="11.5" width="11" height="17" rx="3" stroke-dasharray="2.6 3.2"/>'
menubar connected '    <rect x="37.5" y="11.5" width="11" height="17" rx="3" fill="#000"/>'

# ---- 3. Android adaptive icon (108dp layers, content inside the 66dp safe zone) ----
A=android; mkdir -p $A/preview $A/res/mipmap-anydpi-v26 $A/res/values
# mark spans x 180..840 (660) -> scale to 50dp wide; centre (510,512) -> (54,54)
XF='<g transform="translate(54 54) scale(0.0758) translate(-510 -512)">'
{ echo "  $XF"; mark '#F2F5FF' '#171C3F' '#4FE3D6' '#171C3F' 1; echo '  </g>'; } | svg 108 > $A/ic_launcher_foreground.svg
cat > $A/ic_launcher_background.svg <<'X'
<svg xmlns="http://www.w3.org/2000/svg" width="108" height="108" viewBox="0 0 108 108">
  <defs><linearGradient id="bg" x1="0" y1="0" x2="0.35" y2="1"><stop offset="0" stop-color="#3B4A8C"/><stop offset="1" stop-color="#171C3F"/></linearGradient></defs>
  <rect width="108" height="108" fill="url(#bg)"/>
</svg>
X
# monochrome: single-colour silhouette (Android tints it); the extra screen is solid, the Mac a ring
{ echo "  $XF"; cat <<'X'
    <path fill-rule="evenodd" fill="#000" d="M224 320H546A44 44 0 0 1 590 364V606A44 44 0 0 1 546 650H224A44 44 0 0 1 180 606V364A44 44 0 0 1 224 320ZM236 372V598H534V372Z"/>
    <rect x="335" y="640" width="120" height="44" fill="#000"/><rect x="270" y="676" width="250" height="28" rx="14" fill="#000"/>
    <rect x="610" y="390" width="230" height="314" rx="40" fill="#000" stroke="none"/>
X
  echo '  </g>'; } | svg 108 > $A/ic_launcher_monochrome.svg
i=0
for d in mdpi:108 hdpi:162 xhdpi:216 xxhdpi:324 xxxhdpi:432; do
  n=${d%%:*}; px=${d##*:}; mkdir -p $A/res/mipmap-$n
  for l in foreground background monochrome; do render $A/ic_launcher_$l.svg $A/res/mipmap-$n/ic_launcher_$l.png $px $px; done
done
for l in foreground background monochrome; do cp $A/res/mipmap-xxxhdpi/ic_launcher_$l.png $A/preview/ic_launcher_${l}_432.png; done
for f in ic_launcher ic_launcher_round; do cat > $A/res/mipmap-anydpi-v26/$f.xml <<'X'
<?xml version="1.0" encoding="utf-8"?>
<adaptive-icon xmlns:android="http://schemas.android.com/apk/res/android">
    <background android:drawable="@mipmap/ic_launcher_background" />
    <foreground android:drawable="@mipmap/ic_launcher_foreground" />
    <monochrome android:drawable="@mipmap/ic_launcher_monochrome" />
</adaptive-icon>
X
done
rmdir $A/res/values 2>/dev/null || true

# ---- 4. macOS .icns ----
IS="$BIN/Sparepane.iconset"; mkdir "$IS"
for s in 16 32 128 256 512; do
  sips -z $s $s sparepane.png --out "$IS/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) sparepane.png --out "$IS/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$IS" -o Sparepane.icns

# ---- 6. preview sheet ----
"$BIN/preview" "$PWD" preview.png
echo "done: $(find . -type f | wc -l | tr -d ' ') files"
