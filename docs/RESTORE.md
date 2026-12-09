# RESTORE — Restaurar en una cuenta AWS nueva desde el respaldo en Drive

Plan derivado del borrador de restauración del rescate 2026-12-09. **La
restauración completa nunca se ejecutó en el rescate** (no había cuenta
destino verificada): las fases 2–7 son el plan documentado con los métodos
estándar de AWS. Probar cada fase en una cuenta de pruebas antes de la
restauración real. `restore-to-aws.sh` es **dry-run por defecto**; nada se
crea sin `--apply`.

## Requisitos previos

- Cuenta AWS destino con permisos para crear EC2, S3, DynamoDB, RDS, Lambda,
  ECR e IAM (o un rol con esos permisos).
- El respaldo en Drive descargable con rclone (`restore-to-aws.sh --config
  restore.env --drive-remote <remote>:<ruta>`).
- `restore.env` rellenado desde `config/restore.env.example` (nombres y ARNs
  de la cuenta DESTINO, nunca de la origen).
- Credenciales NUEVAS para todo: las credenciales de origen se excluyeron del
  respaldo en claro (ver RUNBOOK §0.5) y no deben reutilizarse.

## Fase 0 — Descarga y rearmado

```bash
./scripts/restore-to-aws.sh --config restore.env --drive-remote <remote>:<ruta> --region <region> --phase 0 --apply
```

1. `rclone copy --checksum` Drive → `./restore-work/download/` (reanudable).
2. Verificar cada `*-MANIFEST.txt` con `sha256sum -c` en su carpeta.
3. Rearmar piezas: `cat <nombre>.tar.zst.part-* | zstd -d | tar -tvf -`
   (listar) y extraer donde corresponda. Si una pieza falla el sha256,
   re-descargarla sola con `rclone copy` — no re-descargar todo.
4. Verificar los MD5 de los dumps y tars con `verify-drive.sh` antes de usarlos.

## Fase 1 — S3

Recrear cada bucket y copiar los objetos de vuelta. Los nombres de bucket son
globales: si el nombre origen está ocupado, elegir uno nuevo y anotar el
mapeo viejo → nuevo (los objetos no cambian, solo el nombre del bucket).
Después: `rclone check` Drive vs S3 destino.

## Fase 2 — EBS / EC2

Dos opciones, en este orden de preferencia:

**A. Snapshots compartidos.** Si los snapshots EBS de origen se compartieron
a la cuenta destino (o se recrearon desde el raw exportado), crear volúmenes
(`create-volume --snapshot-id <snap> --volume-type gp3`), registrar una AMI
desde el snapshot del volumen raíz (`register-image`) y lanzar la instancia
con el mismo tipo de instancia, zona, subnet y security group del inventario
(`Config/ec2-instances.json`). Los IDs de la cuenta origen NO existen en la
destino: recrear VPC/subnets/security groups primero y re-mapear.

**B. Import desde raw.** Subir el archivo raw exportado a un bucket S3 de la
destino y `aws ec2 import-snapshot --disk-container
Format=raw,UserBucket={S3Bucket=<bucket>,S3Key=<raw>}`. Requiere el rol
`vmimport` en la cuenta destino (mismo bloqueo documentado en RUNBOOK §8:
verificar/crear el rol con una identidad con permiso IAM antes de intentarlo).

**C. Desde los tars de archivos.** Si solo se tiene el tar por piezas
(`pack-disk.sh`), levantar una instancia base limpia y extraer el tar encima
(`tar -xvf -`), ajustando usuarios, red y servicios a mano. Es el camino más
lento; usarlo solo si A y B no son posibles.

Verificación: la instancia arranca, el sistema de archivos monta, los
servicios levantan, los datos están donde el inventario dice.

## Fase 3 — DynamoDB

- Si el export JSON está en S3 destino: `import-table` con el esquema del
  `*-describe.json` (tabla, claves, índices). El import es asíncrono.
- Si solo hay describe (tabla vacía en origen): crear la tabla vacía con el
  esquema y listo.
- Verificar conteo de ítems contra el manifiesto de export.

## Fase 4 — RDS

`restore-db-instance-from-db-snapshot` por cada snapshot del manifiesto
`rds-manifest.json`, con clase de instancia, subnet group y security groups
de la cuenta destino. Credenciales de administrador NUEVAS. Si la instancia
origen no tenía snapshot (caso `accounts-db` del rescate), no hay nada que
restaurar: recrear la base vacía y cargar el dump lógico si existe; si no
existe ni snapshot ni dump, el dato se perdió — documentarlo, no inventarlo.

## Fase 5 — Lambda

Recrear cada función desde su zip (`Lambda/<función>-code.zip`) con el
runtime y handler del `get-function` JSON, el rol IAM destino y las variables
de entorno (las que tenían secretos se rellenan con valores nuevos desde el
almacén de secretos del operador, nunca desde el respaldo).

## Fase 6 — ECR

Recrear los repositorios, `docker load` de cada `*.tar` y `docker push` con
el tag original. Verificar con `describe-images` en destino.

## Fase 7 — Config

Los JSON de `collect-config.sh` son la referencia para recrear VPC, subnets,
security groups, SQS, SNS y presupuestos. Revisión manual obligatoria: los
IDs cambian, las referencias entre recursos hay que re-mapearlas a mano.

## Orden sugerido y verificación final

Config (VPC/red) → S3 → ECR → DynamoDB → RDS → Lambda → EC2/EBS. Al final:
inventario destino comparado línea por línea con el inventario origen
(`config-aws/`), pruebas de humo por servicio (la app responde, la base
responde, los jobs corren) y solo entonces dar por restaurado el sistema.
