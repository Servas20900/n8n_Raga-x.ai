-- Transactional QA for W2 reply-event de-duplication and W3 escalation claims.
-- Run only in isolated raga_ops_qa after migrations 001-005.
BEGIN;

INSERT INTO raga_ops.campaign_batches (
    project_code, campaign_batch_id, batch_status, n8n_execution_id, candidate_count, snov_campaign_id
) VALUES
    ('RAGA_RETAIL_MX', 'qa-005-silence-batch', 'completed', 'qa-seed', 1, 'qa-campaign-2');

INSERT INTO raga_ops.prospect_candidate_ledger (
    project_code, candidate_key, candidate_key_quality, ledger_status,
    search_batch_id, candidate_payload, n8n_execution_id, company_name, snov_email_reveal_ref
) VALUES (
    'RAGA_RETAIL_MX', 'li1:' || repeat('b', 64), 'strong', 'queued',
    'qa-search-005', '{}'::jsonb, 'qa-w0-origin', 'QA company', 'qa-reveal-ref'
);

DO $$
DECLARE
    v_claimed BOOLEAN;
    v_finished BOOLEAN;
    v_count INTEGER;
    v_status TEXT;
    v_task BIGINT;
    v_list TEXT;
    v_campaign TEXT;
    v_recipient_count INTEGER;
    v_lead_id BIGINT;
    v_payload JSONB;
    v_search_batch TEXT;
    v_company TEXT;
BEGIN
    SELECT * INTO v_claimed, v_lead_id, v_payload, v_search_batch, v_company
      FROM raga_ops.claim_w0_odoo_lead_create(
          'RAGA_RETAIL_MX', 'li1:' || repeat('b', 64), 'qa-w0-exec-1'
      );
    IF v_claimed IS DISTINCT FROM true OR v_lead_id IS NOT NULL
       OR v_search_batch IS DISTINCT FROM 'qa-search-005' OR v_company IS DISTINCT FROM 'QA company' THEN
        RAISE EXCEPTION 'First W0 Odoo lead-create claim was not accepted or returned unexpected candidate data';
    END IF;

    SELECT * INTO v_claimed, v_lead_id, v_payload, v_search_batch, v_company
      FROM raga_ops.claim_w0_odoo_lead_create(
          'RAGA_RETAIL_MX', 'li1:' || repeat('b', 64), 'qa-w0-exec-2'
      );
    IF v_claimed IS DISTINCT FROM false THEN RAISE EXCEPTION 'Repeated W0 lead-create claim was accepted twice'; END IF;

    SELECT raga_ops.finish_w0_odoo_lead_create(
        'RAGA_RETAIL_MX', 'li1:' || repeat('b', 64), 'qa-w0-exec-1', 999999904
    ) INTO v_finished;
    IF v_finished IS DISTINCT FROM true THEN RAISE EXCEPTION 'W0 Odoo lead-create claim did not finish for its owner'; END IF;

    SELECT * INTO v_claimed, v_lead_id, v_payload, v_search_batch, v_company
      FROM raga_ops.claim_w0_odoo_lead_create(
          'RAGA_RETAIL_MX', 'li1:' || repeat('b', 64), 'qa-w0-exec-3'
      );
    IF v_claimed IS DISTINCT FROM false OR v_lead_id IS DISTINCT FROM 999999904 THEN
        RAISE EXCEPTION 'W0 existing lead was not returned as a non-claimable idempotent result';
    END IF;

    SELECT count(*)::INTEGER INTO v_count
      FROM raga_ops.reserve_campaign_batch(
          'RAGA_RETAIL_MX', 'qa-005-reply-batch', 'qa-w1-exec-1',
          jsonb_build_array(jsonb_build_object(
              'candidate_key', 'li1:' || repeat('b', 64),
              'odoo_lead_id', 999999904
          )),
          1
      );
    IF v_count <> 1 THEN RAISE EXCEPTION 'W1 did not reserve the lead created by W0'; END IF;

    BEGIN
        PERFORM raga_ops.reserve_campaign_batch(
            'RAGA_RETAIL_MX', 'qa-005-reply-batch', 'qa-w1-exec-retry',
            jsonb_build_array(jsonb_build_object(
                'candidate_key', 'li1:' || repeat('b', 64),
                'odoo_lead_id', 999999904
            )),
            1
        );
        RAISE EXCEPTION 'W1 repeated reservation unexpectedly succeeded';
    EXCEPTION WHEN SQLSTATE '55000' THEN
        NULL;
    END;

    SELECT count(*)::INTEGER INTO v_count
      FROM raga_ops.begin_campaign_batch_reveal(
          'RAGA_RETAIL_MX', 'qa-005-reply-batch', 'qa-w1-exec-1'
      );
    IF v_count <> 1 THEN RAISE EXCEPTION 'W1 reveal handoff did not return exactly the reserved candidate'; END IF;

    SELECT raga_ops.prepare_campaign_batch(
        'RAGA_RETAIL_MX', 'qa-005-reply-batch', 'qa-w1-exec-1', 'qa-list-1', 'qa-campaign-1', 1
    ) INTO v_finished;
    IF v_finished IS DISTINCT FROM true THEN RAISE EXCEPTION 'W1 did not prepare the W0-created lead for its Snov batch'; END IF;
    SELECT raga_ops.activate_campaign_batch(
        'RAGA_RETAIL_MX', 'qa-005-reply-batch', 'qa-w1-exec-1'
    ) INTO v_finished;
    IF v_finished IS DISTINCT FROM true THEN RAISE EXCEPTION 'W1 did not activate the prepared reply batch'; END IF;

    SELECT raga_ops.claim_reply_event(
        'RAGA_RETAIL_MX', repeat('a', 64), 'qa-campaign-1', 'qa-005-reply-batch', 999999904, 'qa-w2-exec-1'
    ) INTO v_claimed;
    IF v_claimed IS DISTINCT FROM true THEN RAISE EXCEPTION 'First reply event claim was not accepted'; END IF;

    BEGIN
        PERFORM raga_ops.claim_reply_event(
            'RAGA_RETAIL_MX', repeat('d', 64), 'foreign-campaign', 'qa-005-reply-batch', 999999904, 'qa-w2-exec-foreign-campaign'
        );
        RAISE EXCEPTION 'A campaign ID not recorded by W1 was accepted by W2';
    EXCEPTION WHEN insufficient_privilege THEN
        NULL;
    END;

    BEGIN
        PERFORM raga_ops.claim_reply_event(
            'RAGA_RETAIL_MX', repeat('c', 64), 'qa-campaign-1', 'qa-005-reply-batch', 999999999, 'qa-w2-exec-foreign'
        );
        RAISE EXCEPTION 'A lead not reserved in this campaign batch was accepted by W2';
    EXCEPTION WHEN insufficient_privilege THEN
        NULL;
    END;

    SELECT raga_ops.claim_reply_event(
        'RAGA_RETAIL_MX', repeat('a', 64), 'qa-campaign-1', 'qa-005-reply-batch', 999999904, 'qa-w2-exec-2'
    ) INTO v_claimed;
    IF v_claimed IS DISTINCT FROM false THEN RAISE EXCEPTION 'Repeated reply event was accepted twice'; END IF;

    SELECT raga_ops.finish_reply_event(
        'RAGA_RETAIL_MX', repeat('a', 64), 'qa-w2-exec-1', 'processed', 'positive', 'qa-005-reply-batch', 999999904, NULL
    ) INTO v_finished;
    IF v_finished IS DISTINCT FROM true THEN RAISE EXCEPTION 'Reply event did not finish for its claimant'; END IF;

    SELECT count(*)::INTEGER, min(event_status), min(odoo_lead_id)
      INTO v_count, v_status, v_lead_id
      FROM raga_ops.reply_event_ledger
     WHERE project_code = 'RAGA_RETAIL_MX' AND event_key_sha256 = repeat('a', 64);
    IF v_count <> 1 OR v_status IS DISTINCT FROM 'processed' OR v_lead_id <> 999999904 THEN
        RAISE EXCEPTION 'Expected one processed reply event linked to the reserved lead, got count %, status %, lead %', v_count, v_status, v_lead_id;
    END IF;

    BEGIN
        PERFORM raga_ops.claim_no_reply_escalation(
            'RAGA_RETAIL_MX', 'qa-005-reply-batch', 'qa-w3-too-early'
        );
        RAISE EXCEPTION 'W3 accepted an active batch before the campaign completed';
    EXCEPTION WHEN SQLSTATE '55000' THEN
        NULL;
    END;

    SELECT raga_ops.claim_no_reply_escalation(
        'RAGA_RETAIL_MX', 'qa-005-silence-batch', 'qa-w3-exec-1'
    ) INTO v_claimed;
    IF v_claimed IS DISTINCT FROM true THEN RAISE EXCEPTION 'First W3 claim was not accepted'; END IF;

    SELECT raga_ops.claim_no_reply_escalation(
        'RAGA_RETAIL_MX', 'qa-005-silence-batch', 'qa-w3-exec-2'
    ) INTO v_claimed;
    IF v_claimed IS DISTINCT FROM false THEN RAISE EXCEPTION 'Repeated/concurrent W3 claim was accepted twice'; END IF;

    SELECT raga_ops.finish_no_reply_escalation(
        'RAGA_RETAIL_MX', 'qa-005-silence-batch', 'qa-w3-exec-1', 999999906
    ) INTO v_finished;
    IF v_finished IS DISTINCT FROM true THEN RAISE EXCEPTION 'W3 task completion did not match reservation owner'; END IF;

    SELECT count(*)::INTEGER, min(claim_status), min(odoo_task_id)
      INTO v_count, v_status, v_task
      FROM raga_ops.escalation_claims
     WHERE project_code = 'RAGA_RETAIL_MX'
       AND campaign_batch_id = 'qa-005-silence-batch'
       AND escalation_reason = 'no_reply_after_sequence';
    IF v_count <> 1 OR v_status IS DISTINCT FROM 'task_created' OR v_task <> 999999906 THEN
        RAISE EXCEPTION 'Expected one completed W3 task claim, got count %, status %, task %', v_count, v_status, v_task;
    END IF;

    SELECT raga_ops.claim_no_reply_escalation(
        'RAGA_RETAIL_MX', 'qa-005-silence-batch', 'qa-w3-exec-3'
    ) INTO v_claimed;
    IF v_claimed IS DISTINCT FROM false THEN RAISE EXCEPTION 'Completed W3 claim was reopened'; END IF;

    -- Close the reply batch before opening another campaign batch. The schema
    -- intentionally allows only one reserved/revealing/prepared batch at a time.
    SELECT raga_ops.complete_campaign_batch(
        'RAGA_RETAIL_MX', 'qa-005-reply-batch', 'qa-w3-close-reply-batch'
    ) INTO v_finished;
    IF v_finished IS DISTINCT FROM true THEN RAISE EXCEPTION 'W3 did not complete the reconciled reply batch'; END IF;

    INSERT INTO raga_ops.campaign_batches (
        project_code, campaign_batch_id, batch_status, n8n_execution_id, candidate_count
    ) VALUES (
        'RAGA_RETAIL_MX', 'qa-005-prepare-batch', 'revealing', 'qa-w1-exec-2', 3
    );

    SELECT raga_ops.prepare_campaign_batch(
        'RAGA_RETAIL_MX', 'qa-005-prepare-batch', 'qa-w1-exec-2', 'qa-list-005', 'qa-campaign-005', 2
    ) INTO v_finished;
    IF v_finished IS DISTINCT FROM true THEN RAISE EXCEPTION 'W1 did not prepare the reserved draft batch'; END IF;
    SELECT raga_ops.activate_campaign_batch(
        'RAGA_RETAIL_MX', 'qa-005-prepare-batch', 'qa-w1-exec-2'
    ) INTO v_finished;
    IF v_finished IS DISTINCT FROM true THEN RAISE EXCEPTION 'W1 did not activate the prepared batch'; END IF;
    SELECT raga_ops.complete_campaign_batch(
        'RAGA_RETAIL_MX', 'qa-005-prepare-batch', 'qa-w3-exec-complete'
    ) INTO v_finished;
    IF v_finished IS DISTINCT FROM true THEN RAISE EXCEPTION 'W3 did not complete the active batch'; END IF;

    SELECT count(*)::INTEGER, min(batch_status), min(snov_list_id), min(snov_campaign_id), min(recipient_count)
      INTO v_count, v_status, v_list, v_campaign, v_recipient_count
      FROM raga_ops.campaign_batches
     WHERE project_code = 'RAGA_RETAIL_MX' AND campaign_batch_id = 'qa-005-prepare-batch';
    IF v_count <> 1 OR v_status IS DISTINCT FROM 'completed' OR v_list IS DISTINCT FROM 'qa-list-005'
       OR v_campaign IS DISTINCT FROM 'qa-campaign-005' OR v_recipient_count <> 2 THEN
        RAISE EXCEPTION 'Expected prepared/active/completed campaign lifecycle; status %, list %, campaign %, count %', v_status, v_list, v_campaign, v_recipient_count;
    END IF;
END $$;

ROLLBACK;
