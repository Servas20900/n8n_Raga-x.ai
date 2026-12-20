-- Transactional QA for W0's atomic enqueue contract.
-- Run only in an isolated QA database after migration 004. Rolls back every row.
BEGIN;

DO $$
DECLARE
    v_input INTEGER;
    v_inserted INTEGER;
    v_existing INTEGER;
    v_count INTEGER;
    v_batch TEXT;
    v_duplicate_input_rejected BOOLEAN := false;
    v_invalid_batch_rejected BOOLEAN := false;
BEGIN
    SELECT e.input_count, e.inserted_count, e.existing_count
      INTO v_input, v_inserted, v_existing
      FROM raga_ops.enqueue_approved_candidates(
          'RAGA_RETAIL_MX',
          'qa-w0-batch-001',
          'qa-w0-exec-001',
          '[
            {
              "candidate_key":"li1:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
              "candidate_key_quality":"strong",
              "company_name":"QA Retail Uno",
              "snov_email_reveal_ref":"qa-ref-00000001",
              "search_task_hash":"qa-task-00000001",
              "source_query_id":"RAGA_RETAIL_MX_TITLES_01",
              "source_page":1,
              "candidate_payload":{
                "candidate_key":"li1:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
                "candidate_key_quality":"strong",
                "decision":"aprobado",
                "project_code":"RAGA_RETAIL_MX",
                "search_batch_id":"qa-w0-batch-001",
                "identity_method":"linkedin_slug_sha256_v1",
                "first_name":"QA",
                "last_name":"Uno",
                "job_title":"QA Manager",
                "company_name":"QA Retail Uno"
              }
            },
            {
              "candidate_key":"li1:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
              "candidate_key_quality":"strong",
              "company_name":"QA Retail Dos",
              "snov_email_reveal_ref":"qa-ref-00000002",
              "search_task_hash":"qa-task-00000002",
              "source_query_id":"RAGA_RETAIL_MX_TITLES_02",
              "source_page":2,
              "candidate_payload":{
                "candidate_key":"li1:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
                "candidate_key_quality":"strong",
                "decision":"aprobado",
                "project_code":"RAGA_RETAIL_MX",
                "search_batch_id":"qa-w0-batch-001",
                "identity_method":"linkedin_slug_sha256_v1",
                "first_name":"QA",
                "last_name":"Dos",
                "job_title":"QA Director",
                "company_name":"QA Retail Dos"
              }
            }
          ]'::JSONB
      ) AS e;

    IF (v_input, v_inserted, v_existing) IS DISTINCT FROM (2, 2, 0) THEN
        RAISE EXCEPTION 'First W0 enqueue expected (2,2,0), got (%,%,%)', v_input, v_inserted, v_existing;
    END IF;

    SELECT e.input_count, e.inserted_count, e.existing_count
      INTO v_input, v_inserted, v_existing
      FROM raga_ops.enqueue_approved_candidates(
          'RAGA_RETAIL_MX',
          'qa-w0-batch-002',
          'qa-w0-exec-002',
          '[
            {
              "candidate_key":"li1:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
              "candidate_key_quality":"strong",
              "company_name":"Changed QA Name Must Be Ignored",
              "snov_email_reveal_ref":"qa-ref-00000003",
              "search_task_hash":"qa-task-00000003",
              "source_query_id":"RAGA_RETAIL_MX_TITLES_01",
              "source_page":1,
              "candidate_payload":{
                "candidate_key":"li1:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
                "candidate_key_quality":"strong",
                "decision":"aprobado",
                "project_code":"RAGA_RETAIL_MX",
                "search_batch_id":"qa-w0-batch-002",
                "identity_method":"linkedin_slug_sha256_v1",
                "first_name":"QA",
                "last_name":"Uno",
                "job_title":"Changed QA Title",
                "company_name":"Changed QA Name Must Be Ignored"
              }
            }
          ]'::JSONB
      ) AS e;

    IF (v_input, v_inserted, v_existing) IS DISTINCT FROM (1, 0, 1) THEN
        RAISE EXCEPTION 'Repeated W0 enqueue expected (1,0,1), got (%,%,%)', v_input, v_inserted, v_existing;
    END IF;

    SELECT count(*)::INTEGER, min(search_batch_id)
      INTO v_count, v_batch
      FROM raga_ops.prospect_candidate_ledger
     WHERE project_code = 'RAGA_RETAIL_MX'
       AND candidate_key = 'li1:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
    IF v_count <> 1 OR v_batch IS DISTINCT FROM 'qa-w0-batch-001' THEN
        RAISE EXCEPTION 'Repeated enqueue changed the original row (count %, batch %)', v_count, v_batch;
    END IF;

    BEGIN
        PERFORM 1
          FROM raga_ops.enqueue_approved_candidates(
              'RAGA_RETAIL_MX',
              'qa-w0-duplicate-input',
              'qa-w0-exec-duplicate-input',
              '[
                {"candidate_key":"li1:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc","candidate_key_quality":"strong","company_name":"QA","snov_email_reveal_ref":"qa-ref-00000004","search_task_hash":"qa-task-00000004","source_query_id":"RAGA_RETAIL_MX_TITLES_01","source_page":1,"candidate_payload":{"candidate_key":"li1:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc","candidate_key_quality":"strong","decision":"aprobado","project_code":"RAGA_RETAIL_MX","search_batch_id":"qa-w0-duplicate-input"}},
                {"candidate_key":"li1:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc","candidate_key_quality":"strong","company_name":"QA","snov_email_reveal_ref":"qa-ref-00000005","search_task_hash":"qa-task-00000005","source_query_id":"RAGA_RETAIL_MX_TITLES_02","source_page":2,"candidate_payload":{"candidate_key":"li1:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc","candidate_key_quality":"strong","decision":"aprobado","project_code":"RAGA_RETAIL_MX","search_batch_id":"qa-w0-duplicate-input"}}
              ]'::JSONB
          );
    EXCEPTION WHEN SQLSTATE '22023' THEN
        v_duplicate_input_rejected := true;
    END;
    IF NOT v_duplicate_input_rejected THEN
        RAISE EXCEPTION 'Duplicate candidate keys in one search batch were not rejected';
    END IF;

    BEGIN
        PERFORM 1
          FROM raga_ops.enqueue_approved_candidates(
              'RAGA_RETAIL_MX',
              'qa-w0-invalid-batch',
              'qa-w0-exec-invalid-batch',
              '[
                {"candidate_key":"li1:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd","candidate_key_quality":"strong","company_name":"QA Must Not Insert","snov_email_reveal_ref":"qa-ref-00000006","search_task_hash":"qa-task-00000006","source_query_id":"RAGA_RETAIL_MX_TITLES_01","source_page":1,"candidate_payload":{"candidate_key":"li1:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd","candidate_key_quality":"strong","decision":"aprobado","project_code":"RAGA_RETAIL_MX","search_batch_id":"qa-w0-invalid-batch"}},
                {"candidate_key":"li1:eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee","candidate_key_quality":"strong","company_name":"QA Invalid Payload","snov_email_reveal_ref":"qa-ref-00000007","search_task_hash":"qa-task-00000007","source_query_id":"RAGA_RETAIL_MX_TITLES_02","source_page":2,"candidate_payload":{"candidate_key":"li1:eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee","candidate_key_quality":"strong","decision":"aprobado","project_code":"RAGA_RETAIL_MX","search_batch_id":"qa-w0-invalid-batch","email":"qa@example.invalid"}}
              ]'::JSONB
          );
    EXCEPTION WHEN SQLSTATE '22023' THEN
        v_invalid_batch_rejected := true;
    END;
    IF NOT v_invalid_batch_rejected THEN
        RAISE EXCEPTION 'A W0 batch containing sensitive candidate_payload was not rejected';
    END IF;
    IF EXISTS (
        SELECT 1 FROM raga_ops.prospect_candidate_ledger
         WHERE project_code = 'RAGA_RETAIL_MX'
           AND candidate_key IN (
               'li1:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd',
               'li1:eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee'
           )
    ) THEN
        RAISE EXCEPTION 'An invalid W0 batch partially inserted candidates';
    END IF;
END $$;

ROLLBACK;
