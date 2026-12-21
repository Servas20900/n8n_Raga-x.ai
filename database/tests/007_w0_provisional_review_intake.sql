-- QA contract for migration 007: provisional rows may reach manual-review CRM
-- intake, while replay/idempotency and W1 strong-identity restrictions remain.
-- Run only against an isolated QA database; all rows are rolled back.
BEGIN;

DO $$
DECLARE
    v_input INTEGER;
    v_inserted INTEGER;
    v_existing INTEGER;
    v_claimed BOOLEAN;
    v_lead_id BIGINT;
    v_status TEXT;
    v_quality TEXT;
    v_bad_batch_rejected BOOLEAN := false;
    v_w1_rejected BOOLEAN := false;
BEGIN
    SELECT e.input_count, e.inserted_count, e.existing_count
      INTO v_input, v_inserted, v_existing
      FROM raga_ops.enqueue_w0_candidates(
        'RAGA_RETAIL_MX', 'qa-w0-batch-007-001', 'qa-w0-exec-007-001',
        '[
          {"candidate_key":"li1:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","candidate_key_quality":"strong","company_name":"QA Retail Strong","snov_email_reveal_ref":"qa-ref-00000701","search_task_hash":"qa-task-00000701","source_query_id":"RAGA_RETAIL_MX_TITLES_01","source_page":1,"candidate_payload":{"candidate_key":"li1:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","candidate_key_quality":"strong","decision":"revision","project_code":"RAGA_RETAIL_MX","search_batch_id":"qa-w0-batch-007-001","segmento":"retail_por_validar","company_name":"QA Retail Strong"}},
          {"candidate_key":"fp1:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","candidate_key_quality":"provisional","company_name":"QA Retail Provisional","snov_email_reveal_ref":"qa-ref-00000702","search_task_hash":"qa-task-00000702","source_query_id":"RAGA_RETAIL_MX_TITLES_01","source_page":1,"candidate_payload":{"candidate_key":"fp1:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","candidate_key_quality":"provisional","decision":"revision","project_code":"RAGA_RETAIL_MX","search_batch_id":"qa-w0-batch-007-001","segmento":"retail_por_validar","company_name":"QA Retail Provisional"}}
        ]'::JSONB
      ) AS e;
    IF (v_input, v_inserted, v_existing) IS DISTINCT FROM (2, 2, 0) THEN
        RAISE EXCEPTION 'Expected initial enqueue (2,2,0), got (%,%,%)', v_input, v_inserted, v_existing;
    END IF;

    SELECT l.ledger_status, l.candidate_key_quality INTO v_status, v_quality
      FROM raga_ops.prospect_candidate_ledger l
     WHERE l.project_code = 'RAGA_RETAIL_MX'
       AND l.candidate_key = 'fp1:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
    IF (v_status, v_quality) IS DISTINCT FROM ('review_queued', 'provisional') THEN
        RAISE EXCEPTION 'Provisional candidate did not enter review_queued';
    END IF;

    SELECT c.claimed, c.existing_odoo_lead_id
      INTO v_claimed, v_lead_id
      FROM raga_ops.claim_w0_odoo_lead_create(
        'RAGA_RETAIL_MX',
        'fp1:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
        'qa-w0-create-007-001'
      ) AS c;
    IF v_claimed IS DISTINCT FROM true OR v_lead_id IS NOT NULL THEN
        RAISE EXCEPTION 'Provisional review candidate was not claimed once';
    END IF;
    IF raga_ops.finish_w0_odoo_lead_create(
        'RAGA_RETAIL_MX',
        'fp1:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
        'qa-w0-create-007-001', 987654321
    ) IS DISTINCT FROM true THEN
        RAISE EXCEPTION 'Provisional candidate could not finish Odoo link';
    END IF;

    SELECT c.claimed, c.existing_odoo_lead_id
      INTO v_claimed, v_lead_id
      FROM raga_ops.claim_w0_odoo_lead_create(
        'RAGA_RETAIL_MX',
        'fp1:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
        'qa-w0-create-007-002'
      ) AS c;
    IF v_claimed IS DISTINCT FROM false OR v_lead_id IS DISTINCT FROM 987654321 THEN
        RAISE EXCEPTION 'Replay claimed or recreated an already linked provisional candidate';
    END IF;

    SELECT e.input_count, e.inserted_count, e.existing_count
      INTO v_input, v_inserted, v_existing
      FROM raga_ops.enqueue_w0_candidates(
        'RAGA_RETAIL_MX', 'qa-w0-batch-007-002', 'qa-w0-exec-007-002',
        '[{"candidate_key":"fp1:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","candidate_key_quality":"provisional","company_name":"Changed QA name must be ignored","snov_email_reveal_ref":"qa-ref-00000703","search_task_hash":"qa-task-00000703","source_query_id":"RAGA_RETAIL_MX_TITLES_01","source_page":1,"candidate_payload":{"candidate_key":"fp1:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","candidate_key_quality":"provisional","decision":"revision","project_code":"RAGA_RETAIL_MX","search_batch_id":"qa-w0-batch-007-002","segmento":"retail_por_validar","company_name":"Changed QA name must be ignored"}}]'::JSONB
      ) AS e;
    IF (v_input, v_inserted, v_existing) IS DISTINCT FROM (1, 0, 1) THEN
        RAISE EXCEPTION 'Provisional replay expected (1,0,1), got (%,%,%)', v_input, v_inserted, v_existing;
    END IF;

    BEGIN
        PERFORM * FROM raga_ops.enqueue_w0_candidates(
          'RAGA_RETAIL_MX', 'qa-w0-batch-007-invalid', 'qa-w0-exec-007-invalid',
          '[{"candidate_key":"fp1:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc","candidate_key_quality":"provisional","company_name":"QA Retail Invalid","snov_email_reveal_ref":"qa-ref-00000704","search_task_hash":"qa-task-00000704","source_query_id":"RAGA_RETAIL_MX_TITLES_01","source_page":1,"candidate_payload":{"candidate_key":"fp1:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc","candidate_key_quality":"provisional","decision":"aprobado","project_code":"RAGA_RETAIL_MX","search_batch_id":"qa-w0-batch-007-invalid","segmento":"retail_por_validar","company_name":"QA Retail Invalid"}}]'::JSONB
        );
    EXCEPTION WHEN SQLSTATE '22023' THEN v_bad_batch_rejected := true;
    END;
    IF NOT v_bad_batch_rejected THEN
        RAISE EXCEPTION 'A provisional candidate marked approved was accepted';
    END IF;
    IF EXISTS (SELECT 1 FROM raga_ops.prospect_candidate_ledger WHERE project_code='RAGA_RETAIL_MX' AND candidate_key='fp1:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc') THEN
        RAISE EXCEPTION 'Invalid provisional candidate left a partial ledger row';
    END IF;

    BEGIN
        PERFORM * FROM raga_ops.reserve_campaign_batch(
          'RAGA_RETAIL_MX', 'qa-w1-batch-007', 'qa-w1-exec-007',
          '[{"candidate_key":"fp1:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","odoo_lead_id":987654321}]'::JSONB,
          30
        );
    EXCEPTION WHEN SQLSTATE '22023' THEN v_w1_rejected := true;
    END;
    IF NOT v_w1_rejected THEN
        RAISE EXCEPTION 'W1 reservation accepted a provisional identity';
    END IF;
END $$;

ROLLBACK;
