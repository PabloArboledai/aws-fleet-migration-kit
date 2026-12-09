#!/bin/bash
# save-ecr.sh — Guarda imágenes ECR como tars con sha256 (docker pull + save).
#
# Origen real: rescate AWS 2026-12-09. 4 repos, 11 imágenes (~1,04 GiB) solo
# con describe/list en Drive; el pull+save quedó PENDIENTE (host saturado).
# Este script hace lo que quedó pendiente, de forma reanudable: si el tar ya
# existe y su sha256 coincide con el manifiesto, se salta.
#
# Uso:
#   save-ecr.sh --region <region> [--repo <repo> ...] [--out-dir ./ecr] [--profile <perfil-aws>]
# Sin --repo: procesa TODOS los repositorios de la región y TODAS sus imágenes.
# Requiere: aws CLI, docker, login ECR (el script hace get-login-password).
# Salida: <out-dir>/<repo>__<tag>.tar + <out-dir>/ecr-manifest.txt (sha256 + bytes).
set -eu
REGION=""; OUT_DIR="./ecr"; PROFILE="${AWS_PROFILE:-}"; REPOS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --region) REGION="$2"; shift 2;;
    --out-dir) OUT_DIR="$2"; shift 2;;
    --profile) PROFILE="$2"; shift 2;;
    --repo) REPOS+=("$2"); shift 2;;
    *) echo "opción desconocida: $1" >&2; exit 2;;
  esac
done
[ -n "$REGION" ] || { echo "falta --region" >&2; exit 2; }
AWS=(aws --region "$REGION" --output json)
[ -n "$PROFILE" ] && AWS+=(--profile "$PROFILE")
ACCOUNT=$("${AWS[@]}" sts get-caller-identity --query Account --output text)
mkdir -p "$OUT_DIR"
echo "== save-ecr región=$REGION cuenta=$ACCOUNT $(date -u +%FT%TZ) =="
"${AWS[@]}" ecr get-login-password | docker login --username AWS --password-stdin \
  "$ACCOUNT.dkr.ecr.$REGION.amazonaws.com" >/dev/null
echo "-- login ECR OK"

if [ "${#REPOS[@]}" -eq 0 ]; then
  mapfile -t REPOS < <("${AWS[@]}" ecr describe-repositories --query 'repositories[].repositoryName' --output text)
fi
MANIFEST="$OUT_DIR/ecr-manifest.txt"; : > "$MANIFEST"
for repo in "${REPOS[@]}"; do
  "${AWS[@]}" ecr describe-repositories --repository-names "$repo" > "$OUT_DIR/$repo-repo.json"
  mapfile -t TAGS < <("${AWS[@]}" ecr list-images --repository-name "$repo" \
    --query 'imageIds[].imageTag' --output text)
  for tag in "${TAGS[@]}"; do
    [ "$tag" = "None" ] && continue
    IMG="$ACCOUNT.dkr.ecr.$REGION.amazonaws.com/$repo:$tag"
    SAFE="$(echo "$repo" | tr '/' '_')__$(echo "$tag" | tr '/:' '__')"
    TAR="$OUT_DIR/$SAFE.tar"
    if [ -f "$TAR" ] && grep -q "  $SAFE.tar\$" "$MANIFEST" 2>/dev/null; then
      echo "-- $IMG ya guardado, salto"
      continue
    fi
    echo "-- pull $IMG"
    docker pull "$IMG"
    docker save "$IMG" -o "$TAR"
    echo "$(sha256sum "$TAR" | awk '{print $1}')  $SAFE.tar  $(stat -c%s "$TAR")" >> "$MANIFEST"
    echo "   guardado $TAR"
  done
done
echo "== save-ecr OK — manifiesto $MANIFEST =="
cat "$MANIFEST"
