#!/usr/bin/env bash
set -Eeuo pipefail

if [[ "${EUID}" -eq 0 ]]; then
  SUDO=""
else
  SUDO="sudo"
fi

if ! grep -q '^ID=ubuntu$' /etc/os-release; then
  echo "Este instalador está preparado para Ubuntu Server LTS. Consulta README.md si elegiste otra distribución." >&2
  exit 1
fi

echo "Instalando Docker Engine y Docker Compose desde el repositorio oficial de Docker..."
${SUDO} apt-get update
${SUDO} apt-get install -y ca-certificates curl
${SUDO} install -m 0755 -d /etc/apt/keyrings
${SUDO} curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
${SUDO} chmod a+r /etc/apt/keyrings/docker.asc

. /etc/os-release
UBUNTU_CODENAME="${UBUNTU_CODENAME:-${VERSION_CODENAME}}"
ARCH="$(dpkg --print-architecture)"
printf 'Types: deb\nURIs: https://download.docker.com/linux/ubuntu\nSuites: %s\nComponents: stable\nArchitectures: %s\nSigned-By: /etc/apt/keyrings/docker.asc\n' \
  "${UBUNTU_CODENAME}" "${ARCH}" | ${SUDO} tee /etc/apt/sources.list.d/docker.sources >/dev/null

${SUDO} apt-get update
${SUDO} apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
${SUDO} systemctl enable --now docker
${SUDO} docker run --rm hello-world

echo
echo "Listo. Para reducir privilegios, este proyecto usa 'sudo docker compose' en sus instrucciones."
echo "No agregues usuarios al grupo docker sin entender que ese grupo equivale prácticamente a acceso root."
