-- W1 atomic batch reservation and one-time reveal handoff.
-- Requires migrations 001 and 002. Modifies only the application schema raga_ops.
-- Never apply this against n8n's internal tables or an unverified database.
-- Execute as one transaction; any failed DDL statement must roll back the migration.

BEGIN;

REVOKE CREATE ON SCHEMA raga_ops FROM PUBLIC;

ALTER TABLE raga_ops.prospect_candidate_ledger
    ADD COLUMN IF NOT EXISTS campaign_batch_id TEXT,
    ADD COLUMN IF NOT EXISTS reserved_at TIMESTAMPTZ,
    ADD COLUMN IF NOT EXISTS reservation_execution_id TEXT,
    ADD COLUMN IF NOT EXISTS odoo_lead_id BIGINT;

CREATE UNIQUE INDEX IF NOT EXISTS prospect_candidate_odoo_lead_unique_idx
    ON raga_ops.prospect_candidate_ledger (project_code, odoo_lead_id)
    WHERE odoo_lead_id IS NOT NULL;

CREATE TABLE IF NOT EXISTS raga_ops.campaign_batches (
    project_code TEXT NOT NULL CHECK (project_code = 'RAGA_RETAIL_MX'),
    campaign_batch_id TEXT NOT NULL,
    batch_status TEXT NOT NULL DEFAULT 'reserved'
        CHECK (batch_status IN ('reserved', 'empty', 'revealing', 'prepared', 'enrolled', 'active', 'completed', 'failed', 'manual_review', 'cancelled')),
    n8n_execution_id TEXT NOT NULL,
    candidate_count INTEGER NOT NULL DEFAULT 0 CHECK (candidate_count BETWEEN 0 AND 30),
    snov_list_id TEXT,
    snov_campaign_id TEXT,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (project_code, campaign_batch_id),
    CONSTRAINT campaign_batch_id_not_blank CHECK (length(btrim(campaign_batch_id)) > 0)
);

-- Prevent two batches from being prepared/revealed at the same time. Once a
-- batch is enrolled/active, later 15-day cohorts may proceed independently.
DROP INDEX IF EXISTS raga_ops.campaign_batches_one_open_per_project_idx;
CREATE UNIQUE INDEX IF NOT EXISTS campaign_batches_one_pre_enrollment_batch_per_project_idx
    ON raga_ops.campaign_batches (project_code)
    WHERE batch_status IN ('reserved', 'revealing', 'prepared', 'failed', 'manual_review');

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
         WHERE conname = 'prospect_candidate_campaign_batch_fk'
           AND conrelid = 'raga_ops.prospect_candidate_ledger'::regclass
    ) THEN
        ALTER TABLE raga_ops.prospect_candidate_ledger
            ADD CONSTRAINT prospect_candidate_campaign_batch_fk
            FOREIGN KEY (project_code, campaign_batch_id)
            REFERENCES raga_ops.campaign_batches (project_code, campaign_batch_id);
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
         WHERE conname = 'prospect_reserved_requires_campaign_batch'
           AND conrelid = 'raga_ops.prospect_candidate_ledger'::regclass
    ) THEN
        ALTER TABLE raga_ops.prospect_candidate_ledger
            ADD CONSTRAINT prospect_reserved_requires_campaign_batch
            CHECK (ledger_status NOT IN ('reserved', 'revealed', 'odoo_created', 'campaign_enrolled') OR campaign_batch_id IS NOT NULL);
    END IF;
END $$;

CREATE INDEX IF NOT EXISTS prospect_candidate_batch_status_idx
    ON raga_ops.prospect_candidate_ledger (project_code, campaign_batch_id, ledger_status)
    WHERE campaign_batch_id IS NOT NULL;

-- Remove the earlier ledger-FIFO implementation if this migration is being
-- reapplied after an incomplete local rollout. W1 must reserve the exact Odoo
-- candidates it selected, not silently choose a different set from the ledger.
DROP FUNCTION IF EXISTS raga_ops.reserve_next_campaign_batch(TEXT, TEXT, TEXT, INTEGER);

-- First phase: W1 first selects eligible leads from Odoo, then passes their
-- candidate keys here. The transaction reserves exactly that Odoo selection;
-- it does not silently substitute other ledger rows. No reveal references are
-- returned at this stage.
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

    -- Serialize reservations for this project; do not rely on a read-then-write check.
    PERFORM pg_advisory_xact_lock(hashtext('raga_ops:w1:' || p_project_code));

    -- Fail closed if any Odoo-selected lead is absent, already claimed, or not
    -- linked to a unique strong ledger identity. No substitute rows are taken.
    SELECT count(*)::INTEGER
      INTO v_eligible
      FROM jsonb_array_elements(p_odoo_selection) AS selection(value)
      JOIN raga_ops.prospect_candidate_ledger l
        ON l.candidate_key = value->>'candidate_key'
       AND l.odoo_lead_id = (value->>'odoo_lead_id')::BIGINT
     WHERE l.project_code = p_project_code
       AND l.ledger_status = 'queued'
       AND l.candidate_key_quality = 'strong'
       AND l.candidate_key ~ '^li1:[0-9a-f]{64}$'
       AND NULLIF(btrim(l.snov_email_reveal_ref), '') IS NOT NULL
       AND l.odoo_lead_id IS NOT NULL
       AND l.campaign_batch_id IS NULL;
    IF v_eligible <> v_requested THEN
        RAISE EXCEPTION 'odoo_selection_does_not_match_unreserved_ledger_candidates' USING ERRCODE = '55000';
    END IF;
    PERFORM l.id
      FROM raga_ops.prospect_candidate_ledger l
     WHERE l.project_code = p_project_code
       AND l.candidate_key IN (
           SELECT value->>'candidate_key'
             FROM jsonb_array_elements(p_odoo_selection) AS selection(value)
       )
       AND l.ledger_status = 'queued'
       AND l.campaign_batch_id IS NULL
     FOR UPDATE;

    INSERT INTO raga_ops.campaign_batches (
        project_code, campaign_batch_id, batch_status, n8n_execution_id
    )
    VALUES (p_project_code, p_campaign_batch_id, 'reserved', p_n8n_execution_id)
    ON CONFLICT DO NOTHING;
    GET DIAGNOSTICS v_inserted = ROW_COUNT;

    IF v_inserted = 0 THEN
        IF EXISTS (
            SELECT 1 FROM raga_ops.campaign_batches b
             WHERE b.project_code = p_project_code
               AND b.campaign_batch_id = p_campaign_batch_id
        ) THEN
            -- Same ID is not an automatic retry. Inspect the batch and recover explicitly.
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
       AND l.ledger_status = 'queued'
       AND l.campaign_batch_id IS NULL;
    GET DIAGNOSTICS v_updated = ROW_COUNT;
    IF v_updated <> v_requested THEN
        RAISE EXCEPTION 'candidate_reservation_count_changed_retry_after_reconciliation' USING ERRCODE = '55000';
    END IF;

    UPDATE raga_ops.campaign_batches b
       SET batch_status = 'reserved',
           candidate_count = v_updated,
           updated_at = now()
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

-- Second phase: mark the batch as revealing before disclosing the sensitive
-- Snov reference. Only a batch still in 'reserved' can enter this function.
-- A retry after the transition is rejected, so an ambiguous Snov timeout cannot
-- silently spend reveal credits twice. Reconcile such a batch manually first.
DROP FUNCTION IF EXISTS raga_ops.begin_campaign_batch_reveal(TEXT, TEXT, TEXT);
CREATE OR REPLACE FUNCTION raga_ops.begin_campaign_batch_reveal(
    p_project_code TEXT,
    p_campaign_batch_id TEXT,
    p_n8n_execution_id TEXT
)
RETURNS TABLE (
    candidate_ledger_id BIGINT,
    odoo_lead_id BIGINT,
    project_code TEXT,
    campaign_batch_id TEXT,
    candidate_key TEXT,
    candidate_payload JSONB,
    snov_email_reveal_ref TEXT,
    reservation_execution_id TEXT
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, raga_ops
AS $$
DECLARE
    v_batch_status TEXT;
    v_expected_count INTEGER;
    v_reserved_count INTEGER;
    v_reservation_execution_id TEXT;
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

    PERFORM pg_advisory_xact_lock(hashtext('raga_ops:w1:' || p_project_code));

    SELECT b.batch_status, b.candidate_count, b.n8n_execution_id
      INTO v_batch_status, v_expected_count, v_reservation_execution_id
      FROM raga_ops.campaign_batches b
     WHERE b.project_code = p_project_code
       AND b.campaign_batch_id = p_campaign_batch_id
     FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'campaign_batch_not_found' USING ERRCODE = 'P0002';
    END IF;
    IF v_batch_status IS DISTINCT FROM 'reserved' THEN
        RAISE EXCEPTION 'campaign_batch_not_ready_for_first_reveal_attempt' USING ERRCODE = '55000';
    END IF;
    IF v_reservation_execution_id IS DISTINCT FROM p_n8n_execution_id THEN
        RAISE EXCEPTION 'campaign_batch_execution_mismatch_manual_reconciliation_required' USING ERRCODE = '55000';
    END IF;

    SELECT count(*)::INTEGER
      INTO v_reserved_count
      FROM raga_ops.prospect_candidate_ledger l
     WHERE l.project_code = p_project_code
       AND l.campaign_batch_id = p_campaign_batch_id
       AND l.ledger_status = 'reserved'
       AND NULLIF(btrim(l.snov_email_reveal_ref), '') IS NOT NULL;

    IF v_reserved_count <> v_expected_count OR v_reserved_count = 0 THEN
        RAISE EXCEPTION 'reserved_candidate_count_mismatch_or_empty' USING ERRCODE = '55000';
    END IF;

    UPDATE raga_ops.campaign_batches b
       SET batch_status = 'revealing',
           updated_at = now()
     WHERE b.project_code = p_project_code
       AND b.campaign_batch_id = p_campaign_batch_id;

    RETURN QUERY
    SELECT l.id, l.odoo_lead_id, l.project_code, l.campaign_batch_id, l.candidate_key,
           l.candidate_payload, l.snov_email_reveal_ref, l.reservation_execution_id
      FROM raga_ops.prospect_candidate_ledger l
     WHERE l.project_code = p_project_code
       AND l.campaign_batch_id = p_campaign_batch_id
       AND l.ledger_status = 'reserved'
     ORDER BY l.created_at, l.id;
END;
$$;

-- Safe recovery only before the one-time reveal handoff. Once revealing begins,
-- an operator must reconcile Snov before changing candidate states.
CREATE OR REPLACE FUNCTION raga_ops.cancel_unrevealed_campaign_batch(
    p_project_code TEXT,
    p_campaign_batch_id TEXT
)
RETURNS INTEGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, raga_ops
AS $$
DECLARE
    v_batch_status TEXT;
    v_expected_count INTEGER;
    v_reserved_count INTEGER;
    v_requeued INTEGER;
BEGIN
    IF p_project_code IS DISTINCT FROM 'RAGA_RETAIL_MX' THEN
        RAISE EXCEPTION 'unsupported_project_code' USING ERRCODE = '22023';
    END IF;
    IF p_campaign_batch_id IS NULL OR length(btrim(p_campaign_batch_id)) = 0 THEN
        RAISE EXCEPTION 'invalid_campaign_batch_id' USING ERRCODE = '22023';
    END IF;

    PERFORM pg_advisory_xact_lock(hashtext('raga_ops:w1:' || p_project_code));

    SELECT b.batch_status, b.candidate_count
      INTO v_batch_status, v_expected_count
      FROM raga_ops.campaign_batches b
     WHERE b.project_code = p_project_code
       AND b.campaign_batch_id = p_campaign_batch_id
     FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'campaign_batch_not_found' USING ERRCODE = 'P0002';
    END IF;
    IF v_batch_status IS DISTINCT FROM 'reserved' THEN
        RAISE EXCEPTION 'only_unrevealed_reserved_batches_can_be_cancelled' USING ERRCODE = '55000';
    END IF;

    SELECT count(*)::INTEGER
      INTO v_reserved_count
      FROM raga_ops.prospect_candidate_ledger l
     WHERE l.project_code = p_project_code
       AND l.campaign_batch_id = p_campaign_batch_id
       AND l.ledger_status = 'reserved';
    IF v_reserved_count <> v_expected_count THEN
        RAISE EXCEPTION 'reserved_candidate_count_mismatch_manual_reconciliation_required' USING ERRCODE = '55000';
    END IF;

    UPDATE raga_ops.prospect_candidate_ledger l
       SET ledger_status = 'queued',
           campaign_batch_id = NULL,
           updated_at = now()
     WHERE l.project_code = p_project_code
       AND l.campaign_batch_id = p_campaign_batch_id
       AND l.ledger_status = 'reserved';
    GET DIAGNOSTICS v_requeued = ROW_COUNT;

    UPDATE raga_ops.campaign_batches b
       SET batch_status = 'cancelled',
           updated_at = now()
     WHERE b.project_code = p_project_code
       AND b.campaign_batch_id = p_campaign_batch_id;

    RETURN v_requeued;
END;
$$;

REVOKE ALL ON FUNCTION raga_ops.reserve_campaign_batch(TEXT, TEXT, TEXT, JSONB, INTEGER) FROM PUBLIC;
REVOKE ALL ON FUNCTION raga_ops.begin_campaign_batch_reveal(TEXT, TEXT, TEXT) FROM PUBLIC;
REVOKE ALL ON FUNCTION raga_ops.cancel_unrevealed_campaign_batch(TEXT, TEXT) FROM PUBLIC;

COMMENT ON FUNCTION raga_ops.reserve_campaign_batch(TEXT, TEXT, TEXT, JSONB, INTEGER) IS
    'Atomically reserves exactly the unique (candidate_key, odoo_lead_id) pairs selected from eligible Odoo leads for one RAGA_RETAIL_MX batch, up to 30. Never returns the sensitive Snov reveal reference. A repeated batch ID or stale/mismatched Odoo selection is rejected and requires reconciliation.';

COMMENT ON FUNCTION raga_ops.begin_campaign_batch_reveal(TEXT, TEXT, TEXT) IS
    'One-time transition from reserved to revealing, then returns Snov reveal references. Re-entry after the transition is rejected to prevent blind duplicate credit consumption; ambiguous runs require manual reconciliation.';

COMMENT ON FUNCTION raga_ops.cancel_unrevealed_campaign_batch(TEXT, TEXT) IS
    'Requeues candidates only when a campaign batch is still reserved and has not entered the reveal handoff. Revealing/failed/active batches cannot use this recovery.';

COMMENT ON TABLE raga_ops.campaign_batches IS
    'W1 batch state and Snov IDs for Retail MX. Only one pre-enrollment batch is allowed at a time; enrolled/active 15-day cohorts can overlap. Stuck reserved/revealing/failed states require reconciliation before another reservation.';

COMMIT;
