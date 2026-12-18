#!/usr/bin/env bash
set -Eeuo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT_DIR}"

if [[ ! -f .env ]]; then
  echo "No existe .env. Ejecuta primero: ./scripts/init-env.sh" >&2
  exit 1
fi

echo "Revisando la configuración de Docker Compose..."
docker compose config --quiet

echo "Descargando las versiones fijadas en .env..."
docker compose pull

echo "Iniciando n8n, PostgreSQL y Caddy..."
docker compose up -d --remove-orphans

echo
docker compose ps
echo
echo "Consulta los registros con: docker compose logs -f n8n caddy postgres"
