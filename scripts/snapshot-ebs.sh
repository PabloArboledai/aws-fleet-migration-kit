#!/bin/bash
# snapshot-ebs.sh — Snapshots EBS en FRÍO de todas las instancias paradas de una cuenta.
#
# Origen real: rescate en frío AWS 2026-12-09. 5/5 snapshots completed
# (150+150+150+200+150 GiB, gp3 sin cifrar, us-east-2), sin encender nada.
# Regla: la instancia debe estar STOPPED antes de su snapshot (disco
# consistente); la única excepción documentada fue fleet-4, en vivo y por
# tanto solo crash-consistent.
#
# Uso:
#   snapshot-ebs.sh --region <region> --tag rescate-frio-YYYY-MM-DD-<destino> \
#     [--instance i-xxx ...] [--out manifest.json] [--profile <perfil-aws>]
# Sin --instance: procesa TODAS las instancias stopped de la región.
# Salida: manifest JSON con InstanceId, VolumeId, SnapshotId, tamaño y hora.
# No borra nada. No exporta el snapshot fuera de AWS (eso requiere el rol
# vmimport; ver docs/RUNBOOK.md § Export EBS -> Drive).
set -eu
REGION=""; TAG="rescate-frio-$(date +%F)"; OUT="ebs-snapshots-manifest.json"
PROFILE="${AWS_PROFILE:-}"
INSTANCES=()
while [ $# -gt 0 ]; do
  case "$1" in
    --region) REGION="$2"; shift 2;;
    --tag) TAG="$2"; shift 2;;
    --out) OUT="$2"; shift 2;;
    --profile) PROFILE="$2"; shift 2;;
    --instance) INSTANCES+=("$2"); shift 2;;
    *) echo "opción desconocida: $1" >&2; exit 2;;
  esac
done
[ -n "$REGION" ] || { echo "falta --region" >&2; exit 2; }
AWS=(aws --region "$REGION" --output json)
[ -n "$PROFILE" ] && AWS+=(--profile "$PROFILE")
echo "== snapshot-ebs región=$REGION tag=$TAG $(date -u +%FT%TZ) =="

if [ "${#INSTANCES[@]}" -eq 0 ]; then
  mapfile -t INSTANCES < <("${AWS[@]}" ec2 describe-instances \
    --filters "Name=instance-state-name,Values=stopped" \
    --query 'Reservations[].Instances[].InstanceId' --output text)
fi
[ "${#INSTANCES[@]}" -gt 0 ] || { echo "sin instancias stopped en $REGION"; echo '[]' > "$OUT"; exit 0; }

echo "[" > "$OUT"; FIRST=1
for iid in "${INSTANCES[@]}"; do
  STATE=$("${AWS[@]}" ec2 describe-instances --instance-ids "$iid" \
    --query 'Reservations[0].Instances[0].State.Name' --output text)
  echo "-- $iid estado=$STATE"
  if [ "$STATE" != "stopped" ]; then
    echo "   SALTADO: no está stopped (snapshot en vivo = solo crash-consistent)"
    continue
  fi
  NAME=$("${AWS[@]}" ec2 describe-instances --instance-ids "$iid" \
    --query 'Reservations[0].Instances[0].Tags[?Key==`Name`].Value | [0]' --output text)
  mapfile -t VOLS < <("${AWS[@]}" ec2 describe-instances --instance-ids "$iid" \
    --query 'Reservations[0].Instances[0].BlockDeviceMappings[].Ebs.VolumeId' --output text)
  for vol in "${VOLS[@]}"; do
    SIZE=$("${AWS[@]}" ec2 describe-volumes --volume-ids "$vol" \
      --query 'Volumes[0].Size' --output text)
    SNAP=$("${AWS[@]}" ec2 create-snapshot --volume-id "$vol" \
      --description "$TAG $NAME $iid" \
      --tag-specifications "ResourceType=snapshot,Tags=[{Key=Name,Value=$TAG-$NAME},{Key=Rescue,Value=$TAG}]" \
      --query 'SnapshotId' --output text)
    echo "   $vol (${SIZE} GiB) -> $SNAP (creando...)"
    "${AWS[@]}" ec2 wait snapshot-completed --snapshot-ids "$SNAP"
    echo "   $SNAP completed $(date -u +%FT%TZ)"
    [ "$FIRST" -eq 1 ] || echo "," >> "$OUT"; FIRST=0
    cat >> "$OUT" <<EOF
  {"instance_id": "$iid", "instance_name": "$NAME", "volume_id": "$vol", "size_gib": $SIZE, "snapshot_id": "$SNAP", "tag": "$TAG", "completed_utc": "$(date -u +%FT%TZ)"}
EOF
  done
done
echo "]" >> "$OUT"
echo "== snapshot-ebs OK — manifiesto $OUT =="
cat "$OUT"
