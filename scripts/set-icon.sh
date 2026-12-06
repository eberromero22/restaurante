#!/bin/sh
# Reemplaza el ícono de la app Android por el logo de Al Toque
set -e
IM=$(command -v magick || command -v convert)
res=android/app/src/main/res
for d in mdpi:1 hdpi:1.5 xhdpi:2 xxhdpi:3 xxxhdpi:4; do
  name=${d%%:*}; k=${d##*:}
  legacy=$(awk "BEGIN{print int(48*$k)}"); fg=$(awk "BEGIN{print int(108*$k)}")
  dir=$res/mipmap-$name
  [ -d "$dir" ] || continue
  $IM assets/icon-only.png -resize ${legacy}x${legacy} $dir/ic_launcher.png
  $IM assets/icon-round.png -resize ${legacy}x${legacy} $dir/ic_launcher_round.png
  $IM assets/icon-foreground.png -resize ${fg}x${fg} $dir/ic_launcher_foreground.png
done
sed -i 's/#[0-9A-Fa-f]\{6\}/#017127/' $res/values/ic_launcher_background.xml
