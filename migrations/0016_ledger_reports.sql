CREATE FUNCTION finance_trial_balance(b uuid,dt date) RETURNS jsonb LANGUAGE sql STABLE AS $$
    WITH totals AS (
        SELECT la.id ledger_account_id,la.role,la.class,la.account_id,a.name,
            coalesce(sum(l.book_minor) FILTER(WHERE l.side='debit'),0) debits,
            coalesce(sum(l.book_minor) FILTER(WHERE l.side='credit'),0) credits
        FROM finance_ledger_accounts la LEFT JOIN finance_accounts a ON (a.book_id,a.id)=(la.book_id,la.account_id)
        LEFT JOIN (SELECT p.* FROM finance_posting_lines p JOIN finance_current_entries r USING(book_id,entry_id,revision)
            WHERE p.book_id=b AND r.financial_date<=dt) l ON (l.book_id,l.ledger_account_id)=(la.book_id,la.id)
        WHERE la.book_id=b GROUP BY la.id,la.role,la.class,la.account_id,a.name
    )
    SELECT jsonb_build_object('as_of',dt,'currency',(SELECT currency FROM finance_books WHERE id=b),
        'debit_minor',coalesce(sum(debits),0)::text,'credit_minor',coalesce(sum(credits),0)::text,
        'accounts',coalesce(jsonb_agg(jsonb_build_object('ledger_account_id',ledger_account_id,'account_id',account_id,'name',name,
        'role',role,'class',class,'debit_minor',debits::text,'credit_minor',credits::text,'net_debit_minor',(debits-credits)::text)
        ORDER BY ledger_account_id),'[]'::jsonb)) FROM totals;
$$;
CREATE FUNCTION finance_ledger_detail(b uuid,args jsonb) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE result jsonb;
BEGIN
    IF (args->>'from')::date>(args->>'to')::date THEN RAISE EXCEPTION 'reversed date range'; END IF;
    SELECT jsonb_agg(to_jsonb(x) ORDER BY line_id) INTO result FROM (
        SELECT l.logical_id line_id,l.entry_id,l.revision,r.financial_date,r.recorded_at,r.recorded_by,r.kind,r.memo,
            l.ledger_account_id,l.side,l.currency,l.native_minor::text,l.book_minor::text,l.conversion_basis,
            l.category_id journal_category_id,m.current_id reporting_category_id,l.fact_source,l.tags
        FROM finance_posting_lines l JOIN finance_entry_revisions r USING(book_id,entry_id,revision)
        JOIN finance_current_entries current USING(book_id,entry_id,revision)
        LEFT JOIN finance_category_reporting m ON (m.book_id,m.original_id)=(l.book_id,l.category_id)
        WHERE l.book_id=b AND r.financial_date BETWEEN (args->>'from')::date AND (args->>'to')::date
        AND (args->>'ledger_account_id' IS NULL OR l.ledger_account_id=(args->>'ledger_account_id')::uuid)
        AND (args->>'tag' IS NULL OR args->>'tag'=ANY(l.tags))
        AND (args->>'category_id' IS NULL OR m.current_id=(args->>'category_id')::uuid)
        AND (args->>'after_id' IS NULL OR l.logical_id>(args->>'after_id')::uuid)
        ORDER BY l.logical_id LIMIT 100
    ) x;
    RETURN jsonb_build_object('lines',coalesce(result,'[]'::jsonb));
END;
$$;
REVOKE ALL ON FUNCTION finance_trial_balance(uuid,date),finance_ledger_detail(uuid,jsonb) FROM PUBLIC;
