ALTER FUNCTION finance_apply(text,text,text,jsonb) RENAME TO finance_domain;
CREATE FUNCTION finance_apply(org text, actor text, op text, args jsonb) RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE
    chosen finance_books%ROWTYPE;
    output jsonb;
    item jsonb;
    items jsonb:='[]';
    item_line uuid;
    selected uuid := (args->>'selected_id')::uuid;
    owned_count bigint;
    code text := args->>'currency';
    zone text := args->>'timezone';
BEGIN
    PERFORM set_config('finance.actor',actor,true);
    IF op='guide.get' THEN
        RETURN jsonb_build_object('guide','Open the authorized personal Book with books.open_default. Supply confirmed currency and timezone if prompted. Use ISO currency codes and exact integer minor units. Record the full payment and allocate personal spending, principal and reimbursements to separate lines. Use an existing category or ask for a new one. Track durable possessions when their warranty, cost per day, use or resale matters. Link their cost to the purchase line and identify the source of any estimate. Inspect balances and budgets as of a financial date. Recover uncertain writes with the original idempotency key.');
    END IF;
    IF args ? 'book_id' THEN
        PERFORM id FROM finance_books WHERE id=(args->>'book_id')::uuid AND organization_id=org AND owner_id=actor;
        IF NOT FOUND THEN RAISE NO_DATA_FOUND; END IF;
    END IF;
    IF op='entries.correct' AND NOT args ? 'splits' AND EXISTS(SELECT FROM finance_current_entries r
        JOIN finance_posting_lines l USING(book_id,entry_id,revision)
        WHERE r.book_id=(args->>'book_id')::uuid AND r.entry_id=(args->>'entry_id')::uuid AND l.line_no>2)
    THEN RAISE EXCEPTION 'resubmit the allocations when correcting a split entry'; END IF;
    IF op IN ('entries.record','entries.correct') THEN
        IF args ? 'tags' AND args ? 'splits' THEN RAISE EXCEPTION 'supply tags on the individual split lines'; END IF;
        PERFORM set_config('finance.tags',coalesce((args->'tags')::text,''),true);
        PERFORM set_config('finance.splits',coalesce((args->'splits')::text,''),true);
        PERFORM set_config('finance.book_minor',coalesce(args->>'book_amount_minor',''),true);
    END IF;
    CASE
    WHEN op IN ('evidence.prepare','evidence.put_part','evidence.finish','evidence.read_part') THEN
        RETURN finance_evidence_transfer((args->>'book_id')::uuid,op,args);
    WHEN op='evidence.get' AND EXISTS(SELECT FROM finance_evidence WHERE book_id=(args->>'book_id')::uuid AND id=(args->>'evidence_id')::uuid AND NOT deleted AND length(contents)>45000) THEN
        RETURN (SELECT jsonb_build_object('evidence_id',id,'entry_id',entry_id,'name',name,'media_type',media_type,
            'revision',revision,'byte_size',length(contents),'part_bytes',30000,'sha256',encode(sha256(contents),'hex'))
            FROM finance_evidence WHERE book_id=(args->>'book_id')::uuid AND id=(args->>'evidence_id')::uuid AND NOT deleted);
    WHEN op='books.list' THEN
        RETURN jsonb_build_object('books',coalesce((SELECT jsonb_agg(to_jsonb(x) ORDER BY id) FROM
            (SELECT b.id,b.name,b.currency,b.timezone,b.is_default,c.minor_digits FROM finance_books b
            JOIN finance_currencies c ON c.code=b.currency WHERE b.owner_id=actor AND b.organization_id=org
            AND (selected IS NULL OR b.id=selected) AND (args->>'after_id' IS NULL OR b.id>(args->>'after_id')::uuid)
            ORDER BY b.id LIMIT 100) x),'[]'::jsonb));
    WHEN op='accounts.list' THEN
        RETURN jsonb_build_object('accounts',coalesce((SELECT jsonb_agg(to_jsonb(x) ORDER BY id) FROM
            (SELECT a.id,a.name,a.kind,a.currency,c.minor_digits FROM finance_accounts a JOIN finance_currencies c ON c.code=a.currency
            WHERE a.book_id=(args->>'book_id')::uuid AND (args->>'after_id' IS NULL OR a.id>(args->>'after_id')::uuid)
            ORDER BY a.id LIMIT 100) x),'[]'::jsonb));
    WHEN op='positions.split' THEN RETURN finance_position_split((args->>'book_id')::uuid,args);
    WHEN starts_with(op,'positions.') THEN
        IF op='positions.trade' AND EXISTS(SELECT FROM finance_stock_splits WHERE book_id=(args->>'book_id')::uuid AND position_id=(args->>'position_id')::uuid AND effective>(args->>'date')::date)
        THEN RAISE EXCEPTION 'trade predates an existing stock split'; END IF;
        output:=finance_position_action(org,actor,op,args);
        IF op='positions.inspect' THEN
            output:=output||jsonb_build_object('splits',coalesce((SELECT jsonb_agg(to_jsonb(s) ORDER BY effective,id)
                FROM finance_stock_splits s WHERE s.book_id=(args->>'book_id')::uuid AND s.position_id=(args->>'position_id')::uuid AND s.effective<=(args->>'date')::date),'[]'::jsonb));
        END IF;
        RETURN output;
    WHEN op='investments.value' THEN RETURN finance_investment_value((args->>'book_id')::uuid,args);
    WHEN op='reports.wealth' THEN RETURN finance_wealth((args->>'book_id')::uuid,(args->>'date')::date);
    WHEN starts_with(op,'loans.') THEN RETURN finance_loan_action((args->>'book_id')::uuid,op,args);
    WHEN starts_with(op,'budgets.') THEN RETURN finance_budget_action((args->>'book_id')::uuid,actor,op,args);
    WHEN op IN ('categories.merge_preview','categories.merge') THEN RETURN finance_category_merge((args->>'book_id')::uuid,actor,op,args);
    WHEN starts_with(op,'categories.') THEN RETURN finance_category_action((args->>'book_id')::uuid,op,args);
    WHEN op IN ('items.acquire','items.event','items.inspect','items.value') THEN
        RETURN finance_item_action((args->>'book_id')::uuid,op,args);
    WHEN op='reports.trial_balance' THEN RETURN finance_trial_balance((args->>'book_id')::uuid,(args->>'date')::date);
    WHEN op='reports.ledger' THEN RETURN finance_ledger_detail((args->>'book_id')::uuid,args);
    WHEN op='reports.cashflow' THEN RETURN finance_cashflow(args);
    WHEN op='plans.progress' THEN RETURN finance_plan_progress(args);
    WHEN op='entries.journal' THEN
        output:=finance_inspect_journal(args);
        IF output IS NULL THEN RAISE NO_DATA_FOUND; END IF;
        RETURN output;
    ELSE NULL;
    END CASE;
    IF op NOT IN ('books.open_default','books.create') THEN
        IF op='entries.correct' AND EXISTS(SELECT FROM finance_trades t WHERE t.book_id=(args->>'book_id')::uuid
            AND (args->>'entry_id')::uuid IN (t.principal_entry,t.gain_entry))
        THEN RAISE EXCEPTION 'trade-linked entry' USING ERRCODE='40001'; END IF;
        output:=finance_domain(org,actor,op,args);
        IF op='entries.record' AND args ? 'owned_items' THEN
            IF args->>'kind'<>'expense' THEN RAISE EXCEPTION 'owned items require a purchase expense'; END IF;
            FOR item IN SELECT value FROM jsonb_array_elements(args->'owned_items') LOOP
                SELECT id INTO STRICT item_line FROM finance_line_identities WHERE book_id=(args->>'book_id')::uuid
                    AND entry_id=(output->>'entry_id')::uuid AND slot=coalesce(item->>'line_key','offset');
                items:=items||jsonb_build_array(finance_item_action((args->>'book_id')::uuid,'items.acquire',item||
                    jsonb_build_object('line_id',item_line,'entry_id',output->>'entry_id','acquisition_kind','purchase','date',args->>'date')));
            END LOOP;
            output:=output||jsonb_build_object('owned_items',items);
        END IF;
        IF op='plans.create' AND args->>'plan_kind'='budget' THEN
            INSERT INTO finance_budget_targets(book_id,id,category_id,currency,cadence,starts,ends)
            SELECT p.book_id,p.id,a.category_id,p.currency,'once',p.starts,p.ends FROM finance_plans p
            JOIN finance_category_aliases a ON a.book_id=p.book_id AND a.alias=lower(trim(p.category)) AND a.flow='expense'
            JOIN finance_categories c ON (c.book_id,c.id)=(a.book_id,a.category_id) AND NOT c.archived
            WHERE p.book_id=(args->>'book_id')::uuid AND p.id=(output->>'plan_id')::uuid;
            IF NOT FOUND THEN RAISE EXCEPTION 'active budget category required'; END IF;
            INSERT INTO finance_target_revisions VALUES((args->>'book_id')::uuid,(output->>'plan_id')::uuid,1,(args->>'from')::date,(args->>'amount_minor')::bigint);
        END IF;
        IF op='obligations.create' AND args ? 'category_id' THEN
            PERFORM c.id FROM finance_categories c JOIN finance_category_groups g ON (g.book_id,g.id)=(c.book_id,c.group_id)
            WHERE c.book_id=(args->>'book_id')::uuid AND c.id=(args->>'category_id')::uuid AND NOT c.archived AND g.flow='expense';
            IF NOT FOUND THEN RAISE NO_DATA_FOUND; END IF;
            UPDATE finance_obligations SET category_id=(args->>'category_id')::uuid
            WHERE book_id=(args->>'book_id')::uuid AND id=(output->>'obligation_id')::uuid;
        END IF;
        PERFORM set_config('finance.tags','',true);
        PERFORM set_config('finance.splits','',true);
        PERFORM set_config('finance.book_minor','',true);
        RETURN output;
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended(jsonb_build_array('default-book',org,actor)::text,0));
    IF op='books.create' THEN
        RETURN finance_domain(org,actor,op,args);
    END IF;
    SELECT * INTO chosen FROM finance_books WHERE organization_id=org AND owner_id=actor AND is_default;
    IF FOUND THEN
        IF selected IS NOT NULL AND chosen.id<>selected THEN
            RAISE EXCEPTION 'default already selected' USING ERRCODE='40001';
        END IF;
    ELSE
        SELECT count(*) INTO owned_count FROM finance_books WHERE organization_id=org AND owner_id=actor;
        IF selected IS NOT NULL OR owned_count=1 THEN
            UPDATE finance_books SET is_default=true
            WHERE organization_id=org AND owner_id=actor AND (selected IS NULL OR id=selected)
            RETURNING * INTO STRICT chosen;
        ELSIF owned_count>1 THEN
            RAISE EXCEPTION 'select an existing Book with selected_id' USING ERRCODE='F1001';
        ELSE
            IF code IS NULL OR zone IS NULL THEN
                SELECT coalesce(code,p.currency),coalesce(zone,p.timezone) INTO code,zone
                FROM finance_book_preferences p WHERE p.organization_id=org AND p.owner_id=actor;
            END IF;
            IF code IS NULL OR zone IS NULL THEN
                RAISE EXCEPTION 'currency and timezone required' USING ERRCODE='F1002';
            END IF;
            IF NOT EXISTS(SELECT FROM pg_timezone_names WHERE name=zone) THEN
                RAISE EXCEPTION 'invalid timezone';
            END IF;
            INSERT INTO finance_books(organization_id,owner_id,name,currency,timezone,is_default)
            VALUES(org,actor,'Personal',code,zone,true) RETURNING * INTO chosen;
        END IF;
    END IF;
    RETURN jsonb_build_object('book_id',chosen.id,'name',chosen.name,'currency',chosen.currency,'timezone',chosen.timezone);
END;
$$;
REVOKE EXECUTE ON FUNCTION finance_apply(text,text,text,jsonb) FROM PUBLIC;
