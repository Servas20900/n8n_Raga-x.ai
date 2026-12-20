-- Isolated idempotency smoke test. It rolls back its own QA row.
-- Run after migration 001 on the intended PostgreSQL database.
BEGIN;

INSERT INTO raga_ops.prospect_candidate_ledger (
    project_code, candidate_key, candidate_key_quality, ledger_status,
    search_batch_id, n8n_execution_id, candidate_payload, result_detail
)
VALUES (
    'RAGA_RETAIL_MX_QA_SQL_TEST',
    'li1:0000000000000000000000000000000000000000000000000000000000000000',
    'strong', 'qa_test', 'qa-smoke-rollback', 'qa-smoke-rollback', '{}'::jsonb, 'temporary idempotency test'
)
ON CONFLICT (project_code, candidate_key) DO NOTHING;

-- Repeating the same identity attempts a different status. DO NOTHING must preserve qa_test.
INSERT INTO raga_ops.prospect_candidate_ledger (
    project_code, candidate_key, candidate_key_quality, ledger_status,
    search_batch_id, n8n_execution_id, candidate_payload, result_detail
)
VALUES (
    'RAGA_RETAIL_MX_QA_SQL_TEST',
    'li1:0000000000000000000000000000000000000000000000000000000000000000',
    'strong', 'queued', 'qa-smoke-rollback-second', 'qa-smoke-rollback-second', '{}'::jsonb, 'must not overwrite first state'
)
ON CONFLICT (project_code, candidate_key) DO NOTHING;

DO $$
DECLARE
    row_count INTEGER;
    stored_status TEXT;
BEGIN
    SELECT COUNT(*), MIN(ledger_status)
      INTO row_count, stored_status
      FROM raga_ops.prospect_candidate_ledger
     WHERE project_code = 'RAGA_RETAIL_MX_QA_SQL_TEST'
       AND candidate_key = 'li1:0000000000000000000000000000000000000000000000000000000000000000';
    IF row_count <> 1 THEN
        RAISE EXCEPTION 'Expected exactly one QA row after duplicate insert; found %', row_count;
    END IF;
    IF stored_status <> 'qa_test' THEN
        RAISE EXCEPTION 'Duplicate insert changed status; expected qa_test, found %', stored_status;
    END IF;
END $$;

SELECT project_code, candidate_key, ledger_status
FROM raga_ops.prospect_candidate_ledger
WHERE project_code = 'RAGA_RETAIL_MX_QA_SQL_TEST'
  AND candidate_key = 'li1:0000000000000000000000000000000000000000000000000000000000000000';

ROLLBACK;
