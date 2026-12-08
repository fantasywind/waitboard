# App icon

Selected: candidate A5 (merged queue), bar variant `2` as default. Four gently sloping bars (shift 60 px, row pitch 102 px = 84 px bar + 18 px gap, no vertical overlap); bar lengths 260 / 300 / 340 for variants 1 / 2 / 3, so a vertical line crosses several bars.

- Sources: `docs/icons/app/a5-bar-{1,2,3}.svg` (full bleed 1024, iOS) and `-macos.svg` (Apple macOS grid: 824 tile, 22.37% radius, shadow). Previews: `-{1024,128,32,16}.png` and `-rounded` (22.37% mask). Comparison: `a5-bar-sheet.png`. `a5-original-*.png` is the first A5 raster, for reference.
- Outputs from the default variant: `Resources/AppIcon.icns` (Mac, copied by `scripts/build-app.sh`), `ios/WaitBoard/Assets.xcassets/AppIcon.appiconset` (iOS, `ASSETCATALOG_COMPILER_APPICON_NAME` in `ios/project.yml`).
- Regenerate: `scripts/make-icons.sh` (needs `rsvg-convert`, `magick`, `iconutil`, `sips`). Change the bar lengths in the script, or `DEFAULT`, to switch variants.
- Merge train symbol: SF Symbol `list.bullet.indent` (Mac panel row, iOS tab and empty states).
