# PostgreSQL operativo de Raga-X

## Estado actual — 20 dic 2026

Las migraciones 001–004 están aplicadas en EC2, base PostgreSQL n8n, dentro del esquema separado raga_ops. La instalación se hizo después de una prueba aislada y un respaldo íntegro. Caddy, n8n y PostgreSQL permanecieron activos/sanos; no se reinició ningún servicio.

Verificación posterior:
- 3 tablas y 4 rutinas en raga_ops.
- 0 filas en prospect_candidate_ledger.
- QA en raga_ops_qa: migraciones 001–004 aplicadas; pruebas SQL 001, 003 y 004 pasaron; cada prueba revierte su transacción y la tabla quedó en 0 filas.
- Integridad del respaldo comprimido verificada con gzip -t; el respaldo permanece solo en EC2 y no se versiona.
- No se hicieron llamadas de escritura a Snov u Odoo y no se importó/activó ningún workflow.

Esto deja desplegada la estructura PostgreSQL, no deja W0/W1 listos para producción. Los nodos no están conectados, no existen credenciales de mínimo privilegio para los workflows y el alta/vinculación de leads en Odoo sigue pendiente. La prueba simultánea de dos sesiones tampoco se ha ejecutado.

## Propósito y alcance

Este paquete define un esquema operativo raga_ops separado de las tablas internas de n8n. No modifica Odoo ni crea campañas ni envía correos. Las migraciones son SQL versionado y no se ejecutan automáticamente al levantar Docker.

## Orden de migración aplicado

1. migrations/001_raga_ops_prospect_candidate_ledger.sql: ledger de candidatos y clave única por proyecto.
2. migrations/002_raga_workflow_run_audit.sql: auditoría agregada de ejecuciones, sin PII.
3. migrations/003_w1_atomic_campaign_batch_reservation.sql: reservas de lotes para W1 y funciones de transición de revelación.
4. migrations/004_w0_atomic_candidate_enqueue.sql: inserción atómica de candidatos aprobados y reconciliados por W0.

Los archivos usan transacciones. psql debe ejecutarse con ON_ERROR_STOP=1 para que cualquier error haga fallar la migración. No conectar n8n con el usuario administrativo de PostgreSQL.

## Evidencia de QA

Base aislada temporal raga_ops_qa en el PostgreSQL de EC2. Se reconstruyó después de corregir la validación de longitud de snov_email_reveal_ref en migration 004. PostgreSQL rechaza cuantificadores regex por encima de 255; se usa una comprobación char_length para 8–512 caracteres y una regex separada para el conjunto de caracteres permitido.

Checks ejecutados:
- tests/001_candidate_ledger_smoke.sql — pasó; el reintento con la misma clave conserva el estado previo.
- tests/003_w1_reservation_from_odoo_candidates.sql — pasó; reserva exacta desde los pares candidate_key/odoo_lead_id y transición de revelación de un solo uso.
- tests/004_w0_atomic_candidate_enqueue.sql — pasó; inserción inicial, repetición no destructiva y rechazo de duplicados dentro de un batch.
- Las tres pruebas usan rollback; al terminar, prospect_candidate_ledger tuvo 0 filas.
- Aún falta el check de concurrencia con dos sesiones independientes.

## Límites de las funciones

La tabla aplica UNIQUE(project_code, candidate_key). W0 usa enqueue_approved_candidates(TEXT,TEXT,TEXT,JSONB) para insertar una tanda reconciliada. La función valida el batch completo, acepta como máximo 2000 perfiles para la configuración actual de dos consultas/20 páginas, y usa ON CONFLICT DO NOTHING; un reintento no cambia el estado de la fila previa. Este tope se debe revisar si cambia el límite de páginas.

W1 reserva exactamente los candidate_key y odoo_lead_id seleccionados por W1 desde Odoo, hasta 30. reserve_campaign_batch(...) no devuelve referencias de revelación. begin_campaign_batch_reveal(...) cambia reserved a revealing una sola vez y después devuelve las referencias. cancel_unrevealed_campaign_batch(...) solo reencola una tanda aún reservada y con conteo consistente. Un intento ambiguo de revelación debe reconciliarse manualmente; el nodo HTTP de Snov no debe tener reintentos automáticos.

002 registra IDs de workflow/ejecución y métricas agregadas sin identidad de prospectos, correos, nombres, mensajes ni referencias de Snov. Los workflows todavía no escriben en esta tabla.

Las migraciones no implementan el alta o vínculo preliminar de crm.lead en Odoo. Tampoco integran nodos W0/W1. El ledger está vacío; ninguna campaña ni mensaje se crea desde estas funciones.

## Credenciales y permisos requeridos

Crear logins distintos, no superusuarios, para W0 y W1 con contraseñas configuradas de forma interactiva. W0 requiere USAGE sobre raga_ops y EXECUTE solamente sobre enqueue_approved_candidates(TEXT,TEXT,TEXT,JSONB). W1 requiere USAGE, SELECT limitado a columnas no sensibles del ledger y EXECUTE solo sobre las tres funciones W1 definidas en migration 003. Ninguno necesita INSERT, UPDATE, DELETE, CREATE ni acceso a tablas internas de n8n.

No se han creado todavía esos roles ni credenciales n8n. No reutilizar el login administrativo n8n en nodos de workflows. El siguiente trabajo de infraestructura es preparar roles de mínimo privilegio, validar sus permisos en QA y crear las credenciales de n8n sin escribir secretos en Markdown, Git o chat.

## Topología PostgreSQL

El servicio Compose postgres está en la red Docker privada backend; el puerto 5432 no se publica al host. Desde n8n se usa postgres:5432 y la base n8n. Las tablas operativas están en el esquema separado raga_ops. No editar .env ni compose.yaml para instalar estas migraciones.

## Próximos pasos

1. Preparar y probar roles PostgreSQL de mínimo privilegio en QA.
2. Crear credenciales W0/W1 en n8n y verificar lecturas/invocaciones seguras.
3. Conectar W0 al ledger solo después de cerrar identidad estable, conciliación completa y alta idempotente del lead preliminar en Odoo.
4. Conectar W1 a las funciones de reserva y revelación; luego hacer pruebas cerradas con la allowlist de QA.
5. Mantener W0/W1 sin publicar y sin acciones de campaña para destinatarios fuera de la allowlist hasta completar QA integral.