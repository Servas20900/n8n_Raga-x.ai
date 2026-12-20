-- W0 idempotent enqueue for a fully reconciled, approved search batch.
-- Requires migrations 001-003. This function writes only to the separate
-- raga_ops application schema and returns aggregate counts, never candidate data.

BEGIN;

CREATE OR REPLACE FUNCTION raga_ops.enqueue_approved_candidates(
    p_project_code TEXT,
    p_search_batch_id TEXT,
    p_n8n_execution_id TEXT,
    p_candidates JSONB
)
RETURNS TABLE (
    input_count INTEGER,
    inserted_count INTEGER,
    existing_count INTEGER
)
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

    -- Validate the complete input before inserting anything. One invalid item
    -- aborts the statement and leaves the whole search batch unwritten.
    IF EXISTS (
        SELECT 1
          FROM jsonb_array_elements(p_candidates) AS input(item)
         WHERE jsonb_typeof(item) IS DISTINCT FROM 'object'
            OR jsonb_typeof(item->'candidate_key') IS DISTINCT FROM 'string'
            OR COALESCE(item->>'candidate_key', '') !~ '^li1:[0-9a-f]{64}$'
            OR jsonb_typeof(item->'candidate_key_quality') IS DISTINCT FROM 'string'
            OR item->>'candidate_key_quality' IS DISTINCT FROM 'strong'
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
            OR COALESCE(item->>'source_page', '0') > '20'
            OR jsonb_typeof(item->'candidate_payload') IS DISTINCT FROM 'object'
            OR octet_length(COALESCE(item->'candidate_payload', '{}'::jsonb)::TEXT) > 16384
            OR item->'candidate_payload'->>'decision' IS DISTINCT FROM 'aprobado'
            OR item->'candidate_payload'->>'candidate_key' IS DISTINCT FROM item->>'candidate_key'
            OR item->'candidate_payload'->>'candidate_key_quality' IS DISTINCT FROM 'strong'
            OR item->'candidate_payload'->>'project_code' IS DISTINCT FROM p_project_code
            OR item->'candidate_payload'->>'search_batch_id' IS DISTINCT FROM p_search_batch_id
            OR EXISTS (
                SELECT 1
                  FROM jsonb_object_keys(
                      CASE
                          WHEN jsonb_typeof(item->'candidate_payload') = 'object' THEN item->'candidate_payload'
                          ELSE '{}'::jsonb
                      END
                  ) AS payload_key(k)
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

    IF (
        SELECT count(DISTINCT item->>'candidate_key')
          FROM jsonb_array_elements(p_candidates) AS input(item)
    ) <> v_input_count THEN
        RAISE EXCEPTION 'candidate_batch_contains_duplicate_keys' USING ERRCODE = '22023';
    END IF;

    IF v_input_count = 0 THEN
        RETURN QUERY SELECT 0, 0, 0;
        RETURN;
    END IF;

    -- The database unique constraint is the concurrency boundary. Conflicts
    -- are ignored without updating the original row or its lifecycle state.
    INSERT INTO raga_ops.prospect_candidate_ledger (
        project_code,
        candidate_key,
        candidate_key_quality,
        ledger_status,
        search_batch_id,
        search_task_hash,
        source_query_id,
        source_page,
        company_name,
        snov_email_reveal_ref,
        candidate_payload,
        n8n_execution_id
    )
    SELECT
        p_project_code,
        item->>'candidate_key',
        'strong',
        'queued',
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

REVOKE ALL ON FUNCTION raga_ops.enqueue_approved_candidates(TEXT, TEXT, TEXT, JSONB) FROM PUBLIC;

COMMENT ON FUNCTION raga_ops.enqueue_approved_candidates(TEXT, TEXT, TEXT, JSONB) IS
    'Atomically inserts a fully reconciled W0 batch of up to 2000 approved candidates with strong LinkedIn keys. Rejects the entire call if any item is invalid, provisional, missing its Snov reveal reference, duplicated in the input, or contains sensitive fields in candidate_payload. Existing identities are preserved by ON CONFLICT DO NOTHING. Returns aggregate counts only.';

COMMIT;
