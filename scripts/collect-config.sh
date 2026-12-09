#!/bin/bash
# collect-config.sh — Inventario de configuración AWS en JSON (describe-*).
#
# Origen real: rescate AWS 2026-12-09 §4. 17 archivos Config en Drive:
# EC2, volúmenes, imágenes propias, S3, Lambda, ECS, SQS, SNS, Budget, IAM
# (solo listados, nunca secretos). Este inventario es lo que permite recrear
# la cuenta en otro lado sin adivinar.
#
# Uso: collect-config.sh --region <region> [--out-dir ./config-aws] [--profile <perfil>]
# Salida: un JSON por recurso + inventory-manifest.json. Solo lectura.
set -eu
REGION=""; OUT_DIR="./config-aws"; PROFILE="${AWS_PROFILE:-}"
while [ $# -gt 0 ]; do
  case "$1" in
    --region) REGION="$2"; shift 2;;
    --out-dir) OUT_DIR="$2"; shift 2;;
    --profile) PROFILE="$2"; shift 2;;
    *) echo "opción desconocida: $1" >&2; exit 2;;
  esac
done
[ -n "$REGION" ] || { echo "falta --region" >&2; exit 2; }
AWS=(aws --region "$REGION" --output json)
[ -n "$PROFILE" ] && AWS+=(--profile "$PROFILE")
mkdir -p "$OUT_DIR"
echo "== collect-config región=$REGION $(date -u +%FT%TZ) =="
run() { # $1=archivo $2...=comando aws (sin el prefijo)
  local f="$1"; shift
  if "${AWS[@]}" "$@" > "$OUT_DIR/$f" 2>"$OUT_DIR/$f.err"; then
    echo "OK $f"; rm -f "$OUT_DIR/$f.err"
  else
    echo "FAIL $f (ver $f.err — puede ser falta de permiso, no inventar datos)"
    echo "  error: $(head -c 300 "$OUT_DIR/$f.err" | tr '\n' ' ')"
  fi
}
run ec2-instances.json ec2 describe-instances
run ec2-volumes.json ec2 describe-volumes
run ec2-images-self.json ec2 describe-images --owners self
run ec2-security-groups.json ec2 describe-security-groups
run ec2-vpcs.json ec2 describe-vpcs
run ec2-subnets.json ec2 describe-subnets
run ec2-key-pairs.json ec2 describe-key-pairs
run ec2-addresses.json ec2 describe-addresses
run s3-buckets.json s3api list-buckets
run lambda-functions.json lambda list-functions
run ecr-repositories.json ecr describe-repositories
run ecs-clusters.json ecs list-clusters
run sqs-queues.json sqs list-queues
run sns-topics.json sns list-topics
run dynamodb-tables.json dynamodb list-tables
run rds-instances.json rds describe-db-instances
run budgets.json budgets describe-budgets --account-id "$("${AWS[@]}" sts get-caller-identity --query Account --output text)"
run iam-users.json iam list-users
run iam-roles.json iam list-roles
# Tamaño de cada bucket (para planificar la copia; puede tardar en buckets grandes).
"${AWS[@]}" s3api list-buckets --query 'Buckets[].Name' --output text | tr '\t' '\n' | while read -r b; do
  [ -n "$b" ] || continue
  "${AWS[@]}" s3api list-objects-v2 --bucket "$b" --query '[length(Contents || `[]`), sum(Contents[].Size || `[]`)]' --output text > "$OUT_DIR/s3-size-$b.txt" 2>/dev/null || echo "FAIL size $b" >> "$OUT_DIR/s3-size-errors.txt"
done
ls -1 "$OUT_DIR" > "$OUT_DIR/inventory-manifest.txt"
echo "== collect-config OK — $OUT_DIR/inventory-manifest.txt =="
cat "$OUT_DIR/inventory-manifest.txt"
