#!/usr/bin/env bash
set -Eeuo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT_DIR}"

if [[ ! -f .env ]]; then
  echo "No existe .env." >&2
  exit 1
fi

set -a
# .env se genera con valores sin espacios ni metacaracteres en los secretos.
# shellcheck disable=SC1091
source .env
set +a

BACKUP_DIR="${ROOT_DIR}/backups"
mkdir -p "${BACKUP_DIR}"
chmod 700 "${BACKUP_DIR}"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
DB_BACKUP="${BACKUP_DIR}/postgres-${STAMP}.sql.gz"
N8N_BACKUP="${BACKUP_DIR}/n8n-data-${STAMP}.tar.gz"

echo "Pausando n8n brevemente para tomar un respaldo coherente..."
docker compose stop n8n
restart_n8n() { docker compose start n8n >/dev/null 2>&1 || true; }
trap restart_n8n EXIT

docker compose exec -T postgres pg_dump \
  --no-owner --no-privileges \
  -U "${POSTGRES_USER}" -d "${POSTGRES_DB}" | gzip -9 > "${DB_BACKUP}"

docker run --rm \
  -v raga_n8n_data:/source:ro \
  -v "${BACKUP_DIR}:/backup" \
  alpine:3.22 \
  tar -czf "/backup/$(basename "${N8N_BACKUP}")" -C /source .

restart_n8n
trap - EXIT

echo "Respaldos locales creados:"
ls -lh "${DB_BACKUP}" "${N8N_BACKUP}"

if [[ -n "${BACKUP_S3_URI:-}" ]]; then
  if ! command -v aws >/dev/null 2>&1; then
    echo "AWS CLI no está instalado; los respaldos quedaron solo en el servidor." >&2
    exit 1
  fi
  aws s3 cp "${DB_BACKUP}" "${BACKUP_S3_URI%/}/" --sse AES256
  aws s3 cp "${N8N_BACKUP}" "${BACKUP_S3_URI%/}/" --sse AES256
  echo "Copias cifradas enviadas a ${BACKUP_S3_URI}."
else
  echo "ATENCIÓN: BACKUP_S3_URI está vacío; estos respaldos están solo en el servidor."
  echo "Configura S3 antes de depender de esta rutina para recuperación ante pérdida de EC2."
fi

echo "La clave N8N_ENCRYPTION_KEY no va dentro de estos archivos: consérvala en AWS Secrets Manager/Parameter Store."
