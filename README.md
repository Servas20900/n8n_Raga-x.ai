# n8n Raga Automation

Base de despliegue de n8n en AWS EC2 con Docker Compose, PostgreSQL y HTTPS automático por Caddy.

Esta carpeta contiene infraestructura y operación del servidor. No contiene workflows de Raga-X, credenciales de Snov.io/Odoo ni datos de prospectos. Levantar los contenedores no crea ni lanza campañas.

## Arquitectura

```text
Snov.io / Odoo
      ↕ HTTPS (webhooks y API)
Subdominio → Elastic IP de AWS → Caddy con certificado TLS
                                  ↓ red privada de Docker
                              n8n → PostgreSQL
```

- `caddy`: publica HTTPS y renueva el certificado automáticamente.
- `n8n`: ejecuta workflows; su puerto 5678 queda solo dentro de Docker.
- `postgres`: guarda workflows, credenciales cifradas y ejecuciones; no publica el puerto 5432.
- `redis`: no se incluye porque el proyecto comienza con un solo proceso n8n. Se agrega si más adelante se adopta queue mode con workers.
- Los registros de Docker tienen límites de tamaño para evitar que crezcan sin control.

## Requisitos AWS sugeridos

- EC2 Linux LTS, inicialmente 2 vCPU y 4 GiB RAM. Para más concurrencia o tareas pesadas, subir a 8 GiB.
- Volumen EBS gp3 de 40–60 GiB; se puede ampliar si las métricas de uso lo requieren.
- Security Group: entrada TCP 80 y 443 desde Internet. SSH TCP 22 solo desde una IP administrativa /32, o administración por AWS Systems Manager. No abrir 5678, 5432 ni 6379.
- Elastic IP asociada a la instancia.
- Registro DNS A para el subdominio `n8n.raga-x.com`, dirigido a la Elastic IP. En Cloudflare, este registro se configura como Solo DNS para que Caddy gestione directamente el certificado HTTPS. No es necesario cambiar el dominio raíz ni los registros del sitio web.
- Bucket S3 privado para respaldos, cifrado activado, retención configurada y rol IAM de la EC2 limitado a ese bucket. No usar claves AWS permanentes en `.env`.
- Para mayor resiliencia de base de datos, usar RDS PostgreSQL en subred privada. Para reducir costos al inicio, se puede mantener PostgreSQL en el mismo EC2 con respaldos fuera del servidor.

## Instalación inicial en Ubuntu Server

Los comandos siguientes se ejecutan en la EC2, una vez que el subdominio apunta a la Elastic IP y los puertos 80/443 están permitidos.

1. Clonar este repositorio en `/opt/raga-n8n` (o la ruta que prefieras):

   ```bash
   sudo mkdir -p /opt/raga-n8n
   sudo chown "$USER":"$USER" /opt/raga-n8n
   cd /opt/raga-n8n
   git clone <URL_DEL_REPOSITORIO> .
   ```

2. Instalar Docker Engine y Compose desde el repositorio oficial:

   ```bash
   chmod +x scripts/*.sh
   ./scripts/install-docker-ubuntu.sh
   ```

3. Crear la configuración privada y las claves aleatorias:

   ```bash
   ./scripts/init-env.sh
   ```

   Indica `n8n.raga-x.com` y un correo válido para el certificado TLS. El script crea `.env` con permisos restringidos y no reemplaza un archivo existente.

4. Antes de desplegar, abre `.env` en el servidor y confirma `N8N_VERSION`. Para migrar desde n8n Cloud, conviene revisar la versión usada allí y probar los workflows importados en la instancia nueva antes de activar automatizaciones.

5. Desplegar:

   ```bash
   sudo docker compose up -d
   sudo docker compose ps
   sudo docker compose logs --tail=100 n8n caddy postgres
   ```

   Para reinicios posteriores también puedes ejecutar `sudo ./scripts/deploy.sh`. No uses `docker compose down -v`: la opción `-v` elimina los volúmenes persistentes.

6. Cuando Caddy haya obtenido el certificado, abrir `https://<tu-subdominio>` e inicializar el usuario propietario de n8n con una contraseña fuerte.

## Configuración relevante de n8n

El Compose configura `N8N_WEBHOOK_URL`, `N8N_EDITOR_BASE_URL`, `N8N_PROXY_HOPS=1`, HTTPS, la zona horaria `America/Guatemala`, PostgreSQL y pruning de ejecuciones a 14 días. La URL pública es necesaria para que Snov.io pueda llamar los webhooks de respuesta después de la migración.

La clave `N8N_ENCRYPTION_KEY` debe conservarse en AWS Secrets Manager o Parameter Store. No la cambies después de guardar credenciales: sin la clave original las credenciales existentes no se pueden descifrar.

Los workflows exportados desde Cloud no trasladan sus secretos de credenciales. Se deben recrear/reautorizar en el servidor, asignar a los nodos y actualizar en Snov.io las URL de webhook. Mantén las campañas desactivadas durante la migración y prueba solo con la lista QA y los tres correos internos autorizados por el proyecto. Evita que Cloud y EC2 procesen el mismo webhook a la vez.

## Respaldos

El script `scripts/backup.sh` detiene n8n brevemente, crea un `pg_dump` y un archivo del volumen de datos de n8n, y luego vuelve a iniciar n8n. Si se define `BACKUP_S3_URI` en `.env`, también copia esos dos archivos al bucket con cifrado del lado de S3.

```bash
sudo ./scripts/backup.sh
```

Configura un rol IAM con permisos mínimos de escritura en el bucket, instala AWS CLI en la EC2 y asigna un `BACKUP_S3_URI` como `s3://nombre-del-bucket/raga-n8n/prod`. Define en S3 una regla de ciclo de vida para la retención acordada. Los respaldos locales no bastan si se pierde la instancia. La clave de cifrado no se incluye en los archivos y debe respaldarse en el gestor de secretos.

Hay ejemplos de política IAM de escritura limitada y ciclo de vida de 30 días en `aws/`. Sustituye el nombre del bucket y el prefijo para que coincidan exactamente con `BACKUP_S3_URI` antes de aplicarlos. Trata los archivos de respaldo como información sensible y limita quién puede leerlos; el archivo del volumen puede contener configuración privada.

Para programarlo diariamente a las 03:15 UTC, instala el timer de systemd. La unidad asume que el repo está en `/opt/raga-n8n`; ajusta esa ruta dentro de `systemd/raga-n8n-backup.service` si lo clonaste en otra ubicación:

```bash
sudo cp systemd/raga-n8n-backup.service systemd/raga-n8n-backup.timer /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now raga-n8n-backup.timer
systemctl list-timers raga-n8n-backup.timer
```

Instálalo después de configurar y probar el destino S3. Si S3 no está configurado, el script avisará que el respaldo quedó solo en el servidor.

Prueba periódicamente restaurar los archivos en una instancia aislada. Un respaldo que nunca se ha restaurado no confirma que la recuperación funcione.

## Actualizaciones

La versión de n8n está fijada exactamente en `.env`; PostgreSQL y Caddy están limitados a su versión mayor/alpine. Para actualizar, primero realizar y verificar un respaldo; después cambiar una versión de forma deliberada, desplegar y revisar `docker compose ps` y los registros. No cambiar simultáneamente n8n, PostgreSQL y Docker durante una prueba de migración.

## Operación pendiente antes de producción

- Crear EC2, Elastic IP, DNS y reglas del Security Group.
- Decidir PostgreSQL local o RDS según presupuesto y recuperación requerida.
- Crear bucket, rol IAM y política de retención; validar restauración.
- Confirmar versión de n8n Cloud y completar el cambio de credenciales/webhooks.
- Importar y probar cada workflow sin campañas a prospectos externos.
- Configurar alertas de EC2, memoria, espacio en disco y disponibilidad del servicio.
