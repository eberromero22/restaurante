#!/bin/sh
# Prepara la carpeta www que empaqueta Capacitor: solo el panel + shared
set -e
rm -rf www && mkdir www
cp -r shared www/shared
sed 's#\.\./shared/#shared/#g' panel/index.html > www/index.html
