#!/usr/bin/env bash
set -Eeuo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT_DIR}"

if [[ -e .env ]]; then
  echo "Ya existe .env; no lo voy a sobrescribir." >&2
  exit 1
fi

if ! command -v openssl >/dev/null 2>&1; then
  echo "Hace falta openssl para crear secretos aleatorios." >&2
  exit 1
fi

read -r -p "Subdominio completo para n8n (ej. n8n.raga-x.com): " N8N_HOST
read -r -p "Correo para avisos del certificado HTTPS: " LETSENCRYPT_EMAIL
read -r -p "Zona horaria [America/Guatemala]: " GENERIC_TIMEZONE
GENERIC_TIMEZONE="${GENERIC_TIMEZONE:-America/Guatemala}"

if [[ ! "${N8N_HOST}" =~ ^[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]]; then
  echo "El subdominio no parece válido. Usa un nombre DNS completo, por ejemplo n8n.raga-x.com." >&2
  exit 1
fi
if [[ ! "${LETSENCRYPT_EMAIL}" =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]]; then
  echo "El correo no parece válido." >&2
  exit 1
fi

POSTGRES_PASSWORD="$(openssl rand -hex 32)"
N8N_ENCRYPTION_KEY="$(openssl rand -hex 32)"

cat > .env <<EOF
# Secretos locales del servidor. No subir a Git ni enviar por chat.
N8N_HOST=${N8N_HOST}
LETSENCRYPT_EMAIL=${LETSENCRYPT_EMAIL}
GENERIC_TIMEZONE=${GENERIC_TIMEZONE}

# Versiones fijadas para que un despliegue no cambie de versión por sorpresa.
# Confirma la versión usada en n8n Cloud antes de importar workflows.
N8N_VERSION=3.6.8
POSTGRES_VERSION=17-alpine
CADDY_VERSION=2-alpine

POSTGRES_DB=n8n
POSTGRES_USER=n8n
POSTGRES_PASSWORD=${POSTGRES_PASSWORD}
N8N_ENCRYPTION_KEY=${N8N_ENCRYPTION_KEY}

# Configura una URI de S3 después de crear un bucket privado y un rol IAM limitado.
BACKUP_S3_URI=
EOF

chmod 600 .env
echo
echo "Creado .env con permisos 600 y secretos aleatorios."
echo "Guarda N8N_ENCRYPTION_KEY y POSTGRES_PASSWORD en un gestor de secretos de AWS para recuperación."
echo "Antes del despliegue, confirma N8N_VERSION contra la instancia Cloud y verifica el DNS del subdominio."
