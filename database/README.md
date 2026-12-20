# PostgreSQL operativo de Raga-X

Este paquete define un esquema `raga_ops` separado de las tablas internas de n8n. No modifica Odoo y no crea campañas ni envía correos. Las migraciones son SQL versionado; no se ejecutan automáticamente al levantar Docker.

## Orden de migración

Aplicar en orden, solo después de comprobar el destino y guardar un respaldo íntegro:

1. `migrations/001_raga_ops_prospect_candidate_ledger.sql`: ledger de candidatos y clave única por proyecto.
2. `migrations/002_raga_workflow_run_audit.sql`: auditoría agregada de ejecuciones, sin PII.
3. `migrations/003_w1_atomic_campaign_batch_reservation.sql`: reservas de lotes para W1 y funciones de transición de revelación.
4. `migrations/004_w0_atomic_candidate_enqueue.sql`: inserción atómica de candidatos aprobados y reconciliados por W0.

Cada archivo usa una transacción. `psql` debe ejecutarse con `ON_ERROR_STOP=1` para que cualquier error haga fallar la migración. No conectes n8n con el usuario administrativo de PostgreSQL.

## QA antes de tocar la base activa

Usar una base aislada temporal en el PostgreSQL de QA o una instancia de prueba. Aplicar las cuatro migraciones y correr:

- `tests/001_candidate_ledger_smoke.sql`
- `tests/003_w1_reservation_from_odoo_candidates.sql`
- `tests/004_w0_atomic_candidate_enqueue.sql`

Los scripts de prueba usan `ROLLBACK`, pero deben correrse en la base aislada, nunca en producción. La prueba concurrente requiere dos sesiones con la misma clave y debe confirmar una sola fila preservando el estado existente.

## Credenciales de workflows

Crear logins distintos para W0 y W1, con contraseñas configuradas de forma interactiva. W0 recibe solo `USAGE` sobre `raga_ops` y `EXECUTE` sobre `enqueue_approved_candidates(TEXT,TEXT,TEXT,JSONB)`. W1 recibe `USAGE`, `SELECT` limitado a columnas no sensibles del ledger y `EXECUTE` sobre las tres funciones de W1 definidas en migración 003. Ninguno necesita `INSERT`, `UPDATE`, `DELETE`, `CREATE` ni acceso a tablas internas de n8n. El nodo de revelación de Snov en W1 debe tener reintentos automáticos desactivados.

## Estado observado en EC2

El 19 dic 2026 se verificó por AWS Systems Manager la instancia `raga-x-n8n` en `us-east-1`: Caddy, n8n y PostgreSQL estaban `Up`; n8n y PostgreSQL reportaban `healthy`. La base PostgreSQL confirmada es `n8n`. El esquema `raga_ops` aún no existía, por lo que las migraciones no se habían aplicado. Antes de migrar, crear un respaldo actual de PostgreSQL y verificar el archivo. El respaldo no debe entrar al repositorio ni compartirse por chat.

## Límites funcionales

Estas migraciones no implementan la creación/vinculación del lead en Odoo, no conectan los nodos de W0/W1 al ledger y no completan W2/W3. Esos pasos tienen que integrarse y probarse con la allowlist QA antes de afirmar que los workflows están listos. Mantener Snov/Odoo inactivos durante la validación del esquema.
