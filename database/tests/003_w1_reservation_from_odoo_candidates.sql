-- Transactional QA for the W1 reservation contract.
-- Run only in an isolated QA database after migrations 001 and 003.
-- All rows are synthetic and rolled back. Never run against production Odoo data.
BEGIN;

INSERT INTO raga_ops.prospect_candidate_ledger (
    project_code, candidate_key, candidate_key_quality, ledger_status,
    search_batch_id, odoo_lead_id, snov_email_reveal_ref,
    candidate_payload, n8n_execution_id, result_detail
)
VALUES
    ('RAGA_RETAIL_MX', 'li1:1111111111111111111111111111111111111111111111111111111111111111', 'strong', 'queued', 'qa-w1', 999999901, 'qa-ref-1', '{"first_name":"QA"}'::jsonb, 'qa-seed', 'qa_test'),
    ('RAGA_RETAIL_MX', 'li1:2222222222222222222222222222222222222222222222222222222222222222', 'strong', 'queued', 'qa-w1', 999999902, 'qa-ref-2', '{"first_name":"QA"}'::jsonb, 'qa-seed', 'qa_test'),
    ('RAGA_RETAIL_MX', 'li1:3333333333333333333333333333333333333333333333333333333333333333', 'strong', 'queued', 'qa-w1', 999999903, 'qa-ref-3', '{"first_name":"QA"}'::jsonb, 'qa-seed', 'qa_test')
ON CONFLICT (project_code, candidate_key) DO NOTHING;

DO $$
DECLARE
    v_reserved BIGINT[];
    v_revealed INTEGER;
    v_mapping_mismatch_rejected BOOLEAN := false;
    v_duplicate_rejected BOOLEAN := false;
    v_stale_selection_rejected BOOLEAN := false;
BEGIN
    BEGIN
        PERFORM 1
          FROM raga_ops.reserve_campaign_batch(
              'RAGA_RETAIL_MX', 'qa-batch-mismatch', 'qa-exec-mismatch',
              '[{"candidate_key":"li1:1111111111111111111111111111111111111111111111111111111111111111","odoo_lead_id":999999999}]'::jsonb,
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
          '[{"candidate_key":"li1:1111111111111111111111111111111111111111111111111111111111111111","odoo_lead_id":999999901},{"candidate_key":"li1:2222222222222222222222222222222222222222222222222222222222222222","odoo_lead_id":999999902}]'::jsonb,
          30
      ) r;

    IF v_reserved IS DISTINCT FROM ARRAY[999999901::BIGINT, 999999902::BIGINT] THEN
        RAISE EXCEPTION 'Reservation did not match the exact Odoo selection: %', v_reserved;
    END IF;

    SELECT count(*)::INTEGER INTO v_revealed
      FROM raga_ops.begin_campaign_batch_reveal('RAGA_RETAIL_MX', 'qa-batch-001', 'qa-exec-001');
    IF v_revealed <> 2 THEN
        RAISE EXCEPTION 'Expected two one-time reveal references; found %', v_revealed;
    END IF;

    BEGIN
        PERFORM 1
          FROM raga_ops.begin_campaign_batch_reveal('RAGA_RETAIL_MX', 'qa-batch-001', 'qa-exec-001');
    EXCEPTION WHEN SQLSTATE '55000' THEN
        v_duplicate_rejected := true;
    END;
    IF NOT v_duplicate_rejected THEN
        RAISE EXCEPTION 'A repeated reveal handoff was not rejected';
    END IF;

    BEGIN
        PERFORM 1
          FROM raga_ops.reserve_campaign_batch(
              'RAGA_RETAIL_MX', 'qa-batch-002', 'qa-exec-002',
              '[{"candidate_key":"li1:3333333333333333333333333333333333333333333333333333333333333333","odoo_lead_id":999999903}]'::jsonb,
              30
          );
    EXCEPTION WHEN SQLSTATE '55000' THEN
        v_stale_selection_rejected := true;
    END;
    IF NOT v_stale_selection_rejected THEN
        RAISE EXCEPTION 'The existing open batch did not block another reservation';
    END IF;

    IF EXISTS (
        SELECT 1 FROM raga_ops.prospect_candidate_ledger
         WHERE project_code = 'RAGA_RETAIL_MX'
           AND odoo_lead_id = 999999903
           AND ledger_status <> 'queued'
    ) THEN
        RAISE EXCEPTION 'A non-selected Odoo candidate was reserved';
    END IF;
END $$;

ROLLBACK;
