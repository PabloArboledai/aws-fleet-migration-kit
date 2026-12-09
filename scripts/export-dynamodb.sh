#!/bin/bash
# export-dynamodb.sh — Exporta tablas DynamoDB a S3 + guarda sus describes en JSON.
#
# Origen real: rescate AWS 2026-12-09. `muse-conversations` (165.961 ítems)
# exportada a S3 (COMPLETED, 9 objetos) + describes en Drive; `fleet-comms-bus`
# (0 ítems) solo describe. Requiere PITR habilitado en la tabla para exportar.
#
# Uso:
#   export-dynamodb.sh --region <region> --bucket <bucket-export> [--prefix exports/dynamodb-YYYY-MM-DD/] \
#     [--table <nombre> ...] [--out-dir ./dynamodb] [--profile <perfil-aws>]
# Sin --table: exporta TODAS las tablas de la región con PITR habilitado.
# Salida: <out-dir>/<tabla>-describe.json por tabla + export-manifest.json
# (con ExportArn y estado). El export a S3 es asíncrono: el script espera a COMPLETED.
set -eu
REGION=""; BUCKET=""; PREFIX="exports/dynamodb-$(date +%F)/"; OUT_DIR="./dynamodb"
PROFILE="${AWS_PROFILE:-}"; TABLES=()
while [ $# -gt 0 ]; do
  case "$1" in
    --region) REGION="$2"; shift 2;;
    --bucket) BUCKET="$2"; shift 2;;
    --prefix) PREFIX="$2"; shift 2;;
    --out-dir) OUT_DIR="$2"; shift 2;;
    --profile) PROFILE="$2"; shift 2;;
    --table) TABLES+=("$2"); shift 2;;
    *) echo "opción desconocida: $1" >&2; exit 2;;
  esac
done
[ -n "$REGION" ] || { echo "falta --region" >&2; exit 2; }
[ -n "$BUCKET" ] || { echo "falta --bucket (bucket S3 destino del export)" >&2; exit 2; }
AWS=(aws --region "$REGION" --output json)
[ -n "$PROFILE" ] && AWS+=(--profile "$PROFILE")
mkdir -p "$OUT_DIR"
echo "== export-dynamodb región=$REGION bucket=$BUCKET $(date -u +%FT%TZ) =="

if [ "${#TABLES[@]}" -eq 0 ]; then
  mapfile -t TABLES < <("${AWS[@]}" dynamodb list-tables --query 'TableNames[]' --output text)
fi
echo "[" > "$OUT_DIR/export-manifest.json"; FIRST=1
for t in "${TABLES[@]}"; do
  "${AWS[@]}" dynamodb describe-table --table-name "$t" > "$OUT_DIR/$t-describe.json"
  ITEMS=$("${AWS[@]}" dynamodb describe-table --table-name "$t" --query 'Table.ItemCount' --output text)
  PITR=$("${AWS[@]}" dynamodb describe-continuous-backups --table-name "$t" \
    --query 'ContinuousBackupsDescription.PointInTimeRecoveryDescription.PointInTimeRecoveryStatus' --output text)
  echo "-- $t ítems=$ITEMS PITR=$PITR"
  STATUS="describe-only"; ARN=""
  if [ "$PITR" = "ENABLED" ] && [ "$ITEMS" != "0" ]; then
    ARN=$("${AWS[@]}" dynamodb export-table-to-point-in-time --table-arn \
      "$("${AWS[@]}" dynamodb describe-table --table-name "$t" --query 'Table.TableArn' --output text)" \
      --s3-bucket "$BUCKET" --s3-prefix "${PREFIX}$t/" --export-format DYNAMODB_JSON \
      --query 'ExportDescription.ExportArn' --output text)
    echo "   export lanzado: $ARN"
    for _ in $(seq 1 120); do  # hasta ~2 h, polling cada 60 s
      STATUS=$("${AWS[@]}" dynamodb describe-export --export-arn "$ARN" \
        --query 'ExportDescription.ExportStatus' --output text)
      echo "   $t export=$STATUS $(date -u +%T)"
      [ "$STATUS" = "COMPLETED" ] || [ "$STATUS" = "FAILED" ] && break
      sleep 60
    done
  else
    echo "   sin export (0 ítems o PITR no habilitado): solo describe"
  fi
  [ "$FIRST" -eq 1 ] || echo "," >> "$OUT_DIR/export-manifest.json"; FIRST=0
  cat >> "$OUT_DIR/export-manifest.json" <<EOF
  {"table": "$t", "item_count": $ITEMS, "pitr": "$PITR", "export_arn": "$ARN", "export_status": "$STATUS"}
EOF
done
echo "]" >> "$OUT_DIR/export-manifest.json"
echo "== export-dynamodb OK — manifiesto $OUT_DIR/export-manifest.json =="
cat "$OUT_DIR/export-manifest.json"
