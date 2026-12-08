#!/bin/bash
# Regenerates the A5 app icon (merged queue) from vector geometry.
#   scripts/make-icons.sh            variants + previews + sheet + icns + iOS asset
# Needs: rsvg-convert, magick, iconutil, sips (brew install librsvg imagemagick).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
D="$ROOT/docs/icons/app"
DEFAULT=2
mkdir -p "$D"

# gen <name> <pill width> <mode: full|macos>: four pills, the front one lit and joined to the main line.
# Pills are stacked like gently sloping bars: dx = 60 shift per row, dy = 102 (pill height 84 + 18 gap), so rows never touch
# vertically while a vertical line still crosses several of them.
gen() {
  local w=$2 mode=$3 dx=60 dy=102 h=84 fx=518 fy=376 lineLen=120
  local minx=$((fx - 3 * dx)) maxy=$((fy + 3 * dy + h))
  local lineEnd=$((fx + w + lineLen))
  local tx=$((512 - (minx + lineEnd) / 2)) ty=$((512 - (fy + maxy) / 2))
  local pills="" cols=("#0A66FF" "#0095FF" "#00C4FF" "#00FFFF") i
  for i in 0 1 2 3; do   # i = 0 is the back pill; the front one is painted last (on top)
    local k=$((3 - i)) x y
    x=$((fx - k * dx)); y=$((fy + k * dy))
    pills+="<rect x=\"$x\" y=\"$y\" width=\"$w\" height=\"$h\" rx=\"42\" fill=\"${cols[$i]}\"/>"
  done
  local fcx=$((fx + w)) fcy=$((fy + h / 2))
  local art="<g transform=\"translate($tx $ty)\">
<ellipse cx=\"$((fx + w / 2))\" cy=\"$fcy\" rx=\"$((w / 2 + 20))\" ry=\"90\" fill=\"#00FFFF\" opacity=\".38\" filter=\"url(#blur)\"/>
<rect x=\"$((fcx - 40))\" y=\"$((fcy - 13))\" width=\"$((lineEnd - fcx + 53))\" height=\"26\" rx=\"13\" fill=\"#00E5FF\"/>
$pills</g>"
  local defs="<linearGradient id=\"bg\" x1=\"0\" y1=\"0\" x2=\"0\" y2=\"1\"><stop offset=\"0\" stop-color=\"#020C58\"/><stop offset=\"1\" stop-color=\"#010A50\"/></linearGradient>
<filter id=\"blur\" x=\"-50%\" y=\"-50%\" width=\"200%\" height=\"200%\"><feGaussianBlur stdDeviation=\"26\"/></filter>"
  if [[ $mode == full ]]; then
    printf '<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024"><defs>%s</defs><rect width="1024" height="1024" fill="url(#bg)"/>%s</svg>\n' "$defs" "$art"
  else  # Apple macOS grid: 824 tile at 100 px margin, radius 22.37 percent, soft shadow
    printf '<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024"><defs>%s<clipPath id="t"><rect x="100" y="100" width="824" height="824" rx="184"/></clipPath><filter id="sh" x="-20%%" y="-20%%" width="140%%" height="150%%"><feDropShadow dx="0" dy="12" stdDeviation="14" flood-color="#000" flood-opacity=".5"/></filter></defs><rect x="100" y="100" width="824" height="824" rx="184" fill="#010A50" filter="url(#sh)"/><g clip-path="url(#t)"><g transform="translate(100 100) scale(.8046875)"><rect width="1024" height="1024" fill="url(#bg)"/>%s</g></g></svg>\n' "$defs" "$art"
  fi
}

mask() {  # mask <in.png> <out.png>: 22.37 percent corner radius
  local px; px=$(sips -g pixelWidth "$1" | awk '/pixelWidth/{print $2}')
  magick "$1" \( -size ${px}x${px} xc:none -fill white -draw "roundrectangle 0,0 $((px-1)),$((px-1)) $((px*2237/10000)),$((px*2237/10000))" \) -compose DstIn -composite "$2"
}

for v in 1 2 3; do
  case $v in 1) w=260 ;; 2) w=300 ;; 3) w=340 ;; esac
  gen "$v" "$w" full >"$D/a5-bar-$v.svg"
  gen "$v" "$w" macos >"$D/a5-bar-$v-macos.svg"
  for px in 1024 128 32 16; do
    rsvg-convert -w $px -h $px "$D/a5-bar-$v.svg" -o "$D/a5-bar-$v-$px.png"
    mask "$D/a5-bar-$v-$px.png" "$D/a5-bar-$v-$px-rounded.png"
  done
done

# comparison sheet: original A5 and the three variants, each with 128 / 32 / 16
ORIG="$ROOT/docs/icons/app/a5-original"
if [[ -f "$ORIG-1024.png" ]]; then
  cols=(orig 1 2 3)
  tiles=()
  for c in "${cols[@]}"; do
    if [[ $c == orig ]]; then src="$ORIG"; else src="$D/a5-bar-$c"; fi
    magick -size 280x420 xc:'#1c1c1e' \
      \( "$src-1024.png" -resize 256x256 \) -geometry +12+12 -composite \
      \( "$src-128.png" -resize 128x128 \) -geometry +12+284 -composite \
      \( "$src-32.png" \) -geometry +160+312 -composite \
      \( "$src-16.png" \) -geometry +210+320 -composite \
      -font /System/Library/Fonts/Helvetica.ttc -fill white -pointsize 18 -annotate +12+270 "$c" "$D/.tile-$c.png"
    tiles+=("$D/.tile-$c.png")
  done
  magick "${tiles[@]}" +append "$D/a5-bar-sheet.png"
  rm -f "${tiles[@]}"
fi

# macOS .icns from the default variant
SET="$(mktemp -d)/AppIcon.iconset"; mkdir -p "$SET"
for size in 16 32 128 256 512; do
  rsvg-convert -w $size -h $size "$D/a5-bar-$DEFAULT-macos.svg" -o "$SET/icon_${size}x${size}.png"
  rsvg-convert -w $((size * 2)) -h $((size * 2)) "$D/a5-bar-$DEFAULT-macos.svg" -o "$SET/icon_${size}x${size}@2x.png"
done
iconutil -c icns "$SET" -o "$ROOT/Resources/AppIcon.icns"

# iOS: one 1024 universal icon, no alpha (the system applies the mask)
APPSET="$ROOT/ios/WaitBoard/Assets.xcassets/AppIcon.appiconset"
mkdir -p "$APPSET"
magick "$D/a5-bar-$DEFAULT-1024.png" -background '#020C58' -alpha remove -alpha off "$APPSET/AppIcon-1024.png"
cat >"$APPSET/Contents.json" <<JSON
{
  "images" : [ { "filename" : "AppIcon-1024.png", "idiom" : "universal", "platform" : "ios", "size" : "1024x1024" } ],
  "info" : { "author" : "xcode", "version" : 1 }
}
JSON
cat >"$ROOT/ios/WaitBoard/Assets.xcassets/Contents.json" <<JSON
{ "info" : { "author" : "xcode", "version" : 1 } }
JSON
echo "icons regenerated (default variant: $DEFAULT)"
