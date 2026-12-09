#!/bin/bash
# upload-resumable.sh — Subida reanudable a Google Drive por rclone, escritor único.
#
# Origen real: rescate AWS -> Drive Calamaro, 2026-12-09 (v6 + directo + S3).
# Lecciones aplicadas (todas verificadas en vivo ese día):
#   1. HTTP 429 de Google es POR IP DE EGRESO, no por cuenta: una IP 429eada
#      falla 0/6 piezas aunque el probe pase. Un solo escritor por IP.
#   2. PROBE de 10 MB antes de cada pieza: si el probe falla, dormir 600 s y
#      reintentar (máx 6), nunca martillear.
#   3. Piezas de 1 GiB (lotes --files-from para archivos <=1 GiB, split para
#      los mayores, con manifiesto). bwlimit 8M, --transfers 1.
#   4. Solo `rclone copy`, NUNCA sync (un sync borra en destino lo que falte).
#   5. --checksum: reanuda saltando lo ya presente y verificado.
#   6. --drive-stop-on-upload-limit: parar limpio ante límite de subida diario.
#   7. Bug real v6: destino con doble slash ("pg//archivo") hace que
#      `rclone md5sum` devuelva vacío (rc=3). Aquí el destino se normaliza.
#   8. `rclone md5sum` sin timeout se colgaba minutos: timeout 120 + 3 reintentos.
#
# Uso:
#   upload-resumable.sh --config ~/.config/rclone/rclone.conf \
#     --dest <remote>:<ruta-destino> [--lock-host <user@host>] \
#     [--bwlimit 8M] [--chunk 1G] <archivo-o-directorio> [...]
# Variables de entorno: RCLONE_CONFIG, DEST_REMOTE (mismo efecto que flags).
# El lock de escritor único es opcional: si se pasa --lock-host, antes de cada
# pieza se verifica por SSH que no haya otro rclone -> mismo destino en ese host.
set -u
CFG="${RCLONE_CONFIG:-$HOME/.config/rclone/rclone.conf}"
DEST="${DEST_REMOTE:-}"
LOCK_HOST=""
BWLIMIT="8M"
CHUNK_BYTES=$((1024*1024*1024))
ARGS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --config) CFG="$2"; shift 2;;
    --dest) DEST="$2"; shift 2;;
    --lock-host) LOCK_HOST="$2"; shift 2;;
    --bwlimit) BWLIMIT="$2"; shift 2;;
    --chunk) CHUNK_BYTES="$(( $(numfmt --from=iec "$2" 2>/dev/null || echo 1073741824) ))"; shift 2;;
    --) shift; ARGS+=("$@"); break;;
    -*) echo "opción desconocida: $1" >&2; exit 2;;
    *) ARGS+=("$1"); shift;;
  esac
done
[ -n "$DEST" ] || { echo "falta --dest <remote>:<ruta>" >&2; exit 2; }
[ "${#ARGS[@]}" -gt 0 ] || { echo "falta al menos un archivo o directorio" >&2; exit 2; }
DEST="${DEST%/}"  # normalizar: sin slash final (bug doble-slash v6)
LOG="${UPLOAD_LOG:-$HOME/upload-resumable.log}"
RES="${UPLOAD_RESULTS:-$HOME/upload-resumable-results.txt}"
exec >>"$LOG" 2>&1
echo "== upload inicio $(date -u +%FT%TZ) dest=$DEST bwlimit=$BWLIMIT =="
echo "upload START $(date -u +%FT%TZ) dest=$DEST" >>"$RES"

probe() {
  head -c 10485760 /dev/urandom > /tmp/upload-probe.bin 2>/dev/null
  if rclone --config "$CFG" copy /tmp/upload-probe.bin "$DEST/_probe/" --timeout 120s --retries 1 --low-level-retries 2 >>"$LOG" 2>&1; then
    rclone --config "$CFG" delete "$DEST/_probe/upload-probe.bin" --timeout 60s >>"$LOG" 2>&1 || true
    rm -f /tmp/upload-probe.bin; return 0
  fi
  rm -f /tmp/upload-probe.bin; return 1
}
wait_probe() {
  local i=1
  while [ $i -le 6 ]; do
    if probe; then echo "probe OK intento $i $(date -u +%T)"; return 0; fi
    echo "probe FAIL intento $i/6 $(date -u +%T) — duermo 600s (posible 429 por IP)"
    sleep 600; i=$((i+1))
  done
  echo "probe FAIL tras 6 intentos — sigo con reintentos rclone"
  return 1
}
other_writer_active() {
  # 0 = hay otro escritor: verificar por SSH que no haya rclone -> destino en LOCK_HOST.
  [ -z "$LOCK_HOST" ] && return 1
  local n
  n=$(ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15 "$LOCK_HOST" \
    "ps aux | grep 'rclone.*copy' | grep -v grep | wc -l" 2>/dev/null || echo 0)
  [ "$n" != "0" ]
}
wait_window() {
  local i=1
  while [ $i -le 48 ]; do
    if ! other_writer_active; then return 0; fi
    echo "otro escritor activo ciclo $i/48 — duermo 600s"
    sleep 600; i=$((i+1))
  done
  echo "VENTANA NO SE ABRIÓ tras 48 ciclos — salgo BLOQUEADO"
  return 1
}
md5_local() { md5sum "$1" 2>/dev/null | awk '{print $1}'; }

upload_file() { # $1=archivo $2=subdestino (sin slash final)
  local f="$1" d="$2" base md5exp md5got att=1
  d="${d%/}"
  base=$(basename "$f"); md5exp=$(md5_local "$f")
  while [ $att -le 3 ]; do
    wait_probe || true
    wait_window || { echo "$base BLOCKED ventana-no-abierta"; echo "$d/$base BLOCKED" >>"$RES"; return 1; }
    if rclone --config "$CFG" copy "$f" "$d/" --checksum --bwlimit "$BWLIMIT" --transfers 1 \
        --retries 3 --low-level-retries 5 --timeout 300s --stats 120s \
        --drive-stop-on-upload-limit >>"$LOG" 2>&1; then
      md5got=""
      for _try in 1 2 3; do
        md5got=$(timeout 120 rclone --config "$CFG" md5sum "$d/$base" 2>/dev/null | awk '{print $1}')
        [ -n "$md5got" ] && break
        echo "$base md5sum vacío intento $_try/3 — espero 30s"
        sleep 30
      done
      if [ "$md5got" = "$md5exp" ]; then
        echo "$base OK md5=$md5got $(date -u +%T)"; echo "$d/$base OK $md5got" >>"$RES"; return 0
      fi
      echo "$base COPIED-PERO-MD5-DIFIERE got=$md5got exp=$md5exp"
    else
      echo "$base FAIL intento $att $(date -u +%T)"
    fi
    att=$((att+1)); sleep 120
  done
  echo "$base FAIL-3-INTENTOS" >>"$RES"; echo "$base FAIL-3-INTENTOS $(date -u +%T)"
  sleep 120; return 1
}

upload_tree() { # $1=dir_local $2=subdestino
  local src="$1" sub="$2"
  echo "== tree $src -> $sub $(date -u +%T) =="
  wait_probe || true
  wait_window || { echo "$sub BLOCKED ventana-no-abierta"; return 1; }
  if rclone --config "$CFG" copy "$src" "$DEST/$sub/" --checksum --bwlimit "$BWLIMIT" \
      --transfers 1 --checkers 2 --retries 10 --low-level-retries 8 \
      --timeout 300s --stats 300s --drive-stop-on-upload-limit >>"$LOG" 2>&1; then
    if rclone --config "$CFG" check "$src" "$DEST/$sub/" --one-way --timeout 300s >>"$LOG" 2>&1; then
      echo "tree $sub OK check=0 $(date -u +%T)"; echo "$sub tree OK" >>"$RES"; return 0
    fi
    echo "tree $sub check FAIL (copiado, sin verificar)"; echo "$sub tree COPIED check_rc!=0" >>"$RES"; return 1
  fi
  echo "tree $sub copy FAIL"; echo "$sub tree FAIL" >>"$RES"; return 1
}

for item in "${ARGS[@]}"; do
  if [ -d "$item" ]; then
    upload_tree "$item" "$(basename "$item")" || true
  elif [ -f "$item" ]; then
    SZ=$(stat -c%s "$item")
    if [ "$SZ" -gt "$CHUNK_BYTES" ]; then
      # Archivo grande: partir en piezas de $CHUNK_BYTES con manifiesto.
      PARTDIR=$(mktemp -d)
      split -b "$CHUNK_BYTES" -d "$item" "$PARTDIR/$(basename "$item").part-"
      : > "$PARTDIR/$(basename "$item")-MANIFEST.txt"
      for p in "$PARTDIR/$(basename "$item").part-"*; do
        [ -f "$p" ] || continue
        echo "$(md5_local "$p")  $(basename "$p")  $(stat -c%s "$p")" >> "$PARTDIR/$(basename "$item")-MANIFEST.txt"
        upload_file "$p" "$DEST/_parts/$(basename "$item")" || true
      done
      upload_file "$PARTDIR/$(basename "$item")-MANIFEST.txt" "$DEST/_parts/$(basename "$item")" || true
      rm -rf "$PARTDIR"
    else
      upload_file "$item" "$DEST" || true
    fi
  else
    echo "no existe: $item" >&2
  fi
  sleep 120
done
echo "== upload fin $(date -u +%FT%TZ) =="
echo "upload END $(date -u +%FT%TZ)" >>"$RES"
