-- Transactional QA for W0's reviewable, atomic queue contract.
-- Run only in an isolated QA database after migrations 001-006.
BEGIN;

DO $$
DECLARE
    v_input INTEGER;
    v_inserted INTEGER;
    v_existing INTEGER;
    v_claimed BOOLEAN;
    v_lead_id BIGINT;
    v_count INTEGER;
    v_original_batch TEXT;
    v_status TEXT;
    v_duplicate_input_rejected BOOLEAN := false;
    v_sensitive_batch_rejected BOOLEAN := false;
    v_provisional_key_rejected BOOLEAN := false;
    v_page_limit_rejected BOOLEAN := false;
BEGIN
    SELECT e.input_count, e.inserted_count, e.existing_count
      INTO v_input, v_inserted, v_existing
      FROM raga_ops.enqueue_w0_candidates(
          'RAGA_RETAIL_MX',
          'qa-w0-batch-006-001',
          'qa-w0-exec-006-001',
          '[
            {
              "candidate_key":"li1:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
              "candidate_key_quality":"strong",
              "company_name":"QA Retail Aprobado",
              "snov_email_reveal_ref":"qa-ref-00000601",
              "search_task_hash":"qa-task-00000601",
              "source_query_id":"RAGA_RETAIL_MX_TITLES_01",
              "source_page":1,
              "candidate_payload":{
                "candidate_key":"li1:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
                "candidate_key_quality":"strong",
                "decision":"aprobado",
                "project_code":"RAGA_RETAIL_MX",
                "search_batch_id":"qa-w0-batch-006-001",
                "segmento":"retail_especializado",
                "company_name":"QA Retail Aprobado",
                "first_name":"QA",
                "last_name":"Aprobado"
              }
            },
            {
              "candidate_key":"li1:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
              "candidate_key_quality":"strong",
              "company_name":"QA Retail Revisar",
              "snov_email_reveal_ref":"qa-ref-00000602",
              "search_task_hash":"qa-task-00000602",
              "source_query_id":"RAGA_RETAIL_MX_TITLES_02",
              "source_page":9,
              "candidate_payload":{
                "candidate_key":"li1:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
                "candidate_key_quality":"strong",
                "decision":"revision",
                "project_code":"RAGA_RETAIL_MX",
                "search_batch_id":"qa-w0-batch-006-001",
                "segmento":"importador_por_validar",
                "company_name":"QA Retail Revisar",
                "first_name":"QA",
                "last_name":"Revisar"
              }
            }
          ]'::JSONB
      ) AS e;

    IF (v_input, v_inserted, v_existing) IS DISTINCT FROM (2, 2, 0) THEN
        RAISE EXCEPTION 'First W0 enqueue expected (2,2,0), got (%,%,%)', v_input, v_inserted, v_existing;
    END IF;

    SELECT c.claimed, c.existing_odoo_lead_id
      INTO v_claimed, v_lead_id
      FROM raga_ops.claim_w0_odoo_lead_create(
          'RAGA_RETAIL_MX',
          'li1:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
          'qa-w0-exec-create-006-001'
      ) AS c;
    IF v_claimed IS DISTINCT FROM true OR v_lead_id IS NOT NULL THEN
        RAISE EXCEPTION 'Review candidate must receive exactly one Odoo-create claim';
    END IF;

    IF raga_ops.finish_w0_odoo_lead_create(
        'RAGA_RETAIL_MX',
        'li1:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
        'qa-w0-exec-create-006-001',
        987654321
    ) IS DISTINCT FROM true THEN
        RAISE EXCEPTION 'Claimed review candidate did not finish as odoo_created';
    END IF;

    SELECT count(*)::INTEGER, min(search_batch_id), min(ledger_status)
      INTO v_count, v_original_batch, v_status
      FROM raga_ops.prospect_candidate_ledger
     WHERE project_code = 'RAGA_RETAIL_MX'
       AND candidate_key = 'li1:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
    IF v_count <> 1 OR v_original_batch IS DISTINCT FROM 'qa-w0-batch-006-001' OR v_status IS DISTINCT FROM 'odoo_created' THEN
        RAISE EXCEPTION 'W0 changed/duplicated the review candidate row (count %, batch %, status %)', v_count, v_original_batch, v_status;
    END IF;

    SELECT e.input_count, e.inserted_count, e.existing_count
      INTO v_input, v_inserted, v_existing
      FROM raga_ops.enqueue_w0_candidates(
          'RAGA_RETAIL_MX',
          'qa-w0-batch-006-002',
          'qa-w0-exec-006-002',
          '[
            {
              "candidate_key":"li1:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
              "candidate_key_quality":"strong",
              "company_name":"Changed QA Name Must Be Ignored",
              "snov_email_reveal_ref":"qa-ref-00000603",
              "search_task_hash":"qa-task-00000603",
              "source_query_id":"RAGA_RETAIL_MX_TITLES_01",
              "source_page":1,
              "candidate_payload":{
                "candidate_key":"li1:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
                "candidate_key_quality":"strong",
                "decision":"revision",
                "project_code":"RAGA_RETAIL_MX",
                "search_batch_id":"qa-w0-batch-006-002",
                "segmento":"importador_por_validar",
                "company_name":"Changed QA Name Must Be Ignored"
              }
            }
          ]'::JSONB
      ) AS e;
    IF (v_input, v_inserted, v_existing) IS DISTINCT FROM (1, 0, 1) THEN
        RAISE EXCEPTION 'Repeated W0 enqueue expected (1,0,1), got (%,%,%)', v_input, v_inserted, v_existing;
    END IF;

    BEGIN
        PERFORM 1
          FROM raga_ops.enqueue_w0_candidates(
              'RAGA_RETAIL_MX',
              'qa-w0-batch-006-duplicate',
              'qa-w0-exec-006-duplicate',
              '[
                {"candidate_key":"li1:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc","candidate_key_quality":"strong","company_name":"QA Retail C","snov_email_reveal_ref":"qa-ref-00000604","search_task_hash":"qa-task-00000604","source_query_id":"RAGA_RETAIL_MX_TITLES_01","source_page":1,"candidate_payload":{"candidate_key":"li1:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc","candidate_key_quality":"strong","decision":"revision","project_code":"RAGA_RETAIL_MX","search_batch_id":"qa-w0-batch-006-duplicate","segmento":"retail_especializado","company_name":"QA Retail C"}},
                {"candidate_key":"li1:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc","candidate_key_quality":"strong","company_name":"QA Retail C","snov_email_reveal_ref":"qa-ref-00000605","search_task_hash":"qa-task-00000605","source_query_id":"RAGA_RETAIL_MX_TITLES_02","source_page":2,"candidate_payload":{"candidate_key":"li1:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc","candidate_key_quality":"strong","decision":"revision","project_code":"RAGA_RETAIL_MX","search_batch_id":"qa-w0-batch-006-duplicate","segmento":"retail_especializado","company_name":"QA Retail C"}}
              ]'::JSONB
          );
    EXCEPTION WHEN SQLSTATE '22023' THEN
        v_duplicate_input_rejected := true;
    END;
    IF NOT v_duplicate_input_rejected THEN
        RAISE EXCEPTION 'Duplicate keys in one W0 batch were not rejected';
    END IF;

    BEGIN
        PERFORM 1
          FROM raga_ops.enqueue_w0_candidates(
              'RAGA_RETAIL_MX',
              'qa-w0-batch-006-sensitive',
              'qa-w0-exec-006-sensitive',
              '[
                {"candidate_key":"li1:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd","candidate_key_quality":"strong","company_name":"QA Retail D","snov_email_reveal_ref":"qa-ref-00000606","search_task_hash":"qa-task-00000606","source_query_id":"RAGA_RETAIL_MX_TITLES_01","source_page":1,"candidate_payload":{"candidate_key":"li1:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd","candidate_key_quality":"strong","decision":"revision","project_code":"RAGA_RETAIL_MX","search_batch_id":"qa-w0-batch-006-sensitive","segmento":"retail_especializado","company_name":"QA Retail D"}},
                {"candidate_key":"li1:eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee","candidate_key_quality":"strong","company_name":"QA Retail E","snov_email_reveal_ref":"qa-ref-00000607","search_task_hash":"qa-task-00000607","source_query_id":"RAGA_RETAIL_MX_TITLES_02","source_page":2,"candidate_payload":{"candidate_key":"li1:eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee","candidate_key_quality":"strong","decision":"revision","project_code":"RAGA_RETAIL_MX","search_batch_id":"qa-w0-batch-006-sensitive","segmento":"retail_especializado","company_name":"QA Retail E","email":"qa@example.invalid"}}
              ]'::JSONB
          );
    EXCEPTION WHEN SQLSTATE '22023' THEN
        v_sensitive_batch_rejected := true;
    END;
    IF NOT v_sensitive_batch_rejected THEN
        RAISE EXCEPTION 'Sensitive W0 batch was not rejected';
    END IF;
    IF EXISTS (
        SELECT 1
          FROM raga_ops.prospect_candidate_ledger
         WHERE project_code = 'RAGA_RETAIL_MX'
           AND candidate_key IN (
               'li1:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd',
               'li1:eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee'
           )
    ) THEN
        RAISE EXCEPTION 'An invalid W0 batch partially inserted rows';
    END IF;

    BEGIN
        PERFORM 1
          FROM raga_ops.enqueue_w0_candidates(
              'RAGA_RETAIL_MX',
              'qa-w0-batch-006-provisional',
              'qa-w0-exec-006-provisional',
              '[
                {"candidate_key":"fp1:ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff","candidate_key_quality":"provisional","company_name":"QA Retail F","snov_email_reveal_ref":"qa-ref-00000608","search_task_hash":"qa-task-00000608","source_query_id":"RAGA_RETAIL_MX_TITLES_01","source_page":1,"candidate_payload":{"candidate_key":"fp1:ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff","candidate_key_quality":"provisional","decision":"revision","project_code":"RAGA_RETAIL_MX","search_batch_id":"qa-w0-batch-006-provisional","segmento":"retail_especializado","company_name":"QA Retail F"}}
              ]'::JSONB
          );
    EXCEPTION WHEN SQLSTATE '22023' THEN
        v_provisional_key_rejected := true;
    END;
    IF NOT v_provisional_key_rejected THEN
        RAISE EXCEPTION 'Provisional W0 identity was not rejected';
    END IF;

    BEGIN
        PERFORM 1
          FROM raga_ops.enqueue_w0_candidates(
              'RAGA_RETAIL_MX',
              'qa-w0-batch-006-page-limit',
              'qa-w0-exec-006-page-limit',
              '[
                {"candidate_key":"li1:fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff0","candidate_key_quality":"strong","company_name":"QA Retail fuera de rango","snov_email_reveal_ref":"qa-ref-00000609","search_task_hash":"qa-task-00000609","source_query_id":"RAGA_RETAIL_MX_TITLES_01","source_page":21,"candidate_payload":{"candidate_key":"li1:fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff0","candidate_key_quality":"strong","decision":"revision","project_code":"RAGA_RETAIL_MX","search_batch_id":"qa-w0-batch-006-page-limit","segmento":"retail_especializado","company_name":"QA Retail fuera de rango"}}
              ]'::JSONB
          );
    EXCEPTION WHEN SQLSTATE '22023' THEN
        v_page_limit_rejected := true;
    END;
    IF NOT v_page_limit_rejected THEN
        RAISE EXCEPTION 'Source page 21 was not rejected';
    END IF;
END $$;

ROLLBACK;
