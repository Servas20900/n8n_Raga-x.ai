-- Transactional QA for the W0 -> W1 reservation contract.
-- Run only in an isolated QA database after migrations 001-005.
-- All rows and fake Odoo IDs are synthetic and rolled back.
BEGIN;

INSERT INTO raga_ops.prospect_candidate_ledger (
    project_code, candidate_key, candidate_key_quality, ledger_status,
    search_batch_id, snov_email_reveal_ref, candidate_payload,
    n8n_execution_id, result_detail
)
VALUES
    ('RAGA_RETAIL_MX', 'li1:1111111111111111111111111111111111111111111111111111111111111111', 'strong', 'queued', 'qa-w1', 'qa-ref-1', '{"first_name":"QA"}'::jsonb, 'qa-seed', 'qa_test'),
    ('RAGA_RETAIL_MX', 'li1:2222222222222222222222222222222222222222222222222222222222222222', 'strong', 'queued', 'qa-w1', 'qa-ref-2', '{"first_name":"QA"}'::jsonb, 'qa-seed', 'qa_test'),
    ('RAGA_RETAIL_MX', 'li1:3333333333333333333333333333333333333333333333333333333333333333', 'strong', 'queued', 'qa-w1', 'qa-ref-3', '{"first_name":"QA"}'::jsonb, 'qa-seed', 'qa_test')
ON CONFLICT (project_code, candidate_key) DO NOTHING;

DO $$
DECLARE
    v_key_1 TEXT := 'li1:1111111111111111111111111111111111111111111111111111111111111111';
    v_key_2 TEXT := 'li1:2222222222222222222222222222222222222222222222222222222222222222';
    v_key_3 TEXT := 'li1:3333333333333333333333333333333333333333333333333333333333333333';
    v_claimed BOOLEAN;
    v_finished BOOLEAN;
    v_reserved BIGINT[];
    v_revealed INTEGER;
    v_mapping_mismatch_rejected BOOLEAN := false;
    v_duplicate_rejected BOOLEAN := false;
    v_stale_selection_rejected BOOLEAN := false;
BEGIN
    -- Simulate W0's claim/create/finish handoff for three new Odoo leads.
    SELECT claimed INTO v_claimed
      FROM raga_ops.claim_w0_odoo_lead_create('RAGA_RETAIL_MX', v_key_1, 'qa-w0-1');
    IF v_claimed IS DISTINCT FROM true THEN RAISE EXCEPTION 'W0 did not claim candidate 1'; END IF;
    SELECT raga_ops.finish_w0_odoo_lead_create('RAGA_RETAIL_MX', v_key_1, 'qa-w0-1', 999999901) INTO v_finished;
    IF v_finished IS DISTINCT FROM true THEN RAISE EXCEPTION 'W0 did not finish candidate 1'; END IF;

    SELECT claimed INTO v_claimed
      FROM raga_ops.claim_w0_odoo_lead_create('RAGA_RETAIL_MX', v_key_2, 'qa-w0-2');
    IF v_claimed IS DISTINCT FROM true THEN RAISE EXCEPTION 'W0 did not claim candidate 2'; END IF;
    SELECT raga_ops.finish_w0_odoo_lead_create('RAGA_RETAIL_MX', v_key_2, 'qa-w0-2', 999999902) INTO v_finished;
    IF v_finished IS DISTINCT FROM true THEN RAISE EXCEPTION 'W0 did not finish candidate 2'; END IF;

    SELECT claimed INTO v_claimed
      FROM raga_ops.claim_w0_odoo_lead_create('RAGA_RETAIL_MX', v_key_3, 'qa-w0-3');
    IF v_claimed IS DISTINCT FROM true THEN RAISE EXCEPTION 'W0 did not claim candidate 3'; END IF;
    SELECT raga_ops.finish_w0_odoo_lead_create('RAGA_RETAIL_MX', v_key_3, 'qa-w0-3', 999999903) INTO v_finished;
    IF v_finished IS DISTINCT FROM true THEN RAISE EXCEPTION 'W0 did not finish candidate 3'; END IF;

    BEGIN
        PERFORM 1
          FROM raga_ops.reserve_campaign_batch(
              'RAGA_RETAIL_MX', 'qa-batch-mismatch', 'qa-exec-mismatch',
              jsonb_build_array(jsonb_build_object('candidate_key', v_key_1, 'odoo_lead_id', 999999999)),
              30
          );
    EXCEPTION WHEN SQLSTATE '55000' THEN
        v_mapping_mismatch_rejected := true;
    END;
    IF NOT v_mapping_mismatch_rejected THEN
        RAISE EXCEPTION 'A mismatched Odoo lead ID was accepted for a candidate key';
    END IF;

    SELECT array_agg(r.odoo_lead_id ORDER BY r.odoo_lead_id)
      INTO v_reserved
      FROM raga_ops.reserve_campaign_batch(
          'RAGA_RETAIL_MX', 'qa-batch-001', 'qa-exec-001',
          jsonb_build_array(
              jsonb_build_object('candidate_key', v_key_1, 'odoo_lead_id', 999999901),
              jsonb_build_object('candidate_key', v_key_2, 'odoo_lead_id', 999999902)
          ),
          30
      ) r;
    IF v_reserved IS DISTINCT FROM ARRAY[999999901::BIGINT, 999999902::BIGINT] THEN
        RAISE EXCEPTION 'Reservation did not match the exact Odoo selection: %', v_reserved;
    END IF;

    SELECT count(*)::INTEGER INTO v_revealed
      FROM raga_ops.begin_campaign_batch_reveal('RAGA_RETAIL_MX', 'qa-batch-001', 'qa-exec-001');
    IF v_revealed <> 2 THEN RAISE EXCEPTION 'Expected two one-time reveal references; found %', v_revealed; END IF;

    BEGIN
        PERFORM 1
          FROM raga_ops.begin_campaign_batch_reveal('RAGA_RETAIL_MX', 'qa-batch-001', 'qa-exec-001');
    EXCEPTION WHEN SQLSTATE '55000' THEN
        v_duplicate_rejected := true;
    END;
    IF NOT v_duplicate_rejected THEN RAISE EXCEPTION 'A repeated reveal handoff was not rejected'; END IF;

    BEGIN
        PERFORM 1
          FROM raga_ops.reserve_campaign_batch(
              'RAGA_RETAIL_MX', 'qa-batch-002', 'qa-exec-002',
              jsonb_build_array(jsonb_build_object('candidate_key', v_key_3, 'odoo_lead_id', 999999903)),
              30
          );
    EXCEPTION WHEN SQLSTATE '55000' THEN
        v_stale_selection_rejected := true;
    END;
    IF NOT v_stale_selection_rejected THEN RAISE EXCEPTION 'The existing open batch did not block another reservation'; END IF;

    IF EXISTS (
        SELECT 1 FROM raga_ops.prospect_candidate_ledger
         WHERE project_code = 'RAGA_RETAIL_MX'
           AND odoo_lead_id = 999999903
           AND ledger_status <> 'odoo_created'
    ) THEN
        RAISE EXCEPTION 'A non-selected Odoo candidate was reserved';
    END IF;
END $$;

ROLLBACK;
