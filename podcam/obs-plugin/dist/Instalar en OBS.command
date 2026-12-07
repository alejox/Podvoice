#!/bin/bash
# Instala el plugin Podcam en OBS (macOS). Doble clic; si macOS lo bloquea: clic derecho > Abrir.
set -e
cd "$(dirname "$0")"
DEST="$HOME/Library/Application Support/obs-studio/plugins"
mkdir -p "$DEST"
rm -rf "$DEST/podcam-obs.plugin"
cp -R "podcam-obs.plugin" "$DEST/"
# Lo descargado de internet queda en cuarentena y OBS no podria cargarlo.
xattr -dr com.apple.quarantine "$DEST/podcam-obs.plugin" 2>/dev/null || true
echo
echo "Plugin Podcam instalado."
echo "Cierra y vuelve a abrir OBS. Luego: Fuentes > + > Podcam, y el menu Docks > Podcam."
echo
read -n 1 -s -r -p "Pulsa una tecla para cerrar."
