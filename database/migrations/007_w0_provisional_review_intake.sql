-- W0 permits provisional Snov candidates into Odoo for manual review only.
-- Strong LinkedIn-keyed candidates remain the only candidates eligible for W1.
-- Apply only to the dedicated EC2 raga_ops schema after a verified backup.
BEGIN;

ALTER TABLE raga_ops.prospect_candidate_ledger
    DROP CONSTRAINT IF EXISTS prospect_candidate_ledger_ledger_status_check;
ALTER TABLE raga_ops.prospect_candidate_ledger
    ADD CONSTRAINT prospect_candidate_ledger_ledger_status_check
    CHECK (ledger_status IN (
        'qa_test', 'queued', 'review_queued', 'odoo_pending', 'reserved',
        'revealed', 'odoo_created', 'campaign_enrolled', 'suppressed',
        'manual_review', 'failed'
    ));

CREATE OR REPLACE FUNCTION raga_ops.enqueue_w0_candidates(
    p_project_code TEXT,
    p_search_batch_id TEXT,
    p_n8n_execution_id TEXT,
    p_candidates JSONB
)
RETURNS TABLE (input_count INTEGER, inserted_count INTEGER, existing_count INTEGER)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, raga_ops
AS $$
DECLARE
    v_input_count INTEGER;
    v_inserted_count INTEGER;
BEGIN
    IF p_project_code IS DISTINCT FROM 'RAGA_RETAIL_MX' THEN
        RAISE EXCEPTION 'unsupported_project_code' USING ERRCODE = '22023';
    END IF;
    IF p_search_batch_id IS NULL OR length(btrim(p_search_batch_id)) = 0 OR length(p_search_batch_id) > 128 THEN
        RAISE EXCEPTION 'invalid_search_batch_id' USING ERRCODE = '22023';
    END IF;
    IF p_n8n_execution_id IS NULL OR length(btrim(p_n8n_execution_id)) = 0 OR length(p_n8n_execution_id) > 128 THEN
        RAISE EXCEPTION 'invalid_n8n_execution_id' USING ERRCODE = '22023';
    END IF;
    IF p_candidates IS NULL OR jsonb_typeof(p_candidates) IS DISTINCT FROM 'array' THEN
        RAISE EXCEPTION 'candidates_must_be_a_json_array' USING ERRCODE = '22023';
    END IF;

    v_input_count := jsonb_array_length(p_candidates);
    IF v_input_count > 2000 THEN
        RAISE EXCEPTION 'candidate_batch_exceeds_2000' USING ERRCODE = '22023';
    END IF;

    -- Validate the whole batch before writing. Provisional candidates must
    -- have a deterministic fp1 fingerprint and remain in review_queued.
    IF EXISTS (
        SELECT 1
          FROM jsonb_array_elements(p_candidates) AS input(item)
         WHERE jsonb_typeof(item) IS DISTINCT FROM 'object'
            OR jsonb_typeof(item->'candidate_key') IS DISTINCT FROM 'string'
            OR jsonb_typeof(item->'candidate_key_quality') IS DISTINCT FROM 'string'
            OR NOT (
                (item->>'candidate_key_quality' = 'strong'
                 AND item->>'candidate_key' ~ '^li1:[0-9a-f]{64}$')
                OR
                (item->>'candidate_key_quality' = 'provisional'
                 AND item->>'candidate_key' ~ '^fp1:[0-9a-f]{64}$')
            )
            OR jsonb_typeof(item->'company_name') IS DISTINCT FROM 'string'
            OR length(btrim(COALESCE(item->>'company_name', ''))) = 0
            OR length(COALESCE(item->>'company_name', '')) > 512
            OR jsonb_typeof(item->'snov_email_reveal_ref') IS DISTINCT FROM 'string'
            OR char_length(COALESCE(item->>'snov_email_reveal_ref', '')) NOT BETWEEN 8 AND 512
            OR COALESCE(item->>'snov_email_reveal_ref', '') !~ '^[A-Za-z0-9._~%+=:-]+$'
            OR jsonb_typeof(item->'search_task_hash') IS DISTINCT FROM 'string'
            OR length(btrim(COALESCE(item->>'search_task_hash', ''))) = 0
            OR length(COALESCE(item->>'search_task_hash', '')) > 256
            OR jsonb_typeof(item->'source_query_id') IS DISTINCT FROM 'string'
            OR length(btrim(COALESCE(item->>'source_query_id', ''))) = 0
            OR length(COALESCE(item->>'source_query_id', '')) > 128
            OR jsonb_typeof(item->'source_page') IS DISTINCT FROM 'number'
            OR COALESCE(item->>'source_page', '') !~ '^[1-9][0-9]*$'
            OR length(COALESCE(item->>'source_page', '')) > 2
            OR CASE
                   WHEN COALESCE(item->>'source_page', '') ~ '^[1-9][0-9]{0,1}$'
                   THEN (item->>'source_page')::INTEGER > 20
                   ELSE true
               END
            OR jsonb_typeof(item->'candidate_payload') IS DISTINCT FROM 'object'
            OR octet_length(COALESCE(item->'candidate_payload', '{}'::jsonb)::TEXT) > 16384
            OR item->'candidate_payload'->>'candidate_key' IS DISTINCT FROM item->>'candidate_key'
            OR item->'candidate_payload'->>'candidate_key_quality' IS DISTINCT FROM item->>'candidate_key_quality'
            OR item->'candidate_payload'->>'project_code' IS DISTINCT FROM p_project_code
            OR item->'candidate_payload'->>'search_batch_id' IS DISTINCT FROM p_search_batch_id
            OR item->'candidate_payload'->>'company_name' IS DISTINCT FROM item->>'company_name'
            OR item->'candidate_payload'->>'segmento' IS NULL
            OR item->'candidate_payload'->>'segmento' = 'fuera_icp'
            OR item->'candidate_payload'->>'decision' IS NULL
            OR item->'candidate_payload'->>'decision' NOT IN ('aprobado', 'revision')
            OR (item->>'candidate_key_quality' = 'provisional'
                AND item->'candidate_payload'->>'decision' IS DISTINCT FROM 'revision')
            OR EXISTS (
                SELECT 1
                  FROM jsonb_object_keys(CASE WHEN jsonb_typeof(item) = 'object' THEN item ELSE '{}'::jsonb END) AS item_key(k)
                 WHERE lower(k) IN (
                     'email', 'email_address', 'email_and_hidden_info_reveal',
                     'hidden_info', 'linkedin_url', 'snov_email_reveal_ref_url'
                 )
            )
            OR EXISTS (
                SELECT 1
                  FROM jsonb_object_keys(CASE WHEN jsonb_typeof(item->'candidate_payload') = 'object' THEN item->'candidate_payload' ELSE '{}'::jsonb END) AS payload_key(k)
                 WHERE lower(k) IN (
                     'email', 'email_address', 'email_and_hidden_info_reveal',
                     'hidden_info', 'linkedin_url', 'snov_email_reveal_ref',
                     'snov_prospect_ref', 'snov_prospect_ref_hash'
                 )
                    OR jsonb_typeof(item->'candidate_payload'->k) IN ('object', 'array')
            )
    ) THEN
        RAISE EXCEPTION 'candidate_batch_contains_invalid_or_sensitive_item' USING ERRCODE = '22023';
    END IF;

    IF (SELECT count(DISTINCT item->>'candidate_key')
          FROM jsonb_array_elements(p_candidates) AS input(item)) <> v_input_count THEN
        RAISE EXCEPTION 'candidate_batch_contains_duplicate_keys' USING ERRCODE = '22023';
    END IF;

    IF v_input_count = 0 THEN
        RETURN QUERY SELECT 0, 0, 0;
        RETURN;
    END IF;

    INSERT INTO raga_ops.prospect_candidate_ledger (
        project_code, candidate_key, candidate_key_quality, ledger_status,
        search_batch_id, search_task_hash, source_query_id, source_page,
        company_name, snov_email_reveal_ref, candidate_payload, n8n_execution_id
    )
    SELECT p_project_code,
           item->>'candidate_key',
           item->>'candidate_key_quality',
           CASE WHEN item->>'candidate_key_quality' = 'strong' THEN 'queued' ELSE 'review_queued' END,
           p_search_batch_id,
           item->>'search_task_hash',
           item->>'source_query_id',
           (item->>'source_page')::INTEGER,
           item->>'company_name',
           item->>'snov_email_reveal_ref',
           item->'candidate_payload',
           p_n8n_execution_id
      FROM jsonb_array_elements(p_candidates) AS input(item)
    ON CONFLICT (project_code, candidate_key) DO NOTHING;

    GET DIAGNOSTICS v_inserted_count = ROW_COUNT;
    RETURN QUERY SELECT v_input_count, v_inserted_count, v_input_count - v_inserted_count;
END;
$$;

CREATE OR REPLACE FUNCTION raga_ops.claim_w0_odoo_lead_create(
    p_project_code TEXT,
    p_candidate_key TEXT,
    p_n8n_execution_id TEXT
)
RETURNS TABLE (claimed BOOLEAN, existing_odoo_lead_id BIGINT, candidate_payload JSONB, search_batch_id TEXT, company_name TEXT)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, raga_ops
AS $$
DECLARE
    v_status TEXT;
    v_quality TEXT;
    v_expected_status TEXT;
    v_odoo_lead_id BIGINT;
    v_payload JSONB;
    v_search_batch_id TEXT;
    v_company_name TEXT;
    v_updated INTEGER;
BEGIN
    IF p_project_code IS DISTINCT FROM 'RAGA_RETAIL_MX' THEN
        RAISE EXCEPTION 'unsupported_project_code' USING ERRCODE = '22023';
    END IF;
    IF p_candidate_key IS NULL OR p_candidate_key !~ '^(li1|fp1):[0-9a-f]{64}$' THEN
        RAISE EXCEPTION 'invalid_candidate_key' USING ERRCODE = '22023';
    END IF;
    IF p_n8n_execution_id IS NULL OR length(btrim(p_n8n_execution_id)) = 0 THEN
        RAISE EXCEPTION 'missing_n8n_execution_id' USING ERRCODE = '22023';
    END IF;

    SELECT l.ledger_status, l.candidate_key_quality, l.odoo_lead_id,
           l.candidate_payload, l.search_batch_id, l.company_name
      INTO v_status, v_quality, v_odoo_lead_id, v_payload, v_search_batch_id, v_company_name
      FROM raga_ops.prospect_candidate_ledger l
     WHERE l.project_code = p_project_code AND l.candidate_key = p_candidate_key
     FOR UPDATE;
    IF NOT FOUND THEN
        RETURN QUERY SELECT false, NULL::BIGINT, NULL::JSONB, NULL::TEXT, NULL::TEXT;
        RETURN;
    END IF;

    v_expected_status := CASE WHEN v_quality = 'strong' THEN 'queued' ELSE 'review_queued' END;
    IF v_status IS DISTINCT FROM v_expected_status THEN
        RETURN QUERY SELECT false, v_odoo_lead_id, v_payload, v_search_batch_id, v_company_name;
        RETURN;
    END IF;

    UPDATE raga_ops.prospect_candidate_ledger l
       SET ledger_status = 'odoo_pending', odoo_create_execution_id = p_n8n_execution_id,
           odoo_create_claimed_at = now(), updated_at = now()
     WHERE l.project_code = p_project_code AND l.candidate_key = p_candidate_key
       AND l.ledger_status = v_expected_status;
    GET DIAGNOSTICS v_updated = ROW_COUNT;
    RETURN QUERY SELECT v_updated = 1, NULL::BIGINT, v_payload, v_search_batch_id, v_company_name;
END;
$$;

CREATE OR REPLACE FUNCTION raga_ops.finish_w0_odoo_lead_create(
    p_project_code TEXT,
    p_candidate_key TEXT,
    p_n8n_execution_id TEXT,
    p_odoo_lead_id BIGINT
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, raga_ops
AS $$
DECLARE v_updated INTEGER;
BEGIN
    IF p_project_code IS DISTINCT FROM 'RAGA_RETAIL_MX' THEN
        RAISE EXCEPTION 'unsupported_project_code' USING ERRCODE = '22023';
    END IF;
    IF p_candidate_key IS NULL OR p_candidate_key !~ '^(li1|fp1):[0-9a-f]{64}$'
       OR p_odoo_lead_id IS NULL OR p_odoo_lead_id < 1 THEN
        RAISE EXCEPTION 'invalid_candidate_or_odoo_lead_id' USING ERRCODE = '22023';
    END IF;
    IF p_n8n_execution_id IS NULL OR length(btrim(p_n8n_execution_id)) = 0 THEN
        RAISE EXCEPTION 'missing_n8n_execution_id' USING ERRCODE = '22023';
    END IF;

    UPDATE raga_ops.prospect_candidate_ledger l
       SET ledger_status = 'odoo_created', odoo_lead_id = p_odoo_lead_id, updated_at = now()
     WHERE l.project_code = p_project_code AND l.candidate_key = p_candidate_key
       AND l.ledger_status = 'odoo_pending'
       AND l.odoo_create_execution_id = p_n8n_execution_id AND l.odoo_lead_id IS NULL;
    GET DIAGNOSTICS v_updated = ROW_COUNT;
    RETURN v_updated = 1;
END;
$$;

CREATE OR REPLACE FUNCTION raga_ops.flag_w0_odoo_lead_create_for_review(
    p_project_code TEXT,
    p_candidate_key TEXT,
    p_n8n_execution_id TEXT,
    p_error_code TEXT
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, raga_ops
AS $$
DECLARE v_updated INTEGER;
BEGIN
    IF p_project_code IS DISTINCT FROM 'RAGA_RETAIL_MX' THEN
        RAISE EXCEPTION 'unsupported_project_code' USING ERRCODE = '22023';
    END IF;
    IF p_candidate_key IS NULL OR p_candidate_key !~ '^(li1|fp1):[0-9a-f]{64}$'
       OR p_n8n_execution_id IS NULL OR length(btrim(p_n8n_execution_id)) = 0 THEN
        RAISE EXCEPTION 'invalid_candidate_claim_identity' USING ERRCODE = '22023';
    END IF;
    IF p_error_code IS NULL OR p_error_code !~ '^[a-z0-9_]{1,64}$' THEN
        RAISE EXCEPTION 'invalid_error_code' USING ERRCODE = '22023';
    END IF;

    UPDATE raga_ops.prospect_candidate_ledger l
       SET ledger_status = 'manual_review', result_detail = p_error_code, updated_at = now()
     WHERE l.project_code = p_project_code AND l.candidate_key = p_candidate_key
       AND l.ledger_status = 'odoo_pending'
       AND l.odoo_create_execution_id = p_n8n_execution_id AND l.odoo_lead_id IS NULL;
    GET DIAGNOSTICS v_updated = ROW_COUNT;
    RETURN v_updated = 1;
END;
$$;

REVOKE ALL ON FUNCTION raga_ops.enqueue_w0_candidates(TEXT, TEXT, TEXT, JSONB) FROM PUBLIC;
REVOKE ALL ON FUNCTION raga_ops.claim_w0_odoo_lead_create(TEXT, TEXT, TEXT) FROM PUBLIC;
REVOKE ALL ON FUNCTION raga_ops.finish_w0_odoo_lead_create(TEXT, TEXT, TEXT, BIGINT) FROM PUBLIC;
REVOKE ALL ON FUNCTION raga_ops.flag_w0_odoo_lead_create_for_review(TEXT, TEXT, TEXT, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION raga_ops.enqueue_w0_candidates(TEXT, TEXT, TEXT, JSONB) TO raga_w0;
GRANT EXECUTE ON FUNCTION raga_ops.claim_w0_odoo_lead_create(TEXT, TEXT, TEXT) TO raga_w0;
GRANT EXECUTE ON FUNCTION raga_ops.finish_w0_odoo_lead_create(TEXT, TEXT, TEXT, BIGINT) TO raga_w0;
GRANT EXECUTE ON FUNCTION raga_ops.flag_w0_odoo_lead_create_for_review(TEXT, TEXT, TEXT, TEXT) TO raga_w0;

COMMENT ON FUNCTION raga_ops.enqueue_w0_candidates(TEXT, TEXT, TEXT, JSONB) IS
    'Atomically enqueues strong identities as queued and provisional full-name/company fingerprints as review_queued. Provisional rows can create only needs_review Odoo leads; W1 continues to accept strong identities only. Validates the entire batch before writing.';
COMMENT ON FUNCTION raga_ops.claim_w0_odoo_lead_create(TEXT, TEXT, TEXT) IS
    'Atomically claims one strong queued or provisional review_queued W0 candidate before CRM lookup/create. Concurrent replays cannot claim the same candidate.';

COMMIT;
