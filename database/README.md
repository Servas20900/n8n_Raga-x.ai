# PostgreSQL operativo de Raga-X

**Actualizado:** 20 de diciembre de 2026. **Esquema de aplicación:** `raga_ops` en la base `n8n`; separado de las tablas internas de n8n.

## Estado comprobado

- En EC2 están aplicadas las migraciones `001`–`004`. En la base QA aislada pasaron `tests/001`, `tests/003` y `tests/004`; cada check usa rollback. El ledger productivo estaba vacío en la última verificación registrada.
- La migración `005_workflow_idempotency_and_campaign_lifecycle.sql` fue aplicada a un PostgreSQL 17 temporal y aislado en Docker local. Los tests `001`, `003`, `004` y `005` pasaron con rollback; dos sesiones PostgreSQL simultáneas disputando el mismo candidato dieron una reserva y un rechazo. La 005 **todavía no está aplicada en EC2** ni conectada a los workflows.
- `database/bootstrap/001_workflow_roles.psql` define roles separados de mínimo privilegio para W0–W3; no se ha ejecutado. Las credenciales PostgreSQL aún no están creadas en n8n.
- La automatización todavía no está conectada a estas funciones. No se han hecho escrituras nuevas de campañas ni Odoo desde estos cambios.

## Orden de migraciones

1. `001_raga_ops_prospect_candidate_ledger.sql`: identidad fuerte y ledger único por proyecto.
2. `002_raga_workflow_run_audit.sql`: métricas agregadas de ejecución sin PII.
3. `003_w1_atomic_campaign_batch_reservation.sql`: reserva exacta de hasta 30 candidatos y entrega de referencia de revelación de un solo uso.
4. `004_w0_atomic_candidate_enqueue.sql`: inserción de un lote W0 completo y reconciliado.
5. `005_workflow_idempotency_and_campaign_lifecycle.sql`: compuerta atómica antes del alta CRM de W0, preparación/activación/cierre de campañas W1, deduplicación de respuestas W2 y reserva única de tarea de W3.

Las migraciones se ejecutan explícitamente con `psql -v ON_ERROR_STOP=1`; Docker no las aplica automáticamente. Antes de aplicar la 005 en EC2, se debe reconstruir una base aislada `raga_ops_qa`, ejecutar ahí las migraciones `001`–`005` y pasar los tests `001`, `003`, `004` y `005`. Luego se respalda la base activa, se aplica la migración en una sesión controlada y se comprueban esquema, permisos y estado del servicio. No se reinicia Docker ni se toca el esquema interno de n8n.

## Qué añade la migración 005

### W0 — Alta de lead preliminar sin duplicados

- `claim_w0_odoo_lead_create(...)` cambia una identidad `queued` y fuerte a `odoo_pending` con bloqueo de fila. Solo una ejecución obtiene permiso para llamar a `crm.lead.create`.
- `finish_w0_odoo_lead_create(...)` guarda el ID retornado por Odoo y marca `odoo_created`, asociado al mismo candidato y a la ejecución propietaria.
- `flag_w0_odoo_lead_create_for_review(...)` deja un resultado ambiguo en revisión, sin reintentar la creación.
- Si el workflow cae después de que Odoo pudo crear el lead pero antes de guardar su ID, la fila permanece `odoo_pending`; un operador concilia la clave del candidato en Odoo antes de continuar. El sistema no vuelve a crear a ciegas.
- El estado `odoo_created` es el pool preliminar de W0 y no requiere `campaign_batch_id`. Los estados `reserved`, `revealed` y `campaign_enrolled` sí requieren tanda de W1.

### W1 — Estado de la tanda

- Reemplaza la función de reserva de 003 para seleccionar únicamente candidatos `odoo_created` ya ligados al `crm.lead` exacto que W1 leyó. La versión 003 filtraba `queued`, que es el estado previo a que W0 cree el lead, así que no podía consumir el pool acordado.
- Impone un ID de campaña Snov único por proyecto para que W2 no pueda mapear una respuesta a más de una tanda.
- `prepare_campaign_batch(...)` guarda IDs nuevos de lista/campaña y el conteo verificado de destinatarios, sin iniciar el envío.
- `activate_campaign_batch(...)` es una transición separada. La compuerta del workflow y la autorización de producción siguen siendo necesarias; la función no valida por sí sola quién recibe.
- `complete_campaign_batch(...)` cierra una campaña activa después de que W3 confirme estado en Snov.
- `flag_campaign_batch_for_review(...)` evita repetir llamadas externas cuyo resultado sea ambiguo.

`reserve_campaign_batch(...)` y `begin_campaign_batch_reveal(...)` permanecen definidas en la migración 003. W1 tiene un máximo duro de 30 y nunca debe reintentar automáticamente la revelación de un resultado incierto.

### W2 — Respuestas

- `reply_event_ledger` guarda solo hash SHA-256 de evento, IDs de campaña/lote/lead, categoría, estado, ejecución y error técnico codificado; no guarda correos, nombres, asuntos ni cuerpo.
- `claim_reply_event(...)` valida que el ID de campaña coincide con el mismo `campaign_batch_id` activo/completado guardado por W1 y que el `odoo_lead_id` resuelto está reservado dentro de esa tanda. Luego usa la clave única `(project_code, event_key_sha256)` como barrera de reejecución. `finish_reply_event(...)` cierra la clasificación/escritura solo para el mismo lote, lead y ejecución que reclamaron el evento.
- Un evento que queda en `processing` por una interrupción no se reprocesa automáticamente; debe reconciliarse antes de repetir una escritura de CRM.

### W3 — Sin respuesta

- `escalation_claims` impone una sola clave de escalamiento por proyecto, tanda y motivo.
- `claim_no_reply_escalation(...)` solo reclama una tanda `completed` y reserva atómicamente una tarea por proyecto/lote/motivo. `finish_no_reply_escalation(...)` registra el ID de tarea de Odoo.
- Si una llamada a Odoo pudo crear una tarea pero se perdió la respuesta, la reserva no se libera automáticamente; se reconcilia para evitar una tarea duplicada.

## Roles mínimos

El bootstrap crea `raga_w0`, `raga_w1`, `raga_w2` y `raga_w3` sin superusuario, acceso a n8n interno, DDL, escritura directa de tablas o secretos en archivos. Los workflows pueden llamar solo a funciones explícitas y leer las columnas necesarias. W3 lee estados/categorías de respuesta sin acceder a cuerpos o correos en el ledger.

Ejecutar `001_workflow_roles.psql` de manera interactiva con el administrador PostgreSQL **solo después** de aplicar y validar la migración 005 en QA. El archivo solicita las cuatro contraseñas en `psql`; no se deben escribir en argumentos, scripts ni chat. Si el bootstrap se vuelve a ejecutar, vuelve a solicitar/reemplazar contraseñas, por lo que no se debe ejecutar de nuevo para consultar permisos.

Desde n8n en Docker, PostgreSQL es `postgres:5432`, DB `n8n`, esquema de aplicación `raga_ops`. Cada credencial n8n debe usar un rol de workflow distinto. No utilizar el usuario administrativo para nodos Postgres.

## Límites de seguridad

- Migraciones 001–005 solo gestionan el esquema operativo `raga_ops`, no `public`, `n8n` interno, ni Odoo.
- El ledger guarda referencias opacas de Snov en una columna separada; no se copian a métricas, errores o payload de candidato.
- Ningún procedimiento crea o borra registros Odoo, listas, campañas o correos por sí mismo.
- Ninguna función SQL autoriza destinatarios externos. W1 conserva un cierre explícito para QA y otro para operación productiva.
- No borrar datos ya existentes de Odoo ni usar registros históricos como casos de escritura de prueba.

## Siguiente secuencia técnica

1. **Completado localmente:** aplicar 001–005 a un contenedor temporal PostgreSQL 17; tests 001/003/004/005 pasaron con rollback. Dos sesiones independientes reservaron el mismo candidato simultáneamente: quedó un único batch y una única fila reservada; la segunda llamada fue rechazada. Esto valida el SQL local, no el servidor EC2.
2. Aplicar 005 en EC2 con respaldo previo y verificar funciones, constraints, roles mínimos y estado de cero cambios inesperados.
3. Crear credenciales PostgreSQL n8n para W0–W3 sin exponer contraseñas.
4. El usuario confirmó los nueve nombres técnicos Studio de `crm.lead`: `x_studio_project_code`, `x_studio_candidate_key`, `x_studio_search_batch_id`, `x_studio_ingestion_status`, `x_studio_campaign_batch_id`, `x_studio_snov_list_id`, `x_studio_snov_campaign_id`, `x_studio_campaign_status` y `x_studio_reply_category`. Validar por API la lectura y las claves internas de los campos de selección antes de escribir.
5. Conectar primero W0 (claim DB → buscar/crear solo lead preliminar → finalizar DB) y probar repetición/ambigüedad.
6. Conectar W1 a selección exacta de Odoo y reserva; crear borrador de campaña antes de cualquier inicio.
7. Conectar W2/W3 a sus funciones y realizar QA exclusivamente con las tres direcciones personales aprobadas.
