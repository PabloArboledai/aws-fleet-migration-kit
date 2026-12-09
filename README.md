# aws-fleet-migration-kit

Kit reutilizable para **rescatar una cuenta AWS completa a Google Drive y
restaurarla en una cuenta AWS nueva**. Derivado del rescate real AWS →
Drive (2026-12-09): snapshots EBS en frío, copia S3, exports DynamoDB/RDS,
ECR y configuración, con subida reanudable a Drive bajo la tormenta HTTP 429
de Google. Todo lo implementado en ese rescate, guardado para respaldar más
cuentas AWS y más servidores completos en el futuro.

> **Nada aquí contiene secretos.** Solo placeholders y rutas por nombre.
> Las credenciales se excluyen del respaldo en claro (ver
> `config/exclude-secrets.txt`) y se regeneran en destino.

## Contenido

| Ruta | Qué hace |
|---|---|
| `scripts/pack-disk.sh` | Empaqueta un árbol/disco en piezas `tar.zst` de 1 GiB con sha256 + manifiesto |
| `scripts/upload-resumable.sh` | Subida reanudable a Drive: probe 10 MB, reintentos, escritor único por IP, `--checksum`, solo `copy` |
| `scripts/verify-drive.sh` | Verifica lo subido: MD5 por pieza, `rclone check`, tamaño remoto |
| `scripts/snapshot-ebs.sh` | Snapshots EBS en frío de instancias paradas + manifiesto JSON |
| `scripts/export-dynamodb.sh` | Export DynamoDB a S3 (requiere PITR) + describes |
| `scripts/dump-rds.sh` | Snapshot RDS + dump lógico opcional (si hay acceso) |
| `scripts/save-ecr.sh` | `docker pull` + `save` de imágenes ECR con sha256 |
| `scripts/collect-config.sh` | Inventario `describe-*` en JSON de toda la cuenta |
| `scripts/restore-to-aws.sh` | Restauración en cuenta nueva desde Drive (dry-run por defecto) |
| `docs/RUNBOOK.md` | El rescate paso a paso, con las lecciones del 2026-12-09 |
| `docs/RESTORE.md` | La restauración fase por fase en la cuenta destino |
| `config/restore.env.example` | Plantilla de configuración de restauración |
| `config/exclude-secrets.txt` | Patrones que nunca se suben a un Drive de terceros |

## Uso rápido

```bash
# 1. Inventario de la cuenta origen
./scripts/collect-config.sh --region <region> --out-dir ./config-aws

# 2. Snapshots en frío (instancias paradas, sin encender nada)
./scripts/snapshot-ebs.sh --region <region> --tag rescate-frio-YYYY-MM-DD-<destino>

# 3. Discos a nivel de archivos: empaquetar y subir
./scripts/pack-disk.sh --name <nodo>-own --out ./stage --chunk 1G /home/<usuario> /etc /opt
./scripts/upload-resumable.sh --dest <remote>:<ruta>/<nodo>/ ./stage/<nodo>-own.tar.zst.part-*

# 4. Servicios gestionados
./scripts/export-dynamodb.sh --region <region> --bucket <bucket-export>
./scripts/dump-rds.sh --region <region> --out-dir ./rds
./scripts/save-ecr.sh --region <region> --out-dir ./ecr

# 5. Verificar antes de dar nada por salvado
./scripts/verify-drive.sh --dest <remote>:<ruta> --manifest <MANIFEST.txt> --local-dir <dir> --size

# 6. Restaurar en una cuenta nueva (dry-run primero, --apply después)
cp config/restore.env.example restore.env   # rellenar con valores destino
./scripts/restore-to-aws.sh --config restore.env --drive-remote <remote>:<ruta> --region <region>
./scripts/restore-to-aws.sh --config restore.env --drive-remote <remote>:<ruta> --region <region> --apply
```

## Reglas del rescate (resumen)

1. **En frío**: no encender instancias paradas. **Nada se borra** hasta
   verificación doble (hash + tamaño), uno por uno.
2. **Solo `rclone copy`, nunca `sync`.**
3. **Un solo escritor por IP de egreso**: el HTTP 429 de Google es por IP,
   no por cuenta. Probe de 10 MB antes de cada pieza; si falla, dormir 600 s.
4. **Piezas de 1 GiB**: las piezas grandes no terminan en una IP 429eada.
5. **Nunca credenciales en claro** a un Drive de terceros.

Detalle completo con evidencia del rescate original: `docs/RUNBOOK.md`.
Restauración fase por fase: `docs/RESTORE.md`.

## Requisitos

`aws` CLI v2, `rclone`, `zstd`, `tar`, `docker` (solo ECR), `bash`, `python3`
(opcional, para el JSON de `pack-disk.sh`). Sin dependencias de red salvo
AWS y el remoto rclone configurado por el operador.
