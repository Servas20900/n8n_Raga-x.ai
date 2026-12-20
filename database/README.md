# PostgreSQL operativo de Raga-X

**Actualizado:** 20 de diciembre de 2026. **Esquema de aplicación:** `raga_ops` en la base `n8n`; separado de las tablas internas de n8n. Los cambios remotos descritos aquí se hicieron en el PostgreSQL del EC2 por AWS Systems Manager; el Docker local no se usó para desplegarlos.

## Estado comprobado

- En el PostgreSQL del EC2 están aplicadas las migraciones `001`–`006`. La migración 006 se instaló el 20 de diciembre de 2026, después de guardar `backups/w0-pre-006-20261220.dump` (5.4 MiB, permisos `0600`). El archivo se conservó en el EC2; no se copió a GitHub. La prueba `database/tests/006_w0_reviewable_candidate_enqueue.sql` pasó en PostgreSQL del EC2 y terminó con `ROLLBACK`; la tabla `raga_ops.prospect_candidate_ledger` quedó con 0 filas. Se verificaron la existencia de `enqueue_w0_candidates(...)` y el permiso `EXECUTE` de `raga_w0`. Esto valida la función SQL, no la integración de n8n ni las escrituras en Odoo.
- La 005 se había aplicado el 20 de diciembre de 2026 mediante AWS Systems Manager, con respaldo previo verificado: `backups/pre-005-20261220T042049Z.dump` (5,681,833 bytes). El comando SSM `068d6b2c-86f1-4577-8307-18276d0cbb28` terminó con código 0. Se comprobaron `raga_ops.escalation_claims` y `raga_ops.reply_event_ledger`; esto no significa que los workflows ya estén conectados.
- La migración 005 y sus pruebas `001`, `003`, `004` y `005` también habían pasado en PostgreSQL 17 temporal local, incluida la carrera concurrente. Esa validación local es distinta del despliegue remoto: la instalación efectiva se hizo en el PostgreSQL del EC2 por SSM, sin usar ni modificar el Docker local.
- `database/bootstrap/001_workflow_roles.psql` define roles separados de mínimo privilegio para W0–W3. Los cuatro roles se crearon en el PostgreSQL del EC2 por SSM (comando `ee0dc413-3fb1-4d9d-a06c-4cf09127beeb`, código 0), y los permisos se verificaron con `e945ddf3-e7ce-48b7-adff-1b8fe143fd6b`. El usuario configuró sus contraseñas interactivamente en el EC2; no se guardaron en archivos ni en este documento. Al revisar la lista de credenciales del proyecto Personal de n8n el 20 de diciembre de 2026, solo aparecieron Snov y Odoo; no apareció ninguna credencial PostgreSQL. Por tanto, las credenciales PostgreSQL W0–W3 no están verificadas como disponibles para los workflows actuales. W0 no tiene grants directos de lectura a tablas.
- La validación Odoo de solo lectura confirmó en `crm.lead` los nueve campos Studio y las claves de selección documentadas abajo. Aún faltan las comprobaciones de acceso/permisos del usuario n8n y los IDs técnicos de Juan y de la etapa de Odoo.
- La automatización todavía no está conectada a estas funciones. No se han hecho escrituras nuevas de campañas ni Odoo desde estos cambios.

## Orden de migraciones

1. `001_raga_ops_prospect_candidate_ledger.sql`: identidad fuerte y ledger único por proyecto.
2. `002_raga_workflow_run_audit.sql`: métricas agregadas de ejecución sin PII.
3. `003_w1_atomic_campaign_batch_reservation.sql`: reserva exacta de hasta 30 candidatos y entrega de referencia de revelación de un solo uso.
4. `004_w0_atomic_candidate_enqueue.sql`: inserción de un lote W0 completo y reconciliado.
5. `005_workflow_idempotency_and_campaign_lifecycle.sql`: compuerta atómica antes del alta CRM de W0, preparación/activación/cierre de campañas W1, deduplicación de respuestas W2 y reserva única de tarea de W3.
6. `006_w0_reviewable_candidate_enqueue.sql`: acepta en el ledger candidatos `aprobado` o `revision` con identidad fuerte, para que ambos puedan recibir un lead preliminar `needs_review` en Odoo. Se instaló y se probó en EC2 el 20 de diciembre de 2026. W1 sigue bloqueado hasta la aprobación humana en Odoo.

Las migraciones se ejecutan explícitamente con `psql -v ON_ERROR_STOP=1`; Docker no las aplica automáticamente. Las 005 y 006 se aplicaron a la base `n8n` del EC2 por SSM, después de respaldos verificados, y se comprobaron sus relaciones y permisos. No se reinició Docker ni se tocó el esquema interno de n8n. Los cuatro roles mínimos y sus contraseñas existen; la lista visible del proyecto n8n actual no muestra las credenciales PostgreSQL, por lo que no se da por hecha la conexión desde W0. Esto habilita el esquema SQL, no la integración del workflow.

## Qué añade la migración 005

### W0 — Alta de lead preliminar sin duplicados

- `claim_w0_odoo_lead_create(...)` cambia una identidad `queued` y fuerte a `odoo_pending` con bloqueo de fila. Solo una ejecución obtiene permiso para llamar a `crm.lead.create`.
- `finish_w0_odoo_lead_create(...)` guarda el ID retornado por Odoo y marca `odoo_created`, asociado al mismo candidato y a la ejecución propietaria.
- `flag_w0_odoo_lead_create_for_review(...)` deja un resultado ambiguo en revisión, sin reintentar la creación.
- Si el workflow cae después de que Odoo pudo crear el lead pero antes de guardar su ID, la fila permanece `odoo_pending`; un operador concilia la clave del candidato en Odoo antes de continuar. El sistema no vuelve a crear a ciegas.
- El estado `odoo_created` es el pool preliminar de W0 y no requiere `campaign_batch_id`. Los estados `reserved`, `revealed` y `campaign_enrolled` sí requieren tanda de W1.
- La migración 006 extiende el encolado a candidatos con decisión `revision` y clave fuerte. Tanto los candidatos `aprobado` como los de `revision` se crean inicialmente con `x_studio_ingestion_status=needs_review`; W1 requiere que una persona cambie el campo a `ready_for_campaign`. Se instaló y se probó en EC2 con rollback; el ledger quedó sin filas.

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

Los roles están configurados. **No volver a ejecutar** `001_workflow_roles.psql`: además de los grants, el bootstrap puede reemplazar contraseñas. Las contraseñas se escribieron solo dentro de la sesión remota interactiva y no se guardaron en argumentos, scripts, archivos ni chat. Al revisar el proyecto n8n actual, solo estaban visibles Snov y Odoo. Crear o compartir la credencial Postgres `RAGA | PostgreSQL | W0` en ese proyecto; los campos son host `postgres`, puerto `5432`, base `n8n`, usuario `raga_w0` y la contraseña que ya configuró el usuario. No copiar la contraseña a archivos, GitHub ni chat. El bootstrap y sus grants no se ejecutaron en el Docker local.

Desde el contenedor n8n del **EC2**, PostgreSQL se alcanza como `postgres:5432`, DB `n8n`, esquema de aplicación `raga_ops`, porque ambos servicios comparten la red de Compose remota. Esto no describe el Docker local de la computadora. Cada credencial n8n debe usar un rol de workflow distinto. No utilizar el usuario administrativo para nodos Postgres.

## Límites de seguridad

- Migraciones 001–005 solo gestionan el esquema operativo `raga_ops`, no `public`, `n8n` interno, ni Odoo.
- El ledger guarda referencias opacas de Snov en una columna separada; no se copian a métricas, errores o payload de candidato.
- Ningún procedimiento crea o borra registros Odoo, listas, campañas o correos por sí mismo.
- Ninguna función SQL autoriza destinatarios externos. W1 conserva un cierre explícito para QA y otro para operación productiva.
- No borrar datos ya existentes de Odoo ni usar registros históricos como casos de escritura de prueba.

## Siguiente secuencia técnica

1. **Migraciones 001–006 instaladas en EC2.** La prueba 006 de encolado, claim y finish pasó en EC2 con rollback; el ledger sigue en cero filas. La carrera concurrente 001–005 se probó en PostgreSQL temporal local, no se repitió en EC2.
2. **Completado en EC2 por SSM:** crear los roles W0–W3 y verificar `CONNECT`, `USAGE`, los grants de columnas y las funciones permitidas. Evidencia: comando de bootstrap `ee0dc413-3fb1-4d9d-a06c-4cf09127beeb`; consulta de permisos `e945ddf3-e7ce-48b7-adff-1b8fe143fd6b`.
3. **Bloqueado para integración:** los roles y contraseñas de PostgreSQL existen en EC2. Al revisar el proyecto actual de n8n, la lista visible solo muestra las credenciales Snov y Odoo; no se ve `RAGA | PostgreSQL | W0`. Antes de importar/ejecutar W0 hay que crear o compartir en este proyecto la credencial PostgreSQL con host `postgres`, puerto `5432`, base `n8n`, usuario `raga_w0` y la contraseña ya configurada por el usuario en EC2. No pegar esa contraseña en chat ni archivos.
4. **Completado en solo lectura:** Odoo confirmó por API en `crm.lead` los nueve campos `x_studio_project_code`, `x_studio_candidate_key`, `x_studio_search_batch_id`, `x_studio_ingestion_status`, `x_studio_campaign_batch_id`, `x_studio_snov_list_id`, `x_studio_snov_campaign_id`, `x_studio_campaign_status` y `x_studio_reply_category`, junto con las claves configuradas de sus tres selecciones. Aún faltan verificar permisos de escritura del usuario de integración y los IDs técnicos de Juan/etapa.
5. Conectar primero W0 (claim DB → buscar/crear solo lead preliminar → finalizar DB) y probar repetición/ambigüedad.
6. Conectar W1 a selección exacta de Odoo y reserva; crear borrador de campaña antes de cualquier inicio.
7. Conectar W2/W3 a sus funciones y realizar QA exclusivamente con las tres direcciones personales aprobadas.
