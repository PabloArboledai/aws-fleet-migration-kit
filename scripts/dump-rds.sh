#!/bin/bash
# dump-rds.sh — Respalda RDS: snapshot nativo + (si hay acceso) dump lógico.
#
# Origen real: rescate AWS 2026-12-09.
#   - `daniela-fleet-db` (MySQL 8.0.46, available): snapshot OK, available 20 GiB.
#   - `accounts-db` (Postgres 16.13, inaccessible-encryption-credentials):
#     snapshot FALLÓ 2 veces (InvalidDBInstanceState) y no había acceso de red
#     (PubliclyAccessible: false) para pg_dump. Brecha de mayor riesgo del rescate.
# Lección: el snapshot es el camino principal; el dump lógico solo funciona si
# hay conectividad (misma VPC / bastion / túnel) y credenciales. Si la instancia
# no está `available`, NI snapshot NI dump funcionan: documentarlo y escalar,
# no reintentar a ciegas.
#
# Uso:
#   dump-rds.sh --region <region> [--instance <db-id> ...] [--tag rescate-YYYY-MM-DD] \
#     [--out-dir ./rds] [--dump-host <host>] [--dump-user <user>] [--dump-db <db>] [--engine postgres|mysql]
# Sin --instance: procesa TODAS las instancias RDS de la región.
# El dump lógico es OPCIONAL (solo con --dump-host) y NUNCA imprime la contraseña:
# se lee de $DB_PASSWORD (variable de entorno) o de un archivo --dump-pass-file.
set -eu
REGION=""; TAG="rescate-$(date +%F)"; OUT_DIR="./rds"
PROFILE="${AWS_PROFILE:-}"; INSTANCES=()
DUMP_HOST=""; DUMP_USER=""; DUMP_DB=""; ENGINE="postgres"; PASS_FILE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --region) REGION="$2"; shift 2;;
    --tag) TAG="$2"; shift 2;;
    --out-dir) OUT_DIR="$2"; shift 2;;
    --profile) PROFILE="$2"; shift 2;;
    --instance) INSTANCES+=("$2"); shift 2;;
    --dump-host) DUMP_HOST="$2"; shift 2;;
    --dump-user) DUMP_USER="$2"; shift 2;;
    --dump-db) DUMP_DB="$2"; shift 2;;
    --engine) ENGINE="$2"; shift 2;;
    --dump-pass-file) PASS_FILE="$2"; shift 2;;
    *) echo "opción desconocida: $1" >&2; exit 2;;
  esac
done
[ -n "$REGION" ] || { echo "falta --region" >&2; exit 2; }
AWS=(aws --region "$REGION" --output json)
[ -n "$PROFILE" ] && AWS+=(--profile "$PROFILE")
mkdir -p "$OUT_DIR"
echo "== dump-rds región=$REGION tag=$TAG $(date -u +%FT%TZ) =="

if [ "${#INSTANCES[@]}" -eq 0 ]; then
  mapfile -t INSTANCES < <("${AWS[@]}" rds describe-db-instances \
    --query 'DBInstances[].DBInstanceIdentifier' --output text)
fi
echo "[" > "$OUT_DIR/rds-manifest.json"; FIRST=1
for db in "${INSTANCES[@]}"; do
  "${AWS[@]}" rds describe-db-instances --db-instance-identifier "$db" > "$OUT_DIR/$db-describe.json"
  STATUS=$("${AWS[@]}" rds describe-db-instances --db-instance-identifier "$db" \
    --query 'DBInstances[0].DBInstanceStatus' --output text)
  ENG=$("${AWS[@]}" rds describe-db-instances --db-instance-identifier "$db" \
    --query 'DBInstances[0].Engine' --output text)
  echo "-- $db motor=$ENG estado=$STATUS"
  SNAP=""; SNAP_STATUS="skipped-not-available"
  if [ "$STATUS" = "available" ]; then
    SNAP="$TAG-$db"
    if "${AWS[@]}" rds create-db-snapshot --db-instance-identifier "$db" \
        --db-snapshot-identifier "$SNAP" >/dev/null 2>"$OUT_DIR/$db-snapshot-error.log"; then
      "${AWS[@]}" rds wait db-snapshot-available --db-snapshot-identifier "$SNAP"
      SNAP_STATUS="available"
      echo "   snapshot $SNAP available"
    else
      SNAP_STATUS="FAILED (ver $db-snapshot-error.log)"
      echo "   snapshot FALLÓ: $SNAP_STATUS"
    fi
  else
    echo "   SIN snapshot: instancia no available ($STATUS). Escalar acceso KMS/IAM; no reintentar a ciegas."
  fi
  [ "$FIRST" -eq 1 ] || echo "," >> "$OUT_DIR/rds-manifest.json"; FIRST=0
  cat >> "$OUT_DIR/rds-manifest.json" <<EOF
  {"db_instance": "$db", "engine": "$ENG", "status": "$STATUS", "snapshot_id": "$SNAP", "snapshot_status": "$SNAP_STATUS"}
EOF
done
echo "]" >> "$OUT_DIR/rds-manifest.json"

# Dump lógico opcional (solo si hay host accesible). Contraseña por entorno/archivo, nunca en args ni logs.
if [ -n "$DUMP_HOST" ] && [ -n "$DUMP_USER" ] && [ -n "$DUMP_DB" ]; then
  echo "-- dump lógico $ENGINE://$DUMP_HOST/$DUMP_DB (usuario $DUMP_USER)"
  if [ -n "$PASS_FILE" ]; then DB_PASSWORD=$(cat "$PASS_FILE"); fi
  export PGPASSWORD="${DB_PASSWORD:-}"
  OUT="$OUT_DIR/${DUMP_DB}-dump-$(date +%F).sql.gz"
  if [ "$ENGINE" = "postgres" ]; then
    pg_dump -h "$DUMP_HOST" -U "$DUMP_USER" -d "$DUMP_DB" | gzip > "$OUT"
  else
    MYSQL_PWD="${DB_PASSWORD:-}" mysqldump -h "$DUMP_HOST" -u "$DUMP_USER" "$DUMP_DB" | gzip > "$OUT"
  fi
  echo "   dump OK: $OUT $(stat -c%s "$OUT") bytes, sha256=$(sha256sum "$OUT" | awk '{print $1}')"
  unset PGPASSWORD DB_PASSWORD
fi
echo "== dump-rds OK — manifiesto $OUT_DIR/rds-manifest.json =="
cat "$OUT_DIR/rds-manifest.json"
