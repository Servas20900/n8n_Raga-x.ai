-- W0/W1/W2/W3 production idempotency and campaign lifecycle guards.
-- Apply after migrations 001-004 to the dedicated raga_ops schema only.
-- No recipient email, name, raw reply payload, or reply body is stored here.
BEGIN;

ALTER TABLE raga_ops.campaign_batches
    ADD COLUMN IF NOT EXISTS recipient_count INTEGER CHECK (recipient_count IS NULL OR recipient_count BETWEEN 0 AND 30),
    ADD COLUMN IF NOT EXISTS prepared_at TIMESTAMPTZ,
    ADD COLUMN IF NOT EXISTS activated_at TIMESTAMPTZ,
    ADD COLUMN IF NOT EXISTS completed_at TIMESTAMPTZ,
    ADD COLUMN IF NOT EXISTS completed_by_execution_id TEXT,
    ADD COLUMN IF NOT EXISTS last_error_code TEXT CHECK (last_error_code IS NULL OR last_error_code ~ '^[a-z0-9_]{1,64}$');

-- W2 must resolve every external campaign to exactly one project batch.
-- Duplicate Snov campaign IDs are an ambiguous handoff and must fail closed.
CREATE UNIQUE INDEX IF NOT EXISTS campaign_batches_snov_campaign_unique_idx
    ON raga_ops.campaign_batches (project_code, snov_campaign_id)
    WHERE snov_campaign_id IS NOT NULL;

-- W0 creates one Odoo lead only after it atomically claims the candidate. A
-- timeout after the CRM call leaves the candidate pending for reconciliation;
-- a second execution must not issue a second create call.
ALTER TABLE raga_ops.prospect_candidate_ledger
    ADD COLUMN IF NOT EXISTS odoo_create_execution_id TEXT,
    ADD COLUMN IF NOT EXISTS odoo_create_claimed_at TIMESTAMPTZ;

ALTER TABLE raga_ops.prospect_candidate_ledger
    DROP CONSTRAINT IF EXISTS prospect_candidate_ledger_ledger_status_check;
ALTER TABLE raga_ops.prospect_candidate_ledger
    ADD CONSTRAINT prospect_candidate_ledger_ledger_status_check
    CHECK (ledger_status IN ('qa_test', 'queued', 'odoo_pending', 'reserved', 'revealed', 'odoo_created', 'campaign_enrolled', 'suppressed', 'manual_review', 'failed'));

-- W0-created leads are the pre-campaign pool and therefore have no campaign
-- batch yet. Only W1 reservation/reveal/enrollment states require a batch ID.
ALTER TABLE raga_ops.prospect_candidate_ledger
    DROP CONSTRAINT IF EXISTS prospect_reserved_requires_campaign_batch;
ALTER TABLE raga_ops.prospect_candidate_ledger
    ADD CONSTRAINT prospect_reserved_requires_campaign_batch
    CHECK (ledger_status NOT IN ('reserved', 'revealed', 'campaign_enrolled') OR campaign_batch_id IS NOT NULL);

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
    v_odoo_lead_id BIGINT;
    v_payload JSONB;
    v_search_batch_id TEXT;
    v_company_name TEXT;
    v_updated INTEGER;
BEGIN
    IF p_project_code IS DISTINCT FROM 'RAGA_RETAIL_MX' THEN
        RAISE EXCEPTION 'unsupported_project_code' USING ERRCODE = '22023';
    END IF;
    IF p_candidate_key IS NULL OR p_candidate_key !~ '^li1:[0-9a-f]{64}$' THEN
        RAISE EXCEPTION 'invalid_strong_candidate_key' USING ERRCODE = '22023';
    END IF;
    IF p_n8n_execution_id IS NULL OR length(btrim(p_n8n_execution_id)) = 0 THEN
        RAISE EXCEPTION 'missing_n8n_execution_id' USING ERRCODE = '22023';
    END IF;

    SELECT l.ledger_status, l.odoo_lead_id, l.candidate_payload, l.search_batch_id, l.company_name
      INTO v_status, v_odoo_lead_id, v_payload, v_search_batch_id, v_company_name
      FROM raga_ops.prospect_candidate_ledger l
     WHERE l.project_code = p_project_code
       AND l.candidate_key = p_candidate_key
       AND l.candidate_key_quality = 'strong'
     FOR UPDATE;
    IF NOT FOUND THEN
        RETURN QUERY SELECT false, NULL::BIGINT, NULL::JSONB, NULL::TEXT, NULL::TEXT;
        RETURN;
    END IF;
    IF v_status <> 'queued' THEN
        RETURN QUERY SELECT false, v_odoo_lead_id, v_payload, v_search_batch_id, v_company_name;
        RETURN;
    END IF;

    UPDATE raga_ops.prospect_candidate_ledger l
       SET ledger_status = 'odoo_pending',
           odoo_create_execution_id = p_n8n_execution_id,
           odoo_create_claimed_at = now(),
           updated_at = now()
     WHERE l.project_code = p_project_code
       AND l.candidate_key = p_candidate_key
       AND l.ledger_status = 'queued';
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
DECLARE
    v_updated INTEGER;
BEGIN
    IF p_project_code IS DISTINCT FROM 'RAGA_RETAIL_MX' THEN
        RAISE EXCEPTION 'unsupported_project_code' USING ERRCODE = '22023';
    END IF;
    IF p_candidate_key IS NULL OR p_candidate_key !~ '^li1:[0-9a-f]{64}$' OR p_odoo_lead_id IS NULL OR p_odoo_lead_id < 1 THEN
        RAISE EXCEPTION 'invalid_candidate_or_odoo_lead_id' USING ERRCODE = '22023';
    END IF;
    IF p_n8n_execution_id IS NULL OR length(btrim(p_n8n_execution_id)) = 0 THEN
        RAISE EXCEPTION 'missing_n8n_execution_id' USING ERRCODE = '22023';
    END IF;

    UPDATE raga_ops.prospect_candidate_ledger l
       SET ledger_status = 'odoo_created',
           odoo_lead_id = p_odoo_lead_id,
           updated_at = now()
     WHERE l.project_code = p_project_code
       AND l.candidate_key = p_candidate_key
       AND l.ledger_status = 'odoo_pending'
       AND l.odoo_create_execution_id = p_n8n_execution_id
       AND l.odoo_lead_id IS NULL;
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
DECLARE
    v_updated INTEGER;
BEGIN
    IF p_project_code IS DISTINCT FROM 'RAGA_RETAIL_MX' THEN
        RAISE EXCEPTION 'unsupported_project_code' USING ERRCODE = '22023';
    END IF;
    IF p_candidate_key IS NULL OR p_candidate_key !~ '^li1:[0-9a-f]{64}$' OR p_n8n_execution_id IS NULL OR length(btrim(p_n8n_execution_id)) = 0 THEN
        RAISE EXCEPTION 'invalid_candidate_claim_identity' USING ERRCODE = '22023';
    END IF;
    IF p_error_code IS NULL OR p_error_code !~ '^[a-z0-9_]{1,64}$' THEN
        RAISE EXCEPTION 'invalid_error_code' USING ERRCODE = '22023';
    END IF;

    UPDATE raga_ops.prospect_candidate_ledger l
       SET ledger_status = 'manual_review',
           result_detail = p_error_code,
           updated_at = now()
     WHERE l.project_code = p_project_code
       AND l.candidate_key = p_candidate_key
       AND l.ledger_status = 'odoo_pending'
       AND l.odoo_create_execution_id = p_n8n_execution_id
       AND l.odoo_lead_id IS NULL;
    GET DIAGNOSTICS v_updated = ROW_COUNT;
    RETURN v_updated = 1;
END;
$$;

-- W1 starts from the leads W0 actually created in Odoo. The old migration
-- checked only `queued`, which is the pre-CRM state; after W0's atomic finish
-- the correct state is `odoo_created`. W1 must reserve that exact lead/key pair.
CREATE OR REPLACE FUNCTION raga_ops.reserve_campaign_batch(
    p_project_code TEXT,
    p_campaign_batch_id TEXT,
    p_n8n_execution_id TEXT,
    p_odoo_selection JSONB,
    p_limit INTEGER DEFAULT 30
)
RETURNS TABLE (
    candidate_ledger_id BIGINT,
    odoo_lead_id BIGINT,
    project_code TEXT,
    campaign_batch_id TEXT,
    candidate_key TEXT,
    candidate_key_quality TEXT,
    ledger_status TEXT,
    search_batch_id TEXT,
    candidate_payload JSONB,
    reservation_execution_id TEXT
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, raga_ops
AS $$
DECLARE
    v_inserted INTEGER;
    v_requested INTEGER;
    v_eligible INTEGER;
    v_updated INTEGER;
BEGIN
    IF p_project_code IS DISTINCT FROM 'RAGA_RETAIL_MX' THEN
        RAISE EXCEPTION 'unsupported_project_code' USING ERRCODE = '22023';
    END IF;
    IF p_campaign_batch_id IS NULL OR length(btrim(p_campaign_batch_id)) = 0 OR length(p_campaign_batch_id) > 128 THEN
        RAISE EXCEPTION 'invalid_campaign_batch_id' USING ERRCODE = '22023';
    END IF;
    IF p_n8n_execution_id IS NULL OR length(btrim(p_n8n_execution_id)) = 0 THEN
        RAISE EXCEPTION 'missing_n8n_execution_id' USING ERRCODE = '22023';
    END IF;
    IF p_limit IS NULL OR p_limit < 1 OR p_limit > 30 THEN
        RAISE EXCEPTION 'batch_limit_must_be_between_1_and_30' USING ERRCODE = '22023';
    END IF;
    IF p_odoo_selection IS NULL OR jsonb_typeof(p_odoo_selection) IS DISTINCT FROM 'array' THEN
        RAISE EXCEPTION 'odoo_selection_must_be_a_json_array' USING ERRCODE = '22023';
    END IF;
    v_requested := jsonb_array_length(p_odoo_selection);
    IF v_requested < 1 OR v_requested > p_limit THEN
        RAISE EXCEPTION 'odoo_selection_must_be_an_array_between_1_and_limit' USING ERRCODE = '22023';
    END IF;
    IF EXISTS (
        SELECT 1
          FROM jsonb_array_elements(p_odoo_selection) AS selection(value)
         WHERE jsonb_typeof(value) IS DISTINCT FROM 'object'
            OR jsonb_typeof(value->'candidate_key') IS DISTINCT FROM 'string'
            OR COALESCE(value->>'candidate_key', '') !~ '^li1:[0-9a-f]{64}$'
            OR jsonb_typeof(value->'odoo_lead_id') IS DISTINCT FROM 'number'
            OR COALESCE(value->>'odoo_lead_id', '') !~ '^[1-9][0-9]*$'
            OR length(COALESCE(value->>'odoo_lead_id', '')) > 19
            OR (length(COALESCE(value->>'odoo_lead_id', '')) = 19
                AND value->>'odoo_lead_id' > '9223372036854775807')
    ) OR (SELECT count(DISTINCT value->>'candidate_key')
            FROM jsonb_array_elements(p_odoo_selection) AS selection(value)) <> v_requested
      OR (SELECT count(DISTINCT value->>'odoo_lead_id')
            FROM jsonb_array_elements(p_odoo_selection) AS selection(value)) <> v_requested THEN
        RAISE EXCEPTION 'odoo_selection_must_contain_unique_strong_key_and_lead_id_pairs' USING ERRCODE = '22023';
    END IF;

    PERFORM pg_advisory_xact_lock(hashtext('raga_ops:w1:' || p_project_code));

    SELECT count(*)::INTEGER
      INTO v_eligible
      FROM jsonb_array_elements(p_odoo_selection) AS selection(value)
      JOIN raga_ops.prospect_candidate_ledger l
        ON l.candidate_key = value->>'candidate_key'
       AND l.odoo_lead_id = (value->>'odoo_lead_id')::BIGINT
     WHERE l.project_code = p_project_code
       AND l.ledger_status = 'odoo_created'
       AND l.candidate_key_quality = 'strong'
       AND l.candidate_key ~ '^li1:[0-9a-f]{64}$'
       AND NULLIF(btrim(l.snov_email_reveal_ref), '') IS NOT NULL
       AND l.odoo_lead_id IS NOT NULL
       AND l.campaign_batch_id IS NULL;
    IF v_eligible <> v_requested THEN
        RAISE EXCEPTION 'odoo_selection_does_not_match_unreserved_created_candidates' USING ERRCODE = '55000';
    END IF;

    PERFORM l.id
      FROM raga_ops.prospect_candidate_ledger l
     WHERE l.project_code = p_project_code
       AND l.candidate_key IN (
           SELECT value->>'candidate_key'
             FROM jsonb_array_elements(p_odoo_selection) AS selection(value)
       )
       AND l.ledger_status = 'odoo_created'
       AND l.campaign_batch_id IS NULL
     FOR UPDATE;

    INSERT INTO raga_ops.campaign_batches (
        project_code, campaign_batch_id, batch_status, n8n_execution_id
    ) VALUES (p_project_code, p_campaign_batch_id, 'reserved', p_n8n_execution_id)
    ON CONFLICT DO NOTHING;
    GET DIAGNOSTICS v_inserted = ROW_COUNT;

    IF v_inserted = 0 THEN
        IF EXISTS (
            SELECT 1 FROM raga_ops.campaign_batches b
             WHERE b.project_code = p_project_code
               AND b.campaign_batch_id = p_campaign_batch_id
        ) THEN
            RAISE EXCEPTION 'campaign_batch_id_already_exists_manual_reconciliation_required' USING ERRCODE = '55000';
        END IF;
        RAISE EXCEPTION 'project_has_an_open_campaign_batch' USING ERRCODE = '55000';
    END IF;

    UPDATE raga_ops.prospect_candidate_ledger l
       SET ledger_status = 'reserved',
           campaign_batch_id = p_campaign_batch_id,
           reserved_at = now(),
           reservation_execution_id = p_n8n_execution_id,
           updated_at = now()
     WHERE l.project_code = p_project_code
       AND l.candidate_key IN (
           SELECT value->>'candidate_key'
             FROM jsonb_array_elements(p_odoo_selection) AS selection(value)
       )
       AND l.ledger_status = 'odoo_created'
       AND l.campaign_batch_id IS NULL;
    GET DIAGNOSTICS v_updated = ROW_COUNT;
    IF v_updated <> v_requested THEN
        RAISE EXCEPTION 'candidate_reservation_count_changed_retry_after_reconciliation' USING ERRCODE = '55000';
    END IF;

    UPDATE raga_ops.campaign_batches b
       SET batch_status = 'reserved', candidate_count = v_updated, updated_at = now()
     WHERE b.project_code = p_project_code
       AND b.campaign_batch_id = p_campaign_batch_id;

    RETURN QUERY
    SELECT l.id, l.odoo_lead_id, l.project_code, l.campaign_batch_id,
           l.candidate_key, l.candidate_key_quality, l.ledger_status,
           l.search_batch_id, l.candidate_payload, l.reservation_execution_id
      FROM raga_ops.prospect_candidate_ledger l
     WHERE l.project_code = p_project_code
       AND l.campaign_batch_id = p_campaign_batch_id
       AND l.ledger_status = 'reserved'
     ORDER BY l.created_at, l.id;
END;
$$;

-- Workflows may write only sanitized aggregate run metrics through these
-- functions. The database role is bound to its own workflow code.
CREATE OR REPLACE FUNCTION raga_ops.start_workflow_run(
    p_project_code TEXT,
    p_workflow_code TEXT,
    p_n8n_execution_id TEXT,
    p_search_batch_id TEXT DEFAULT NULL,
    p_campaign_batch_id TEXT DEFAULT NULL
)
RETURNS TABLE (claimed BOOLEAN, audit_id BIGINT, run_status TEXT)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, raga_ops
AS $$
DECLARE
    v_expected_code TEXT;
    v_id BIGINT;
    v_status TEXT;
BEGIN
    v_expected_code := CASE session_user
        WHEN 'raga_w0' THEN 'W0'
        WHEN 'raga_w1' THEN 'W1'
        WHEN 'raga_w2' THEN 'W2'
        WHEN 'raga_w3' THEN 'W3'
        ELSE NULL
    END;
    IF p_project_code IS DISTINCT FROM 'RAGA_RETAIL_MX' OR p_workflow_code IS DISTINCT FROM v_expected_code THEN
        RAISE EXCEPTION 'workflow_role_project_mismatch' USING ERRCODE = '42501';
    END IF;
    IF p_n8n_execution_id IS NULL OR length(btrim(p_n8n_execution_id)) = 0 THEN
        RAISE EXCEPTION 'missing_n8n_execution_id' USING ERRCODE = '22023';
    END IF;

    INSERT INTO raga_ops.workflow_run_audit AS a (
        project_code, workflow_code, n8n_execution_id, search_batch_id,
        campaign_batch_id, run_status
    ) VALUES (
        p_project_code, p_workflow_code, p_n8n_execution_id,
        p_search_batch_id, p_campaign_batch_id, 'running'
    )
    ON CONFLICT (workflow_code, n8n_execution_id) DO NOTHING
    RETURNING a.id, a.run_status INTO v_id, v_status;

    IF FOUND THEN
        RETURN QUERY SELECT true, v_id, v_status;
        RETURN;
    END IF;
    SELECT a.id, a.run_status INTO v_id, v_status
      FROM raga_ops.workflow_run_audit a
     WHERE a.workflow_code = p_workflow_code
       AND a.n8n_execution_id = p_n8n_execution_id;
    RETURN QUERY SELECT false, v_id, v_status;
END;
$$;

CREATE OR REPLACE FUNCTION raga_ops.finish_workflow_run(
    p_project_code TEXT,
    p_workflow_code TEXT,
    p_n8n_execution_id TEXT,
    p_run_status TEXT,
    p_search_batch_id TEXT,
    p_campaign_batch_id TEXT,
    p_pages_expected INTEGER,
    p_pages_received INTEGER,
    p_profiles_received INTEGER,
    p_candidates_queued INTEGER,
    p_candidates_selected INTEGER,
    p_emails_revealed INTEGER,
    p_credits_used INTEGER,
    p_leads_created INTEGER,
    p_recipients_enrolled INTEGER,
    p_replies_received INTEGER,
    p_tasks_created INTEGER,
    p_error_code TEXT DEFAULT NULL
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, raga_ops
AS $$
DECLARE
    v_expected_code TEXT;
    v_updated INTEGER;
BEGIN
    v_expected_code := CASE session_user
        WHEN 'raga_w0' THEN 'W0'
        WHEN 'raga_w1' THEN 'W1'
        WHEN 'raga_w2' THEN 'W2'
        WHEN 'raga_w3' THEN 'W3'
        ELSE NULL
    END;
    IF p_project_code IS DISTINCT FROM 'RAGA_RETAIL_MX' OR p_workflow_code IS DISTINCT FROM v_expected_code THEN
        RAISE EXCEPTION 'workflow_role_project_mismatch' USING ERRCODE = '42501';
    END IF;
    IF p_run_status NOT IN ('succeeded', 'blocked', 'failed', 'partial') THEN
        RAISE EXCEPTION 'invalid_workflow_run_status' USING ERRCODE = '22023';
    END IF;
    IF p_error_code IS NOT NULL AND p_error_code !~ '^[a-z0-9_]{1,64}$' THEN
        RAISE EXCEPTION 'invalid_error_code' USING ERRCODE = '22023';
    END IF;
    IF LEAST(p_pages_expected, p_pages_received, p_profiles_received, p_candidates_queued,
             p_candidates_selected, p_emails_revealed, p_credits_used, p_leads_created,
             p_recipients_enrolled, p_replies_received, p_tasks_created) < 0 THEN
        RAISE EXCEPTION 'workflow_metrics_must_be_nonnegative' USING ERRCODE = '22023';
    END IF;

    UPDATE raga_ops.workflow_run_audit a
       SET run_status = p_run_status,
           search_batch_id = COALESCE(p_search_batch_id, a.search_batch_id),
           campaign_batch_id = COALESCE(p_campaign_batch_id, a.campaign_batch_id),
           finished_at = now(),
           pages_expected = p_pages_expected,
           pages_received = p_pages_received,
           profiles_received = p_profiles_received,
           candidates_queued = p_candidates_queued,
           candidates_selected = p_candidates_selected,
           emails_revealed = p_emails_revealed,
           credits_used = p_credits_used,
           leads_created = p_leads_created,
           recipients_enrolled = p_recipients_enrolled,
           replies_received = p_replies_received,
           tasks_created = p_tasks_created,
           error_code = p_error_code,
           updated_at = now()
     WHERE a.project_code = p_project_code
       AND a.workflow_code = p_workflow_code
       AND a.n8n_execution_id = p_n8n_execution_id
       AND a.run_status = 'running';
    GET DIAGNOSTICS v_updated = ROW_COUNT;
    RETURN v_updated = 1;
END;
$$;

-- W1 stores the Snov IDs only after it has created a new isolated list and
-- campaign draft and verified the exact recipient count. Launch is a separate
-- state transition so the preparation step itself cannot send mail.
CREATE OR REPLACE FUNCTION raga_ops.prepare_campaign_batch(
    p_project_code TEXT,
    p_campaign_batch_id TEXT,
    p_n8n_execution_id TEXT,
    p_snov_list_id TEXT,
    p_snov_campaign_id TEXT,
    p_recipient_count INTEGER
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, raga_ops
AS $$
DECLARE
    v_updated INTEGER;
BEGIN
    IF p_project_code IS DISTINCT FROM 'RAGA_RETAIL_MX' THEN
        RAISE EXCEPTION 'unsupported_project_code' USING ERRCODE = '22023';
    END IF;
    IF p_campaign_batch_id IS NULL OR length(btrim(p_campaign_batch_id)) = 0 OR p_n8n_execution_id IS NULL OR length(btrim(p_n8n_execution_id)) = 0 THEN
        RAISE EXCEPTION 'missing_campaign_batch_identity' USING ERRCODE = '22023';
    END IF;
    IF p_snov_list_id IS NULL OR length(btrim(p_snov_list_id)) = 0 OR p_snov_campaign_id IS NULL OR length(btrim(p_snov_campaign_id)) = 0 THEN
        RAISE EXCEPTION 'missing_snov_list_or_campaign_id' USING ERRCODE = '22023';
    END IF;
    IF p_recipient_count IS NULL OR p_recipient_count < 1 OR p_recipient_count > 30 THEN
        RAISE EXCEPTION 'recipient_count_must_be_between_1_and_30' USING ERRCODE = '22023';
    END IF;

    UPDATE raga_ops.campaign_batches
       SET batch_status = 'prepared',
           snov_list_id = p_snov_list_id,
           snov_campaign_id = p_snov_campaign_id,
           recipient_count = p_recipient_count,
           prepared_at = now(),
           updated_at = now()
     WHERE project_code = p_project_code
       AND campaign_batch_id = p_campaign_batch_id
       AND n8n_execution_id = p_n8n_execution_id
       AND batch_status = 'revealing'
       AND p_recipient_count <= candidate_count;
    GET DIAGNOSTICS v_updated = ROW_COUNT;
    RETURN v_updated = 1;
END;
$$;

CREATE OR REPLACE FUNCTION raga_ops.activate_campaign_batch(
    p_project_code TEXT,
    p_campaign_batch_id TEXT,
    p_n8n_execution_id TEXT
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, raga_ops
AS $$
DECLARE
    v_updated INTEGER;
BEGIN
    IF p_project_code IS DISTINCT FROM 'RAGA_RETAIL_MX' THEN
        RAISE EXCEPTION 'unsupported_project_code' USING ERRCODE = '22023';
    END IF;
    UPDATE raga_ops.campaign_batches
       SET batch_status = 'active', activated_at = now(), updated_at = now()
     WHERE project_code = p_project_code
       AND campaign_batch_id = p_campaign_batch_id
       AND n8n_execution_id = p_n8n_execution_id
       AND batch_status = 'prepared'
       AND NULLIF(btrim(snov_list_id), '') IS NOT NULL
       AND NULLIF(btrim(snov_campaign_id), '') IS NOT NULL
       AND recipient_count BETWEEN 1 AND 30;
    GET DIAGNOSTICS v_updated = ROW_COUNT;
    RETURN v_updated = 1;
END;
$$;

CREATE OR REPLACE FUNCTION raga_ops.complete_campaign_batch(
    p_project_code TEXT,
    p_campaign_batch_id TEXT,
    p_n8n_execution_id TEXT
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, raga_ops
AS $$
DECLARE
    v_updated INTEGER;
BEGIN
    IF p_project_code IS DISTINCT FROM 'RAGA_RETAIL_MX' THEN
        RAISE EXCEPTION 'unsupported_project_code' USING ERRCODE = '22023';
    END IF;
    IF p_campaign_batch_id IS NULL OR length(btrim(p_campaign_batch_id)) = 0 OR p_n8n_execution_id IS NULL OR length(btrim(p_n8n_execution_id)) = 0 THEN
        RAISE EXCEPTION 'missing_campaign_batch_identity' USING ERRCODE = '22023';
    END IF;
    UPDATE raga_ops.campaign_batches
       SET batch_status = 'completed', completed_at = now(), completed_by_execution_id = p_n8n_execution_id, updated_at = now()
     WHERE project_code = p_project_code
       AND campaign_batch_id = p_campaign_batch_id
       AND batch_status = 'active';
    GET DIAGNOSTICS v_updated = ROW_COUNT;
    RETURN v_updated = 1;
END;
$$;

CREATE OR REPLACE FUNCTION raga_ops.flag_campaign_batch_for_review(
    p_project_code TEXT,
    p_campaign_batch_id TEXT,
    p_n8n_execution_id TEXT,
    p_error_code TEXT
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, raga_ops
AS $$
DECLARE
    v_updated INTEGER;
BEGIN
    IF p_project_code IS DISTINCT FROM 'RAGA_RETAIL_MX' THEN
        RAISE EXCEPTION 'unsupported_project_code' USING ERRCODE = '22023';
    END IF;
    IF p_error_code IS NULL OR p_error_code !~ '^[a-z0-9_]{1,64}$' THEN
        RAISE EXCEPTION 'invalid_error_code' USING ERRCODE = '22023';
    END IF;
    UPDATE raga_ops.campaign_batches
       SET batch_status = 'manual_review', last_error_code = p_error_code, updated_at = now()
     WHERE project_code = p_project_code
       AND campaign_batch_id = p_campaign_batch_id
       AND n8n_execution_id = p_n8n_execution_id
       AND batch_status IN ('reserved', 'revealing', 'prepared', 'failed');
    GET DIAGNOSTICS v_updated = ROW_COUNT;
    RETURN v_updated = 1;
END;
$$;

CREATE TABLE IF NOT EXISTS raga_ops.reply_event_ledger (
    project_code TEXT NOT NULL CHECK (project_code = 'RAGA_RETAIL_MX'),
    event_key_sha256 TEXT NOT NULL CHECK (event_key_sha256 ~ '^[0-9a-f]{64}$'),
    snov_campaign_id TEXT NOT NULL,
    campaign_batch_id TEXT,
    odoo_lead_id BIGINT,
    event_status TEXT NOT NULL DEFAULT 'processing'
        CHECK (event_status IN ('processing', 'processed', 'ignored', 'manual_review', 'failed_safe')),
    reply_category TEXT
        CHECK (reply_category IS NULL OR reply_category IN ('positive', 'rejection', 'do_not_contact', 'neutral', 'out_of_office', 'manual_review')),
    n8n_execution_id TEXT NOT NULL,
    error_code TEXT CHECK (error_code IS NULL OR error_code ~ '^[a-z0-9_]{1,64}$'),
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (project_code, event_key_sha256),
    CONSTRAINT reply_event_campaign_id_not_blank CHECK (length(btrim(snov_campaign_id)) > 0),
    CONSTRAINT reply_event_execution_id_not_blank CHECK (length(btrim(n8n_execution_id)) > 0),
    CONSTRAINT reply_event_batch_fk FOREIGN KEY (project_code, campaign_batch_id)
        REFERENCES raga_ops.campaign_batches (project_code, campaign_batch_id)
);

CREATE INDEX IF NOT EXISTS reply_event_batch_status_idx
    ON raga_ops.reply_event_ledger (project_code, campaign_batch_id, event_status)
    WHERE campaign_batch_id IS NOT NULL;

CREATE TABLE IF NOT EXISTS raga_ops.escalation_claims (
    project_code TEXT NOT NULL CHECK (project_code = 'RAGA_RETAIL_MX'),
    campaign_batch_id TEXT NOT NULL,
    escalation_reason TEXT NOT NULL DEFAULT 'no_reply_after_sequence'
        CHECK (escalation_reason = 'no_reply_after_sequence'),
    claim_status TEXT NOT NULL DEFAULT 'reserved'
        CHECK (claim_status IN ('reserved', 'task_created', 'manual_review')),
    n8n_execution_id TEXT NOT NULL,
    odoo_task_id BIGINT,
    error_code TEXT CHECK (error_code IS NULL OR error_code ~ '^[a-z0-9_]{1,64}$'),
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (project_code, campaign_batch_id, escalation_reason),
    CONSTRAINT escalation_batch_fk FOREIGN KEY (project_code, campaign_batch_id)
        REFERENCES raga_ops.campaign_batches (project_code, campaign_batch_id),
    CONSTRAINT escalation_execution_id_not_blank CHECK (length(btrim(n8n_execution_id)) > 0),
    CONSTRAINT escalation_task_id_required CHECK (claim_status <> 'task_created' OR odoo_task_id IS NOT NULL)
);

CREATE OR REPLACE FUNCTION raga_ops.claim_reply_event(
    p_project_code TEXT,
    p_event_key_sha256 TEXT,
    p_snov_campaign_id TEXT,
    p_campaign_batch_id TEXT,
    p_odoo_lead_id BIGINT,
    p_n8n_execution_id TEXT
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, raga_ops
AS $$
DECLARE
    v_inserted INTEGER;
BEGIN
    IF p_project_code IS DISTINCT FROM 'RAGA_RETAIL_MX' THEN
        RAISE EXCEPTION 'unsupported_project_code' USING ERRCODE = '22023';
    END IF;
    IF p_event_key_sha256 IS NULL OR p_event_key_sha256 !~ '^[0-9a-f]{64}$' THEN
        RAISE EXCEPTION 'invalid_reply_event_key' USING ERRCODE = '22023';
    END IF;
    IF p_snov_campaign_id IS NULL OR length(btrim(p_snov_campaign_id)) = 0 THEN
        RAISE EXCEPTION 'missing_snov_campaign_id' USING ERRCODE = '22023';
    END IF;
    IF p_campaign_batch_id IS NULL OR length(btrim(p_campaign_batch_id)) = 0 THEN
        RAISE EXCEPTION 'missing_campaign_batch_id' USING ERRCODE = '22023';
    END IF;
    IF p_n8n_execution_id IS NULL OR length(btrim(p_n8n_execution_id)) = 0 THEN
        RAISE EXCEPTION 'missing_n8n_execution_id' USING ERRCODE = '22023';
    END IF;

    -- Do not allow a campaign ID from outside W1's registered project batches
    -- to reach Odoo. The workflow must map the response to this exact batch.
    IF NOT EXISTS (
        SELECT 1
          FROM raga_ops.campaign_batches b
         WHERE b.project_code = p_project_code
           AND b.campaign_batch_id = p_campaign_batch_id
           AND b.snov_campaign_id = p_snov_campaign_id
           AND b.batch_status IN ('active', 'completed')
    ) THEN
        RAISE EXCEPTION 'campaign_not_registered_for_project_batch' USING ERRCODE = '42501';
    END IF;
    IF p_odoo_lead_id IS NOT NULL AND NOT EXISTS (
        SELECT 1
          FROM raga_ops.prospect_candidate_ledger l
         WHERE l.project_code = p_project_code
           AND l.campaign_batch_id = p_campaign_batch_id
           AND l.odoo_lead_id = p_odoo_lead_id
           AND l.candidate_key_quality = 'strong'
           AND l.ledger_status IN ('reserved', 'revealed', 'campaign_enrolled')
    ) THEN
        RAISE EXCEPTION 'odoo_lead_not_reserved_in_campaign_batch' USING ERRCODE = '42501';
    END IF;

    INSERT INTO raga_ops.reply_event_ledger (
        project_code, event_key_sha256, snov_campaign_id,
        campaign_batch_id, odoo_lead_id, n8n_execution_id
    ) VALUES (
        p_project_code, p_event_key_sha256, p_snov_campaign_id,
        p_campaign_batch_id, p_odoo_lead_id, p_n8n_execution_id
    )
    ON CONFLICT (project_code, event_key_sha256) DO NOTHING;
    GET DIAGNOSTICS v_inserted = ROW_COUNT;
    RETURN v_inserted = 1;
END;
$$;

CREATE OR REPLACE FUNCTION raga_ops.finish_reply_event(
    p_project_code TEXT,
    p_event_key_sha256 TEXT,
    p_n8n_execution_id TEXT,
    p_event_status TEXT,
    p_reply_category TEXT,
    p_campaign_batch_id TEXT,
    p_odoo_lead_id BIGINT,
    p_error_code TEXT DEFAULT NULL
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, raga_ops
AS $$
DECLARE
    v_updated INTEGER;
BEGIN
    IF p_project_code IS DISTINCT FROM 'RAGA_RETAIL_MX' THEN
        RAISE EXCEPTION 'unsupported_project_code' USING ERRCODE = '22023';
    END IF;
    IF p_event_status NOT IN ('processed', 'ignored', 'manual_review', 'failed_safe') THEN
        RAISE EXCEPTION 'invalid_reply_event_status' USING ERRCODE = '22023';
    END IF;
    IF p_reply_category IS NOT NULL AND p_reply_category NOT IN ('positive', 'rejection', 'do_not_contact', 'neutral', 'out_of_office', 'manual_review') THEN
        RAISE EXCEPTION 'invalid_reply_category' USING ERRCODE = '22023';
    END IF;
    IF p_error_code IS NOT NULL AND p_error_code !~ '^[a-z0-9_]{1,64}$' THEN
        RAISE EXCEPTION 'invalid_error_code' USING ERRCODE = '22023';
    END IF;

    UPDATE raga_ops.reply_event_ledger
       SET event_status = p_event_status,
           reply_category = p_reply_category,
           error_code = p_error_code,
           updated_at = now()
     WHERE project_code = p_project_code
       AND event_key_sha256 = p_event_key_sha256
       AND campaign_batch_id = p_campaign_batch_id
       AND odoo_lead_id IS NOT DISTINCT FROM p_odoo_lead_id
       AND n8n_execution_id = p_n8n_execution_id
       AND event_status = 'processing';
    GET DIAGNOSTICS v_updated = ROW_COUNT;
    RETURN v_updated = 1;
END;
$$;

-- Exactly one execution may reserve a no-reply task key for a campaign batch.
-- A timeout after the Odoo create call deliberately remains locked for manual
-- reconciliation; retrying task creation blind could create duplicate tasks.
CREATE OR REPLACE FUNCTION raga_ops.claim_no_reply_escalation(
    p_project_code TEXT,
    p_campaign_batch_id TEXT,
    p_n8n_execution_id TEXT
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, raga_ops
AS $$
DECLARE
    v_batch_status TEXT;
    v_inserted INTEGER;
BEGIN
    IF p_project_code IS DISTINCT FROM 'RAGA_RETAIL_MX' THEN
        RAISE EXCEPTION 'unsupported_project_code' USING ERRCODE = '22023';
    END IF;
    IF p_campaign_batch_id IS NULL OR length(btrim(p_campaign_batch_id)) = 0 THEN
        RAISE EXCEPTION 'invalid_campaign_batch_id' USING ERRCODE = '22023';
    END IF;
    IF p_n8n_execution_id IS NULL OR length(btrim(p_n8n_execution_id)) = 0 THEN
        RAISE EXCEPTION 'missing_n8n_execution_id' USING ERRCODE = '22023';
    END IF;

    PERFORM pg_advisory_xact_lock(hashtext('raga_ops:w3:' || p_project_code));
    SELECT b.batch_status INTO v_batch_status
      FROM raga_ops.campaign_batches b
     WHERE b.project_code = p_project_code
       AND b.campaign_batch_id = p_campaign_batch_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'campaign_batch_not_found' USING ERRCODE = 'P0002';
    END IF;
    IF v_batch_status IS DISTINCT FROM 'completed' THEN
        RAISE EXCEPTION 'campaign_batch_not_completed' USING ERRCODE = '55000';
    END IF;

    INSERT INTO raga_ops.escalation_claims (
        project_code, campaign_batch_id, n8n_execution_id
    ) VALUES (p_project_code, p_campaign_batch_id, p_n8n_execution_id)
    ON CONFLICT (project_code, campaign_batch_id, escalation_reason) DO NOTHING;
    GET DIAGNOSTICS v_inserted = ROW_COUNT;
    RETURN v_inserted = 1;
END;
$$;

CREATE OR REPLACE FUNCTION raga_ops.finish_no_reply_escalation(
    p_project_code TEXT,
    p_campaign_batch_id TEXT,
    p_n8n_execution_id TEXT,
    p_odoo_task_id BIGINT
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, raga_ops
AS $$
DECLARE
    v_updated INTEGER;
BEGIN
    IF p_project_code IS DISTINCT FROM 'RAGA_RETAIL_MX' THEN
        RAISE EXCEPTION 'unsupported_project_code' USING ERRCODE = '22023';
    END IF;
    IF p_campaign_batch_id IS NULL OR length(btrim(p_campaign_batch_id)) = 0 THEN
        RAISE EXCEPTION 'invalid_campaign_batch_id' USING ERRCODE = '22023';
    END IF;
    IF p_n8n_execution_id IS NULL OR length(btrim(p_n8n_execution_id)) = 0 OR p_odoo_task_id IS NULL OR p_odoo_task_id < 1 THEN
        RAISE EXCEPTION 'missing_execution_or_odoo_task_id' USING ERRCODE = '22023';
    END IF;

    UPDATE raga_ops.escalation_claims
       SET claim_status = 'task_created',
           odoo_task_id = p_odoo_task_id,
           updated_at = now()
     WHERE project_code = p_project_code
       AND campaign_batch_id = p_campaign_batch_id
       AND escalation_reason = 'no_reply_after_sequence'
       AND claim_status = 'reserved'
       AND n8n_execution_id = p_n8n_execution_id;
    GET DIAGNOSTICS v_updated = ROW_COUNT;
    RETURN v_updated = 1;
END;
$$;

CREATE OR REPLACE FUNCTION raga_ops.flag_no_reply_escalation_for_review(
    p_project_code TEXT,
    p_campaign_batch_id TEXT,
    p_n8n_execution_id TEXT,
    p_error_code TEXT
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, raga_ops
AS $$
DECLARE
    v_updated INTEGER;
BEGIN
    IF p_project_code IS DISTINCT FROM 'RAGA_RETAIL_MX' THEN
        RAISE EXCEPTION 'unsupported_project_code' USING ERRCODE = '22023';
    END IF;
    IF p_campaign_batch_id IS NULL OR length(btrim(p_campaign_batch_id)) = 0 OR p_n8n_execution_id IS NULL OR length(btrim(p_n8n_execution_id)) = 0 THEN
        RAISE EXCEPTION 'missing_escalation_claim_identity' USING ERRCODE = '22023';
    END IF;
    IF p_error_code IS NULL OR p_error_code !~ '^[a-z0-9_]{1,64}$' THEN
        RAISE EXCEPTION 'invalid_error_code' USING ERRCODE = '22023';
    END IF;

    UPDATE raga_ops.escalation_claims
       SET claim_status = 'manual_review',
           error_code = p_error_code,
           updated_at = now()
     WHERE project_code = p_project_code
       AND campaign_batch_id = p_campaign_batch_id
       AND escalation_reason = 'no_reply_after_sequence'
       AND claim_status = 'reserved'
       AND n8n_execution_id = p_n8n_execution_id;
    GET DIAGNOSTICS v_updated = ROW_COUNT;
    RETURN v_updated = 1;
END;
$$;

REVOKE ALL ON FUNCTION raga_ops.claim_reply_event(TEXT, TEXT, TEXT, TEXT, BIGINT, TEXT) FROM PUBLIC;
REVOKE ALL ON FUNCTION raga_ops.finish_reply_event(TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, BIGINT, TEXT) FROM PUBLIC;
REVOKE ALL ON FUNCTION raga_ops.start_workflow_run(TEXT, TEXT, TEXT, TEXT, TEXT) FROM PUBLIC;
REVOKE ALL ON FUNCTION raga_ops.finish_workflow_run(TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, INTEGER, INTEGER, INTEGER, INTEGER, INTEGER, INTEGER, INTEGER, INTEGER, INTEGER, INTEGER, INTEGER, TEXT) FROM PUBLIC;
REVOKE ALL ON FUNCTION raga_ops.prepare_campaign_batch(TEXT, TEXT, TEXT, TEXT, TEXT, INTEGER) FROM PUBLIC;
REVOKE ALL ON FUNCTION raga_ops.activate_campaign_batch(TEXT, TEXT, TEXT) FROM PUBLIC;
REVOKE ALL ON FUNCTION raga_ops.complete_campaign_batch(TEXT, TEXT, TEXT) FROM PUBLIC;
REVOKE ALL ON FUNCTION raga_ops.flag_campaign_batch_for_review(TEXT, TEXT, TEXT, TEXT) FROM PUBLIC;
REVOKE ALL ON FUNCTION raga_ops.claim_no_reply_escalation(TEXT, TEXT, TEXT) FROM PUBLIC;
REVOKE ALL ON FUNCTION raga_ops.finish_no_reply_escalation(TEXT, TEXT, TEXT, BIGINT) FROM PUBLIC;
REVOKE ALL ON FUNCTION raga_ops.flag_no_reply_escalation_for_review(TEXT, TEXT, TEXT, TEXT) FROM PUBLIC;
REVOKE ALL ON FUNCTION raga_ops.claim_w0_odoo_lead_create(TEXT, TEXT, TEXT) FROM PUBLIC;
REVOKE ALL ON FUNCTION raga_ops.finish_w0_odoo_lead_create(TEXT, TEXT, TEXT, BIGINT) FROM PUBLIC;
REVOKE ALL ON FUNCTION raga_ops.flag_w0_odoo_lead_create_for_review(TEXT, TEXT, TEXT, TEXT) FROM PUBLIC;

COMMENT ON TABLE raga_ops.reply_event_ledger IS
    'W2 idempotency ledger. Stores a SHA-256 event key and CRM/campaign identifiers only; never stores the raw reply, email, name, or API reply body.';
COMMENT ON FUNCTION raga_ops.reserve_campaign_batch(TEXT, TEXT, TEXT, JSONB, INTEGER) IS
    'W1 atomically reserves exact Odoo leads whose W0 ledger state is odoo_created. Existing batches and repeated candidate reservations require reconciliation.';
COMMENT ON FUNCTION raga_ops.claim_reply_event(TEXT, TEXT, TEXT, TEXT, BIGINT, TEXT) IS
    'W2 accepts only a campaign registered to the exact active/completed batch and, when resolved, an Odoo lead reserved in that same batch.';
COMMENT ON TABLE raga_ops.escalation_claims IS
    'W3 atomic one-task claim by project and campaign batch. An ambiguous Odoo create stays reserved/manual_review and is reconciled before retry.';
COMMENT ON FUNCTION raga_ops.prepare_campaign_batch(TEXT, TEXT, TEXT, TEXT, TEXT, INTEGER) IS
    'W1 records Snov list/campaign IDs and exact recipient count after preparation of a new draft. Does not launch or enroll a live campaign.';
COMMENT ON FUNCTION raga_ops.activate_campaign_batch(TEXT, TEXT, TEXT) IS
    'W1 one-way transition from a fully prepared campaign to active after the separately gated Snov start action succeeds.';
COMMENT ON FUNCTION raga_ops.flag_campaign_batch_for_review(TEXT, TEXT, TEXT, TEXT) IS
    'W1 closes the reservation to automated retry when Snov outcomes are ambiguous; an operator reconciles the external state first.';
COMMENT ON FUNCTION raga_ops.start_workflow_run(TEXT, TEXT, TEXT, TEXT, TEXT) IS
    'Idempotently starts a sanitized audit row only for the workflow code matching the authenticated database role.';
COMMENT ON FUNCTION raga_ops.finish_workflow_run(TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, INTEGER, INTEGER, INTEGER, INTEGER, INTEGER, INTEGER, INTEGER, INTEGER, INTEGER, INTEGER, INTEGER, TEXT) IS
    'Finishes an audit row with aggregate metrics only; a workflow role can update only its own workflow code.';
COMMENT ON FUNCTION raga_ops.claim_w0_odoo_lead_create(TEXT, TEXT, TEXT) IS
    'Atomically claims one queued strong W0 identity before the CRM create call. A repeated/concurrent execution cannot claim it; an ambiguous CRM outcome remains pending for manual reconciliation.';
COMMENT ON FUNCTION raga_ops.finish_w0_odoo_lead_create(TEXT, TEXT, TEXT, BIGINT) IS
    'Links the Odoo lead ID returned by the owning W0 execution and moves the ledger row from odoo_pending to odoo_created.';
COMMENT ON FUNCTION raga_ops.flag_w0_odoo_lead_create_for_review(TEXT, TEXT, TEXT, TEXT) IS
    'Closes an ambiguous W0 CRM create claim for manual reconciliation without automatic retry or a second lead create.';

COMMIT;
