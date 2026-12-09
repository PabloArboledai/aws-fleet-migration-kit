# RUNBOOK — Rescate completo de una cuenta AWS a Google Drive

Kit derivado del rescate real AWS (cuenta origen, `us-east-2`) → Drive de un
tercero, 2026-12-09. Todo lo que aquí se afirma como método se usó ese día;
todo lo que quedó pendiente ese día está marcado como PENDIENTE.

Horas en el rescate original: MST (Ciudad Juárez, UTC-7). Este runbook usa UTC
en los scripts y convierte a local solo para lectura humana.

## 0. Principios (no negociables)

1. **Rescate en FRÍO**: no encender instancias paradas. Un disco parado es un
   disco consistente; un disco en vivo solo da un snapshot crash-consistent.
2. **El snapshot solo en AWS no es rescate.** El rescate existe cuando hay
   copia VERIFICADA fuera de la cuenta origen.
3. **Nada se borra** hasta que cada recurso tenga copia verificada (doble
   verificación: hash + tamaño). Borrado uno por uno, nunca en bloque.
4. **Solo `rclone copy`, nunca `sync`.** Un sync borra en destino lo que falte
   en origen.
5. **Nunca credenciales en claro a un Drive de terceros.** Ver
   `config/exclude-secrets.txt`. Las credenciales se rescatan cifradas aparte
   (age/sops) o se regeneran en destino.
6. **Un solo escritor por IP de egreso.** El HTTP 429 de Google es por IP, no
   por cuenta (ver §5).
7. **Nada se da por salvado sin verificación.** `copy rc=0` es aceptación,
   no entrega. Verificación = `rclone check` + MD5/sha256 por pieza.

## 1. Preparación

```bash
# 1.1 Herramientas en el host que sube (un servidor dentro de la cuenta origen,
#     nunca un local saturado): aws CLI v2, rclone, zstd, docker (solo para ECR).
aws --version; rclone version; zstd --version; docker --version

# 1.2 Config rclone con el remoto Drive destino (nombre por el operador).
#     El archivo de config contiene el token: chmod 600, nunca commitearlo,
#     nunca copiarlo por canales inseguros. En el rescate se copió entre
#     servidores por VPC con scp y la copia temporal se destruyó con shred.
# 1.3 Perfil AWS con permisos de lectura + snapshot/export (ver §6).
# 1.4 Medir espacio libre en el Drive destino: rclone size <remote>:<ruta>
#     En el rescate: 5 TiB totales, ~4 TiB libres verificados antes de empezar.
```

## 2. Inventario (primero, siempre)

```bash
./scripts/collect-config.sh --region <region> --out-dir ./config-aws
# Revisar: instancias y su estado, volúmenes, buckets y su tamaño,
# DynamoDB, RDS, Lambda, ECR, colas. Anotar qué está `available` y qué no:
# lo que no está available no admite snapshot ni dump (caso accounts-db).
```

## 3. Snapshots EBS en frío + AMIs

```bash
./scripts/snapshot-ebs.sh --region <region> --tag rescate-frio-YYYY-MM-DD-<destino>
# Crea un snapshot por volumen de cada instancia stopped, espera a `completed`
# y escribe ebs-snapshots-manifest.json (InstanceId, VolumeId, SnapshotId).
# En el rescate: 5/5 completed (150+150+150+200+150 GiB).
# Opcional: crear AMIs desde los snapshots (aws ec2 register-image) para
# restaurar instancias enteras en vez de volúmenes sueltos.
```

## 4. Discos a nivel de archivos (el contenido, no solo el bloque)

Dos métodos complementarios, ambos usados en el rescate:

### 4a. Directo desde cada servidor (preferido)

Cada servidor vivo sube su propio disco con `upload-resumable.sh` (que
internamente usa `rclone copy --checksum` por árbol). Áreas típicas:
`/etc`, `/var/lib/docker/volumes`, `/root`, `/home/<usuario>`, `/opt`,
datos de app. Excluir siempre `config/exclude-secrets.txt`.

### 4b. Tar por piezas (cuando el disco no se puede leer en vivo o conviene empaquetar)

```bash
./scripts/pack-disk.sh --name <nodo>-own --out ./stage --chunk 1G /home/<usuario> /etc /opt
./scripts/upload-resumable.sh --dest <remote>:<ruta>/<nodo>/ ./stage/<nodo>-own.tar.zst.part-* ./stage/<nodo>-own-MANIFEST.txt
```

## 5. La subida: escritor único, probe y piezas de 1 GiB

Lecciones del 2026-12-09, verificadas en vivo:

| Hecho | Evidencia del rescate |
|---|---|
| 429 de Google es por IP de egreso | Una IP 429eada falló 0/6 piezas en ambas cuentas Drive; otra IP subía bien al mismo tiempo |
| Piezas de 1 GiB, no de 6–28 GiB | Las piezas grandes no terminaron nunca en la IP 429eada |
| Probe 10 MB antes de cada pieza | El probe pasa en ~9 s cuando la IP está sana; si falla, dormir 600 s, máx 6 intentos |
| `bwlimit 8M`, `--transfers 1` | Un solo flujo por escritor; más escritores en paralelo = más 429 |
| Pausa 120 s entre piezas, 300 s entre árboles | Da aire a la cuota de Drive |
| `--drive-stop-on-upload-limit` | Parada limpia ante el límite diario de subida, en vez de errores en cascada |
| Doble slash en destino rompe el MD5 | `rclone md5sum` con `pg//archivo` devuelve vacío (rc=3); normalizar el destino sin slash final |
| `rclone md5sum` sin timeout se cuelga | `timeout 120` + 3 reintentos con 30 s entre ellos |

`upload-resumable.sh` implementa todo esto. Si hay varios servidores, UNO
sube a la vez; los demás esperan ventana (`--lock-host` verifica por SSH que
no haya otro rclone activo). Nunca lanzar dos subidas grandes en paralelo al
mismo Drive.

## 6. S3 → Drive

```bash
# Por bucket, reanudable (--checksum salta lo ya copiado). Un bucket a la vez.
rclone copy --config <cfg> --checksum --bwlimit 10M --transfers 1 --checkers 2 \
  --retries 5 --low-level-retries 10 --timeout 300s --stats 300s \
  --drive-stop-on-upload-limit \
  ":s3,provider=AWS,env_auth=true,region=<region>:<bucket>/" \
  "<remote>:<ruta>/S3/<bucket>/"
rclone check --config <cfg> --one-way ":s3,...:<bucket>/" "<remote>:<ruta>/S3/<bucket>/"
```

Notas del rescate: un bucket con escrituras vivas (CloudTrail) nunca da
`check rc=0` exacto — crecen objetos nuevos durante la copia; verificar por
ventana temporal y anotar la diferencia. El bucket grande (~697 GB) tardó
horas; no lanzar su reintento en paralelo al principal.

## 7. Servicios gestionados

```bash
./scripts/export-dynamodb.sh --region <region> --bucket <bucket-export>
./scripts/dump-rds.sh --region <region> --out-dir ./rds
./scripts/save-ecr.sh --region <region> --out-dir ./ecr
# Lambda: get-function + código zip a Drive (ver informe original §4).
# Config: collect-config.sh (§2) ya guarda ECS/SQS/SNS/Budget/IAM.
```

- DynamoDB: requiere PITR habilitado; export asíncrono a S3, esperar COMPLETED.
- RDS: snapshot solo si la instancia está `available`. Si está
  `inaccessible-encryption-credentials` (caso `accounts-db`): sin snapshot y
  sin dump sin acceso KMS/IAM — documentar como brecha de mayor riesgo, no
  reintentar a ciegas.
- ECR: `docker pull` + `save` por imagen; el rescate lo dejó pendiente por
  host saturado — hacerlo en un host con disco y CPU libres.
- Postgres en contenedores: `pg_dump` por base con el superusuario del
  contenedor (`docker exec <contenedor> pg_dump -U <usuario> -d <db>`),
  comprimir con gzip, subir con verificación MD5. En el rescate: 5 dumps,
  9,26 MB, todos verificados por MD5 en Drive.

## 8. Export EBS → Drive (PENDIENTE en el rescate)

Los snapshots viven dentro de la cuenta origen. Para sacarlos a Drive hace
falta `export-snapshot` (formato raw a S3) y eso requiere el rol `vmimport`
verificable en la cuenta. En el rescate `iam:GetRole` devolvía `AccessDenied`
(no `NoSuchEntity`): falta una identidad con permiso IAM para verificar/crear
`vmimport`. Pasos cuando se resuelva:

```bash
aws ec2 export-snapshot --snapshot-id <snap> --disk-image-format raw \
  --s3-export-location S3Bucket=<bucket>,S3Prefix=rescate-frio-YYYY-MM-DD/
# Esperar a COMPLETED, copiar el raw S3 -> Drive con el método de §6,
# verificar hash, y solo entonces considerar el disco fuera de AWS.
```

## 9. Verificación y cierre

```bash
./scripts/verify-drive.sh --dest <remote>:<ruta> --manifest <MANIFEST.txt> --local-dir <dir-origen> --size
```

Cierre por recurso: `rclone check rc=0` + MD5/sha256 por pieza + tamaño
remoto igual al origen. Solo entonces el recurso entra en la lista de
"borrable uno por uno" (orden sugerido en el rescate: nodos con contenido ya
verificado en otro lado primero, el nodo principal al final, S3 después de
los cómputos). **Ningún recurso se borra en este kit.** El borrado es una
decisión del operador, recurso por recurso, con doble verificación.

## 10. Qué NO hace este kit

- No toca CiverCode ni ninguna configuración ajena al rescate.
- No borra nada en origen ni en destino.
- No guarda ni pide secretos: placeholders y rutas por nombre.
- No restaura solo: `restore-to-aws.sh` es dry-run por defecto (ver
  `docs/RESTORE.md`).
