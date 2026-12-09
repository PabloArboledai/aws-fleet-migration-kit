#!/bin/bash
# pack-disk.sh — Empaqueta un árbol o disco en piezas tar.zst con sha256 + manifiesto.
#
# Origen real: rescate AWS -> Drive Calamaro, 2026-12-09 (v6 fase 3 + directo).
# Lecciones aplicadas:
#   - Piezas de 1 GiB por defecto: una pieza fallida se reintenta sola; una
#     pieza de 6-28 GiB en una IP con HTTP 429 de Google no termina nunca.
#   - tar con --one-file-system y exclusiones de cachés; nunca empaquetar
#     credenciales en claro (ver config/exclude-secrets.txt).
#   - Cada pieza lleva su sha256 en un MANIFEST; el manifiesto se sube aparte.
#   - zstd nivel 3: buen equilibrio velocidad/compresión para discos de servidor.
#
# Uso:
#   pack-disk.sh --name fleet-4-own --out /ruta/stage --chunk 1G \
#     [--exclude-file config/exclude-secrets.txt] /home/ec2-user /etc /opt
#   pack-disk.sh --name pgdata --out /ruta/stage /var/lib/docker/volumes
#
# Salida en $OUT:
#   <name>.tar.zst.part-00, .part-01, ...   piezas
#   <name>-MANIFEST.txt                    "sha256  nombre-pieza  bytes"
#   <name>.meta.json                       nombre, fecha, origen, n_piezas, bytes
# Requiere: tar, zstd, sha256sum, split. No requiere red. No toca el origen.
set -eu
NAME=""; OUT=""; CHUNK="1G"; EXCLUDE_FILE=""
PATHS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --name) NAME="$2"; shift 2;;
    --out) OUT="$2"; shift 2;;
    --chunk) CHUNK="$2"; shift 2;;
    --exclude-file) EXCLUDE_FILE="$2"; shift 2;;
    --) shift; PATHS+=("$@"); break;;
    -*) echo "opción desconocida: $1" >&2; exit 2;;
    *) PATHS+=("$1"); shift;;
  esac
done
[ -n "$NAME" ] || { echo "falta --name" >&2; exit 2; }
[ -n "$OUT" ] || { echo "falta --out" >&2; exit 2; }
[ "${#PATHS[@]}" -gt 0 ] || { echo "falta al menos una ruta a empaquetar" >&2; exit 2; }
mkdir -p "$OUT"
MANIFEST="$OUT/$NAME-MANIFEST.txt"
: > "$MANIFEST"
echo "== pack-disk $NAME chunk=$CHUNK out=$OUT $(TZ=America/Ciudad_Juarez date '+%F %T %Z' 2>/dev/null || date -u +%FT%TZ) =="

TAR_ARGS=(--one-file-system --warning=no-file-changed --ignore-failed-read)
# Exclusiones duras por defecto: nunca empaquetar credenciales en claro.
# (La lista completa vive en config/exclude-secrets.txt; aquí lo mínimo.)
TAR_ARGS+=(--exclude='*/.aws' --exclude='*/.ssh' --exclude='*/.kaggle'
  --exclude='*/.gnupg' --exclude='*/.docker' --exclude='*/.config/rclone'
  --exclude='**/.env' --exclude='**/.env.*' --exclude='**/*.pem' --exclude='**/*.key'
  --exclude='*/.cache' --exclude='*/stage-*' --exclude='/proc' --exclude='/sys'
  --exclude='/dev' --exclude='/run' --exclude='/tmp' --exclude='*/swapfile')
if [ -n "$EXCLUDE_FILE" ]; then
  while IFS= read -r pat; do
    [ -z "$pat" ] && continue
    case "$pat" in \#*) continue;; esac
    TAR_ARGS+=(--exclude="$pat")
  done < "$EXCLUDE_FILE"
fi

# tar -> zstd -> split en piezas. El stream nunca se guarda entero en disco.
# shellcheck disable=SC2086
tar "${TAR_ARGS[@]}" -cf - "${PATHS[@]}" 2>"$OUT/$NAME-tar-errors.log" \
  | zstd -3 -q \
  | split -b "$CHUNK" -d - "$OUT/$NAME.tar.zst.part-"
echo "tar rc=$? (ver $NAME-tar-errors.log si hay archivos que cambiaron durante la lectura)"

N=0; TOTAL=0
for p in "$OUT/$NAME.tar.zst.part-"*; do
  [ -f "$p" ] || continue
  SZ=$(stat -c%s "$p")
  SUM=$(sha256sum "$p" | awk '{print $1}')
  echo "$SUM  $(basename "$p")  $SZ" >> "$MANIFEST"
  N=$((N+1)); TOTAL=$((TOTAL+SZ))
done
cat > "$OUT/$NAME.meta.json" <<EOF
{
  "name": "$NAME",
  "created_utc": "$(date -u +%FT%TZ)",
  "chunk": "$CHUNK",
  "compression": "zstd -3",
  "pieces": $N,
  "total_bytes": $TOTAL,
  "paths": $(printf '%s\n' "${PATHS[@]}" | python3 -c 'import json,sys; print(json.dumps([l.rstrip("\n") for l in sys.stdin]))' 2>/dev/null || echo '[]'),
  "manifest": "$(basename "$MANIFEST")"
}
EOF
echo "== pack-disk $NAME OK: $N piezas, $TOTAL bytes, manifiesto $MANIFEST =="
echo "Para rearmar: cat $NAME.tar.zst.part-* | zstd -d | tar -tvf -   (listar) / tar -xvf - (extraer)"
