ALTER FUNCTION finance_apply(text,text,text,jsonb) RENAME TO finance_ledger;
CREATE FUNCTION finance_apply(org text, actor text, op text, args jsonb) RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE
    b uuid := (args->>'book_id')::uuid;
    a uuid := (args->>'account_id')::uuid;
    e uuid := (args->>'entry_id')::uuid;
    item uuid := (args->>'item_id')::uuid;
    obj uuid := (args->>'evidence_id')::uuid;
    oid uuid := (args->>'obligation_id')::uuid;
    dt date := (args->>'date')::date;
    amt bigint := (args->>'amount_minor')::bigint;
    expected bigint := (args->>'expected_revision')::bigint;
    base finance_currency;
    c finance_currency;
    rowdata finance_statement_rows%ROWTYPE;
    entry finance_current_entries%ROWTYPE;
    obligation finance_obligations%ROWTYPE;
    rowarg jsonb;
    result jsonb;
    ledger numeric;
BEGIN
    IF b IS NOT NULL THEN SELECT currency INTO STRICT base FROM finance_books WHERE id=b AND organization_id=org AND owner_id=actor; END IF;
    IF (args->>'from')::date > (args->>'to')::date THEN RAISE EXCEPTION 'reversed date range'; END IF;
    CASE op
    WHEN 'obligations.create' THEN
        SELECT currency INTO STRICT c FROM finance_accounts WHERE book_id=b AND id=a;
        INSERT INTO finance_obligations(book_id,name,account_id,currency,amount_minor,first_due,frequency,occurrences)
        VALUES(b,args->>'name',a,c,amt,dt,args->>'frequency',(args->>'occurrences')::int) RETURNING * INTO obligation;
        INSERT INTO finance_installments(book_id,obligation_id,due)
        SELECT b,obligation.id,(dt + (CASE obligation.frequency WHEN 'yearly' THEN interval '1 year' ELSE interval '1 month' END)*n)::date
        FROM generate_series(0,obligation.occurrences-1) n;
        RETURN jsonb_build_object('obligation_id',obligation.id);
    WHEN 'obligations.settle' THEN
        SELECT * INTO STRICT obligation FROM finance_obligations WHERE book_id=b AND id=oid;
        PERFORM id FROM finance_entries WHERE book_id=b AND id=e FOR UPDATE;
        SELECT * INTO STRICT entry FROM finance_current_entries WHERE book_id=b AND entry_id=e;
        IF (entry.account_id,entry.amount_minor,entry.kind)<>(obligation.account_id,obligation.amount_minor,'expense') THEN RAISE EXCEPTION 'incompatible payment'; END IF;
        UPDATE finance_installments SET payment_id=e WHERE book_id=b AND obligation_id=oid AND due=dt AND payment_id IS NULL;
        IF NOT FOUND THEN RAISE EXCEPTION 'occurrence conflict' USING ERRCODE='40001'; END IF;
        RETURN jsonb_build_object('payment_id',e,'due',dt);
    WHEN 'reports.forecast' THEN
        WITH opening AS (SELECT account_id,sum(signed_minor) amount FROM finance_postings WHERE book_id=b AND financial_date<(args->>'from')::date GROUP BY account_id),
        changes AS (SELECT account_id,sum(signed_minor) amount FROM finance_postings WHERE book_id=b AND financial_date BETWEEN (args->>'from')::date AND (args->>'to')::date GROUP BY account_id),
        outstanding AS (SELECT o.account_id,sum(o.amount_minor) amount FROM finance_installments i JOIN finance_obligations o ON (o.book_id,o.id)=(i.book_id,i.obligation_id)
            WHERE i.book_id=b AND i.payment_id IS NULL AND i.due BETWEEN (args->>'from')::date AND (args->>'to')::date GROUP BY o.account_id)
        SELECT jsonb_agg(to_jsonb(x) ORDER BY account_id) INTO result FROM (
            SELECT a.id account_id,a.currency,coalesce(opening.amount,0)::text opening_minor,coalesce(changes.amount,0)::text posted_minor,
              coalesce(outstanding.amount,0)::text expected_outflow_minor,
              (coalesce(opening.amount,0)+coalesce(changes.amount,0)-coalesce(outstanding.amount,0))::text projected_minor
            FROM finance_accounts a LEFT JOIN opening ON opening.account_id=a.id LEFT JOIN changes ON changes.account_id=a.id
              LEFT JOIN outstanding ON outstanding.account_id=a.id WHERE a.book_id=b) x;
        RETURN jsonb_build_object('accounts',coalesce(result,'[]'));
    WHEN 'obligations.list' THEN
        SELECT jsonb_agg(to_jsonb(x) ORDER BY due,id) INTO result FROM (
          SELECT o.id,o.name,i.due,o.currency,o.amount_minor,i.payment_id,o.account_id
          FROM finance_obligations o JOIN finance_installments i ON (i.book_id,i.obligation_id)=(o.book_id,o.id)
          WHERE o.book_id=b AND i.due BETWEEN (args->>'from')::date AND (args->>'to')::date
          ORDER BY i.due,o.id LIMIT 500) x;
        RETURN jsonb_build_object('occurrences',coalesce(result,'[]'));
    WHEN 'plans.create' THEN
        INSERT INTO finance_plans(book_id,kind,name,account_id,category,currency,target_minor,starts,ends)
        VALUES(b,args->>'plan_kind',args->>'name',a,args->>'category',args->>'currency',amt,(args->>'from')::date,(args->>'to')::date)
        RETURNING id INTO obj;
        RETURN jsonb_build_object('plan_id',obj);
    WHEN 'plans.progress' THEN
        SELECT jsonb_agg(to_jsonb(x) ORDER BY id) INTO result FROM (
          SELECT p.*, CASE WHEN p.kind='budget' THEN (SELECT coalesce(sum(CASE WHEN r.kind='expense' THEN r.amount_minor ELSE -r.amount_minor END),0)
          FROM finance_current_entries r WHERE r.book_id=b AND r.currency=p.currency AND r.category=p.category AND r.kind IN ('expense','refund') AND r.financial_date BETWEEN p.starts AND least(p.ends,dt))
          ELSE (SELECT coalesce(sum(signed_minor),0) FROM finance_postings WHERE book_id=b AND account_id=p.account_id AND financial_date<=least(dt,p.ends)) END AS actual_minor
          FROM finance_plans p WHERE p.book_id=b AND p.starts<=dt ORDER BY p.id LIMIT 100) x;
        RETURN jsonb_build_object('plans',coalesce(result,'[]'));
    WHEN 'items.register' THEN
        PERFORM entry_id FROM finance_current_entries WHERE book_id=b AND entry_id=e AND kind='expense';
        IF NOT FOUND THEN RAISE NO_DATA_FOUND; END IF;
        INSERT INTO finance_items(book_id,name,purchase_id,warranty_until) VALUES(b,args->>'name',e,(args->>'warranty_until')::date) RETURNING id INTO item;
        RETURN jsonb_build_object('item_id',item,'revision',1);
    WHEN 'items.dispose' THEN
        IF e IS NOT NULL AND NOT EXISTS(SELECT FROM finance_current_entries WHERE book_id=b AND entry_id=e AND kind='refund') THEN RAISE NO_DATA_FOUND; END IF;
        UPDATE finance_items SET disposed_on=dt,refund_id=e,revision=revision+1 WHERE book_id=b AND id=item AND revision=expected AND disposed_on IS NULL;
        IF NOT FOUND THEN RAISE EXCEPTION 'item conflict' USING ERRCODE='40001'; END IF;
        RETURN jsonb_build_object('item_id',item,'revision',expected+1);
    WHEN 'items.list' THEN
        SELECT jsonb_agg(to_jsonb(x) ORDER BY id) INTO result FROM (SELECT * FROM finance_items WHERE book_id=b ORDER BY id LIMIT 100) x;
        RETURN jsonb_build_object('items',coalesce(result,'[]'));
    WHEN 'evidence.attach' THEN
        INSERT INTO finance_evidence(book_id,entry_id,name,media_type,contents)
        VALUES(b,e,args->>'name',args->>'media_type',decode(args->>'base64','base64')) RETURNING id INTO obj;
        RETURN jsonb_build_object('evidence_id',obj,'revision',1);
    WHEN 'evidence.get' THEN
        SELECT jsonb_build_object('evidence_id',id,'entry_id',entry_id,'name',name,'media_type',media_type,'revision',revision,'base64',replace(encode(contents,'base64'),chr(10),'')) INTO STRICT result
        FROM finance_evidence WHERE book_id=b AND id=obj AND NOT deleted;
        RETURN result;
    WHEN 'evidence.list' THEN
        SELECT jsonb_agg(to_jsonb(x) ORDER BY id) INTO result FROM (SELECT id,name,media_type,revision,deleted FROM finance_evidence WHERE book_id=b AND entry_id=e ORDER BY id LIMIT 100) x;
        RETURN jsonb_build_object('evidence',coalesce(result,'[]'));
    WHEN 'evidence.delete','evidence.restore' THEN
        UPDATE finance_evidence SET deleted=(op='evidence.delete'),revision=revision+1 WHERE book_id=b AND id=obj AND revision=expected AND deleted=(op='evidence.restore');
        IF NOT FOUND THEN RAISE EXCEPTION 'evidence conflict' USING ERRCODE='40001'; END IF;
        RETURN jsonb_build_object('evidence_id',obj,'revision',expected+1);
    WHEN 'rates.record' THEN
        IF args->>'currency'=base THEN RAISE EXCEPTION 'reporting currency needs no rate'; END IF;
        INSERT INTO finance_rates VALUES(b,args->>'currency',dt,(args->>'rate')::numeric);
        RETURN jsonb_build_object('currency',args->>'currency','observed_on',dt);
    WHEN 'reports.wealth' THEN
        WITH balances AS (SELECT currency,sum(signed_minor) amount FROM finance_postings WHERE book_id=b AND financial_date<=dt GROUP BY currency),
        valued AS (SELECT p.*,r.observed_on,CASE WHEN p.currency=base THEN 1 ELSE r.reporting_minor_per_source_minor END rate FROM balances p
        LEFT JOIN LATERAL (SELECT * FROM finance_rates WHERE book_id=b AND currency=p.currency AND observed_on<=dt ORDER BY observed_on DESC LIMIT 1) r ON true)
        SELECT jsonb_build_object('as_of',dt,'currency',base,'total_minor',CASE WHEN count(*) FILTER(WHERE rate IS NULL)=0 THEN coalesce(sum(round(amount*rate)),0)::text END,
        'valuations',coalesce(jsonb_agg(to_jsonb(valued) ORDER BY currency),'[]')) INTO result FROM valued;
        RETURN result;
    WHEN 'reports.cashflow' THEN
        SELECT jsonb_agg(to_jsonb(x) ORDER BY currency,category,kind) INTO result FROM (
        SELECT currency,category,kind,sum(amount_minor)::text AS total_minor,count(*) AS entry_count FROM finance_current_entries
        WHERE book_id=b AND kind IN ('income','expense','refund') AND financial_date BETWEEN (args->>'from')::date AND (args->>'to')::date GROUP BY currency,category,kind) x;
        RETURN jsonb_build_object('groups',coalesce(result,'[]'));
    WHEN 'rules.create' THEN
        INSERT INTO finance_rules(book_id,prefix,category) VALUES(b,args->>'prefix',args->>'category') RETURNING id INTO obj;
        RETURN jsonb_build_object('rule_id',obj);
    WHEN 'statements.preview' THEN
        result:='[]'::jsonb;
        FOR rowarg IN SELECT value FROM jsonb_array_elements(args->'rows') LOOP
            INSERT INTO finance_statement_rows(book_id,account_id,source_ref,financial_date,signed_minor,description,category)
            VALUES(b,a,rowarg->>'source_ref',(rowarg->>'date')::date,(rowarg->>'amount_minor')::bigint,rowarg->>'memo',
            (SELECT category FROM finance_rules WHERE book_id=b AND starts_with(lower(rowarg->>'memo'),lower(prefix)) ORDER BY length(prefix) DESC,id LIMIT 1))
            ON CONFLICT(book_id,account_id,source_ref) DO NOTHING;
            SELECT * INTO STRICT rowdata FROM finance_statement_rows WHERE book_id=b AND account_id=a AND source_ref=rowarg->>'source_ref';
            IF (rowdata.financial_date,rowdata.signed_minor,rowdata.description)<>((rowarg->>'date')::date,(rowarg->>'amount_minor')::bigint,rowarg->>'memo') THEN RAISE EXCEPTION 'source conflict' USING ERRCODE='40001'; END IF;
            result:=result||jsonb_build_object('row_id',rowdata.id,'category',rowdata.category,'committed_entry_id',rowdata.entry_id,'candidate_entries',
              (SELECT coalesce(jsonb_agg(m.entry_id),'[]') FROM (SELECT p.entry_id FROM finance_postings p WHERE book_id=b AND account_id=a AND signed_minor=rowdata.signed_minor AND financial_date=rowdata.financial_date ORDER BY entry_id LIMIT 10) m));
        END LOOP;
        RETURN jsonb_build_object('rows',result);
    WHEN 'statements.commit' THEN
        SELECT * INTO STRICT rowdata FROM finance_statement_rows WHERE book_id=b AND id=(args->>'row_id')::uuid FOR UPDATE;
        IF rowdata.entry_id IS NOT NULL THEN
            IF e IS NOT NULL AND e<>rowdata.entry_id THEN RAISE EXCEPTION 'match conflict' USING ERRCODE='40001'; END IF;
            RETURN jsonb_build_object('entry_id',rowdata.entry_id);
        END IF;
        IF e IS NULL THEN
            result:=finance_ledger(org,actor,'entries.record',jsonb_build_object('book_id',b,'account_id',rowdata.account_id,'date',rowdata.financial_date,
            'kind',CASE WHEN rowdata.signed_minor>0 THEN 'income' ELSE 'expense' END,'amount_minor',abs(rowdata.signed_minor),'memo',rowdata.description,'category',coalesce(args->>'category',rowdata.category)));
            e:=(result->>'entry_id')::uuid;
        ELSE
            PERFORM id FROM finance_entries WHERE book_id=b AND id=e FOR UPDATE;
            IF NOT EXISTS(SELECT FROM finance_postings WHERE book_id=b AND entry_id=e AND account_id=rowdata.account_id AND financial_date=rowdata.financial_date AND signed_minor=rowdata.signed_minor) THEN RAISE EXCEPTION 'invalid match'; END IF;
        END IF;
        UPDATE finance_statement_rows SET entry_id=e WHERE book_id=b AND id=rowdata.id;
        RETURN jsonb_build_object('entry_id',e,'source_ref',rowdata.source_ref);
    WHEN 'reconciliations.record' THEN
        SELECT coalesce(sum(signed_minor),0) INTO ledger FROM finance_postings WHERE book_id=b AND account_id=a AND financial_date<=dt;
        INSERT INTO finance_reconciliations(book_id,account_id,closing_date,statement_minor,ledger_minor) VALUES(b,a,dt,amt,ledger) RETURNING id INTO obj;
        RETURN jsonb_build_object('reconciliation_id',obj,'ledger_minor',ledger::text,'difference_minor',(amt-ledger)::text);
    WHEN 'entries.correct' THEN
        PERFORM id FROM finance_entries WHERE book_id=b AND id=e FOR UPDATE;
        IF EXISTS(SELECT FROM finance_installments WHERE book_id=b AND payment_id=e) OR EXISTS(SELECT FROM finance_statement_rows WHERE book_id=b AND entry_id=e)
          OR EXISTS(SELECT FROM finance_items WHERE book_id=b AND (purchase_id=e OR refund_id=e)) THEN RAISE EXCEPTION 'linked entry conflict' USING ERRCODE='40001'; END IF;
        RETURN finance_ledger(org,actor,op,args);
    ELSE RETURN finance_ledger(org,actor,op,args);
    END CASE;
END;
$$;
