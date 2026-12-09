#!/bin/bash
# restore-to-aws.sh — Restaura en una CUENTA AWS NUEVA desde el respaldo en Drive.
#
# Origen: kit derivado del rescate AWS -> Drive Calamaro 2026-12-09.
# La restauración completa NUNCA se ejecutó en el rescate (no había cuenta
# destino verificada); este script implementa el plan del borrador de
# restauración con los métodos estándar de AWS, en modo --dry-run por defecto.
# NADA se crea sin --apply. Cada fase verifica antes de seguir.
#
# Fases:
#   0. Descarga desde Drive (rclone copy --checksum) + verificación de
#      manifiesto sha256/md5 + rearmado de piezas (cat *.part-* | zstd -d).
#   1. S3: recrear buckets y copiar objetos de vuelta (rclone copy --checksum).
#   2. EBS/EC2: importar snapshots. Opción A (recomendada): recrear volúmenes
#      desde los snapshots EBS si la cuenta destino es la misma o se
#      compartieron los snapshots; Opción B: subir el raw exportado a S3 e
#      importarlo con `aws ec2 import-snapshot` (requiere rol vmimport en la
#      cuenta destino; en el rescate el rol NO era verificable — ver RUNBOOK).
#      Desde snapshot/AMI: crear volumen -> instancia nueva con mismo tipo.
#   3. DynamoDB: importar el export JSON desde S3 (import-table) o restaurar
#      desde PITR si se exportó el backup.
#   4. RDS: restaurar desde el snapshot (restore-db-instance-from-db-snapshot).
#   5. Lambda: recrear función desde el zip + variables de entorno (las
#      variables con secretos se pasan por --env-file local, nunca en el repo).
#   6. ECR: recrear repos y pushear los tars (docker load + push).
#   7. Config: aplicar security groups / VPC / colas desde los JSON de
#      collect-config.sh (revisión manual obligatoria: los IDs cambian).
#
# Uso:
#   restore-to-aws.sh --config restore.env --drive-remote <remote>:<ruta-respaldo> \
#     --region <region> [--apply] [--phase 0,1,2,3,4,5,6,7] [--work-dir ./restore-work]
#   Sin --apply: solo DRY-RUN (imprime lo que haría). Con --apply: ejecuta.
# restore.env (ver config/restore.env.example): valores por nombre, sin secretos.
set -eu
CONFIG=""; DRIVE=""; REGION=""; APPLY=0; PHASES="0,1,2,3,4,5,6,7"; WORK="./restore-work"
while [ $# -gt 0 ]; do
  case "$1" in
    --config) CONFIG="$2"; shift 2;;
    --drive-remote) DRIVE="$2"; shift 2;;
    --region) REGION="$2"; shift 2;;
    --apply) APPLY=1; shift;;
    --phase) PHASES="$2"; shift 2;;
    --work-dir) WORK="$2"; shift 2;;
    *) echo "opción desconocida: $1" >&2; exit 2;;
  esac
done
[ -n "$CONFIG" ] || { echo "falta --config restore.env" >&2; exit 2; }
[ -f "$CONFIG" ] || { echo "no existe $CONFIG (copia config/restore.env.example)" >&2; exit 2; }
[ -n "$DRIVE" ] || { echo "falta --drive-remote <remote>:<ruta-respaldo>" >&2; exit 2; }
[ -n "$REGION" ] || { echo "falta --region" >&2; exit 2; }
# shellcheck disable=SC1090
set -a; . "$CONFIG"; set +a
: "${RCLONE_CONFIG:=$HOME/.config/rclone/rclone.conf}"
: "${AWS_PROFILE:=}"
AWS=(aws --region "$REGION" --output json)
[ -n "$AWS_PROFILE" ] && AWS+=(--profile "$AWS_PROFILE")
mkdir -p "$WORK"
has() { case ",$PHASES," in *",$1,"*) return 0;; *) return 1;; esac; }
run() { if [ "$APPLY" -eq 1 ]; then echo "+ $*"; "$@"; else echo "[dry-run] $*"; fi; }
echo "== restore-to-aws región=$REGION apply=$APPLY fases=$PHASES $(date -u +%FT%TZ) =="
echo "   cuenta destino: $("${AWS[@]}" sts get-caller-identity --query Account --output text)"

if has 0; then
  echo "== fase 0: descarga desde Drive + verificación =="
  run rclone --config "$RCLONE_CONFIG" copy "$DRIVE" "$WORK/download/" --checksum \
    --transfers 1 --checkers 2 --retries 5 --timeout 300s --drive-stop-on-upload-limit
  if [ "$APPLY" -eq 1 ]; then
    # Verificar manifiestos sha256 presentes y rearmar piezas tar.zst.
    find "$WORK/download" -name '*-MANIFEST.txt' | while read -r m; do
      (cd "$(dirname "$m")" && sha256sum -c "$(basename "$m")" | grep -v ': OK$' || echo "manifiesto $(basename "$m"): piezas OK")
    done
    find "$WORK/download" -name '*.tar.zst.part-00' | while read -r p; do
      base="${p%.part-00}"
      cat "$base".part-* | zstd -d -q -c | tar -tf - >/dev/null && echo "rearmado OK (listado): $base"
    done
  fi
fi

if has 1; then
  echo "== fase 1: S3 (recrear buckets + copiar objetos) =="
  # Los nombres de bucket son globales: si el nombre origen está ocupado, usar
  # el nombre nuevo definido en restore.env (S3_BUCKET_MAP, formato viejo=nuevo).
  for d in "$WORK/download/S3"/*/; do
    [ -d "$d" ] || continue
    b=$(basename "$d")
    run "${AWS[@]}" s3api create-bucket --bucket "$b" --region "$REGION" \
      --create-bucket-configuration LocationConstraint="$REGION" || true
    run rclone --config "$RCLONE_CONFIG" copy "$d" ":s3,provider=AWS,env_auth=true,region=$REGION:$b/" \
      --checksum --transfers 1 --checkers 2 --retries 5 --timeout 300s
  done
fi

if has 2; then
  echo "== fase 2: EBS/EC2 =="
  echo "   Opción A: si los snapshots EBS se compartieron a esta cuenta, crear volúmenes:"
  echo "   [dry-run] aws ec2 create-volume --availability-zone \${AZ} --snapshot-id <snap-id> --volume-type gp3"
  echo "   Opción B: importar el raw exportado (requiere rol vmimport en destino):"
  echo "   [dry-run] aws ec2 import-snapshot --disk-container Format=raw,UserBucket={S3Bucket=<bucket>,S3Key=<raw>}"
  echo "   Luego: registrar AMI desde el snapshot y lanzar instancia con el mismo"
  echo "   tipo/subnet/security-group del inventario (IDs nuevos: revisar a mano)."
  echo "   Este script NO lanza instancias automáticamente: ver docs/RESTORE.md fase 2."
fi

if has 3; then
  echo "== fase 3: DynamoDB =="
  for f in "$WORK/download/DynamoDB"/*-describe.json; do
    [ -f "$f" ] || continue
    t=$(basename "$f" -describe.json)
    echo "   tabla $t: crear con el esquema de $f e importar desde S3 (import-table) — revisar a mano"
    run "${AWS[@]}" dynamodb import-table --s3-bucket-source S3Bucket="${DYNAMODB_IMPORT_BUCKET:-}" \
      --input-format DYNAMODB_JSON --table-creation-parameters TableName="$t" \
      --input-compression-type NONE || true
  done
fi

if has 4; then
  echo "== fase 4: RDS =="
  echo "   Restaurar cada snapshot del manifiesto rds-manifest.json:"
  echo "   [dry-run] aws rds restore-db-instance-from-db-snapshot --db-instance-identifier <nuevo-id> --db-snapshot-identifier <snap> --db-instance-class <clase>"
  echo "   Revisar a mano: clase, subnet group, security groups y credenciales (nuevas, nunca reutilizar las de origen)."
fi

if has 5; then
  echo "== fase 5: Lambda =="
  for z in "$WORK/download/Lambda"/*.zip; do
    [ -f "$z" ] || continue
    fn=$(basename "$z" .zip)
    echo "   función $fn: crear desde $z (runtime y handler del get-function JSON en Lambda/)"
    run "${AWS[@]}" lambda create-function --function-name "$fn" --zip-file "fileb://$z" \
      --role "${LAMBDA_ROLE_ARN:-}" --runtime "${LAMBDA_RUNTIME:-python3.12}" \
      --handler "${LAMBDA_HANDLER:-index.handler}" || true
  done
fi

if has 6; then
  echo "== fase 6: ECR =="
  for t in "$WORK/download/ECR"/*.tar; do
    [ -f "$t" ] || continue
    echo "   imagen $t: docker load + tag + push al repo destino (ver docs/RESTORE.md fase 6)"
    if [ "$APPLY" -eq 1 ]; then
      docker load -i "$t"
    else
      echo "[dry-run] docker load -i $t"
    fi
  done
fi

if has 7; then
  echo "== fase 7: Config (revisión manual obligatoria) =="
  echo "   Los JSON de collect-config.sh (Config/) son la referencia para recrear"
  echo "   VPC, subnets, security groups, SQS, SNS y presupuestos. Los IDs de la"
  echo "   cuenta origen NO existen en la destino: recrear y re-mapear a mano."
  ls "$WORK/download/Config" 2>/dev/null || echo "   (sin carpeta Config en la descarga)"
fi

echo "== restore-to-aws fin apply=$APPLY $(date -u +%FT%TZ) =="
[ "$APPLY" -eq 0 ] && echo "DRY-RUN: no se creó nada. Re-ejecutar con --apply para ejecutar."
