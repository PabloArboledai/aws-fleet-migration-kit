#!/bin/bash
# verify-drive.sh — Verifica en Drive lo subido: MD5 por pieza + rclone check.
#
# Origen real: rescate AWS -> Drive Calamaro, 2026-12-09.
# Regla del rescate: un recurso solo se da por SALVADO con doble verificación
# (hash + tamaño). `rclone copy` con rc=0 es solo aceptación, nunca entrega.
# Este script verifica:
#   1. Cada pieza contra el MANIFEST sha256 (pack-disk.sh) o MD5 (upload-resumable.sh).
#   2. El árbol completo con `rclone check --one-way` (origen local vs Drive).
#   3. Opcional: tamaño total remoto con `rclone size`.
#
# Uso:
#   verify-drive.sh --config ~/.config/rclone/rclone.conf \
#     --dest <remote>:<ruta> [--manifest MANIFEST.txt] [--local-dir DIR] [--size]
# Códigos: 0 = todo verificado; 1 = diferencias o faltantes (lista en stdout y log).
set -u
CFG="${RCLONE_CONFIG:-$HOME/.config/rclone/rclone.conf}"
DEST=""; MANIFEST=""; LOCAL_DIR=""; DO_SIZE=0
while [ $# -gt 0 ]; do
  case "$1" in
    --config) CFG="$2"; shift 2;;
    --dest) DEST="$2"; shift 2;;
    --manifest) MANIFEST="$2"; shift 2;;
    --local-dir) LOCAL_DIR="$2"; shift 2;;
    --size) DO_SIZE=1; shift;;
    *) echo "opción desconocida: $1" >&2; exit 2;;
  esac
done
[ -n "$DEST" ] || { echo "falta --dest <remote>:<ruta>" >&2; exit 2; }
DEST="${DEST%/}"
FAIL=0
echo "== verify-drive $DEST $(date -u +%FT%TZ) =="

if [ -n "$MANIFEST" ] && [ -f "$MANIFEST" ]; then
  echo "-- verificación por manifiesto $MANIFEST --"
  while read -r sum name _bytes; do
    [ -z "$sum" ] && continue
    # El manifiesto puede ser sha256 (64 hex, de pack-disk.sh) o md5 (32 hex,
    # de upload-resumable.sh). Drive expone MD5 nativo; para sha256 se
    # compara el tamaño remoto y el sha256 se re-verifica tras la descarga
    # (ver docs/RESTORE.md, fase de rearmado).
    if [ "${#sum}" -eq 64 ]; then
      exp_bytes="$_bytes"
      got_bytes=$(timeout 120 rclone --config "$CFG" ls "$DEST/$name" 2>/dev/null | awk '{print $1}')
      if [ -n "$got_bytes" ] && [ "$got_bytes" = "$exp_bytes" ]; then
        echo "OK size $name ($got_bytes B; sha256 a re-verificar tras descarga)"
      else
        echo "DIFIERE/FALTA $name remote-size=$got_bytes exp=$exp_bytes"; FAIL=1
      fi
    else
      got=$(timeout 120 rclone --config "$CFG" md5sum "$DEST/$name" 2>/dev/null | awk '{print $1}')
      if [ "$got" = "$sum" ]; then
        echo "OK md5 $name"
      else
        echo "DIFIERE/FALTA $name got=$got exp=$sum"; FAIL=1
      fi
    fi
  done < "$MANIFEST"
fi

if [ -n "$LOCAL_DIR" ] && [ -d "$LOCAL_DIR" ]; then
  echo "-- rclone check --one-way $LOCAL_DIR vs $DEST --"
  if rclone --config "$CFG" check "$LOCAL_DIR" "$DEST/" --one-way --timeout 300s; then
    echo "OK check rc=0: árbol idéntico"
  else
    echo "DIFERENCIAS check rc=$? (ver salida arriba)"; FAIL=1
  fi
fi

if [ "$DO_SIZE" -eq 1 ]; then
  echo "-- tamaño remoto --"
  rclone --config "$CFG" size "$DEST/" || FAIL=1
fi

if [ "$FAIL" -eq 0 ]; then echo "== verify-drive OK: todo verificado ==";
else echo "== verify-drive FAIL: hay diferencias o faltantes — NO dar por salvado =="; fi
exit "$FAIL"
