ALTER FUNCTION finance_apply(text,text,text,jsonb) RENAME TO finance_prior_apply;
CREATE FUNCTION finance_apply(org text,actor text,op text,args jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    b uuid:=(args->>'book_id')::uuid;
    dt date:=(args->>'date')::date;
    result jsonb; rule jsonb; lines jsonb;
BEGIN
    IF b IS NOT NULL AND NOT EXISTS(SELECT FROM finance_books WHERE id=b AND owner_id=actor AND organization_id=org) THEN RAISE NO_DATA_FOUND; END IF;
    CASE
    WHEN op='guide.get' THEN
        result:=finance_prior_apply(org,actor,op,args);
        RETURN result||jsonb_build_object('guide',(result->>'guide')||' Use reports.spending for month-to-date, year-to-date or custom periods; pass the same dates and category to reports.spending_detail. For shared expenses preview then post the same participants using entries.preview_split and entries.record_split. Give equal participants weight 1, percentages in basis points totaling 10000, or fixed_minor plus weighted shares of the remainder. List the payer first for rounding ties. Use reimbursements.open to distinguish open claims from unallocated credit. Use allocate_payment for money already posted. Compare possessions using items.compare. Inspect budgets.inspect, reports.upcoming, reports.wealth and reports.portfolio for budgets, scheduled payments, net worth and investment results.');
    WHEN op IN ('reports.spending','reports.spending_detail') THEN RETURN finance_spending_report(b,args,op='reports.spending_detail');
    WHEN op='items.compare' THEN RETURN finance_compare_items(b,args);
    WHEN op='reports.wealth' THEN RETURN finance_wealth_breakdown(b,dt);
    WHEN op='reports.portfolio' THEN RETURN finance_portfolio_report(b,dt)||finance_portfolio_funding(b,dt,args->'brokerage_cash_account_ids');
    WHEN op='reports.upcoming' THEN
        RETURN finance_prior_apply(org,actor,'reports.forecast',args)||finance_prior_apply(org,actor,'obligations.list',args);
    WHEN op LIKE 'reimbursements.%' THEN RETURN finance_reimbursement_action(org,actor,op,args);
    WHEN op IN ('entries.preview_split','entries.record_split') THEN
        rule:=finance_calculate_split(b,args);
        IF op='entries.preview_split' THEN RETURN rule; END IF;
        SELECT jsonb_agg(v-'rounding_minor' ORDER BY n) INTO lines FROM jsonb_array_elements(rule->'shares') WITH ORDINALITY e(v,n);
        result:=finance_book_action(org,actor,'entries.record',(args-ARRAY['participants','source'])||jsonb_build_object('kind','expense','splits',lines));
        INSERT INTO finance_split_rules VALUES(b,(result->>'entry_id')::uuid,(result->>'revision')::bigint,rule);
        RETURN result||jsonb_build_object('split_rule',rule);
    WHEN op='entries.correct' AND EXISTS(SELECT FROM finance_claim_allocations a WHERE a.book_id=b AND (args->>'entry_id')::uuid IN (a.claim_id,a.payment_id))
        THEN RAISE EXCEPTION 'entry is linked to a reimbursement settlement' USING ERRCODE='40001';
    WHEN op='entries.journal' THEN
        result:=finance_prior_apply(org,actor,op,args);
        RETURN result||jsonb_build_object('split_rules',coalesce((SELECT jsonb_agg(jsonb_build_object('revision',revision,'rule',rule_row.rule) ORDER BY revision)
            FROM finance_split_rules rule_row WHERE book_id=b AND entry_id=(args->>'entry_id')::uuid),'[]'));
    ELSE RETURN finance_prior_apply(org,actor,op,args);
    END CASE;
END;
$$;
REVOKE ALL ON FUNCTION finance_apply(text,text,text,jsonb) FROM PUBLIC;
