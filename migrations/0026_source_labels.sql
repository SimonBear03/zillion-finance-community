-- Stop before changing any Book if a document or unfinished transfer exists.
LOCK TABLE finance_uploads,finance_upload_chunks,finance_evidence IN ACCESS EXCLUSIVE MODE;
DO $$ BEGIN
    IF EXISTS (SELECT FROM finance_evidence) OR EXISTS (SELECT FROM finance_uploads)
        OR EXISTS (SELECT FROM finance_upload_chunks) THEN
        RAISE EXCEPTION 'Document inventory requires owner review before retiring attachments';
    END IF;
END $$;

DROP FUNCTION finance_evidence_transfer(uuid,text,jsonb);
DROP TABLE finance_upload_chunks,finance_uploads,finance_evidence;

CREATE OR REPLACE FUNCTION finance_domain(org text, actor text, op text, args jsonb) RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE
    b uuid := (args->>'book_id')::uuid;
    a uuid := (args->>'account_id')::uuid;
    e uuid := (args->>'entry_id')::uuid;
    item uuid := (args->>'item_id')::uuid;
    obj uuid;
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

CREATE OR REPLACE FUNCTION finance_book_action(org text, actor text, op text, args jsonb) RETURNS jsonb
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

CREATE TABLE finance_sources (
    book_id uuid NOT NULL REFERENCES finance_books, id uuid NOT NULL DEFAULT gen_random_uuid(),
    label text NOT NULL CHECK (label=btrim(label) AND length(label) BETWEEN 1 AND 160),
    revision bigint NOT NULL DEFAULT 1, PRIMARY KEY (book_id,id)
);
CREATE UNIQUE INDEX finance_source_labels ON finance_sources(book_id,lower(label));
CREATE TABLE finance_entry_sources (
    book_id uuid NOT NULL, source_id uuid NOT NULL, entry_id uuid NOT NULL,
    PRIMARY KEY(book_id,source_id,entry_id),
    FOREIGN KEY(book_id,source_id) REFERENCES finance_sources(book_id,id),
    FOREIGN KEY(book_id,entry_id) REFERENCES finance_entries(book_id,id)
);
CREATE TABLE finance_statement_sources (
    book_id uuid NOT NULL, source_id uuid NOT NULL, row_id uuid NOT NULL,
    PRIMARY KEY(book_id,source_id,row_id),
    FOREIGN KEY(book_id,source_id) REFERENCES finance_sources(book_id,id),
    FOREIGN KEY(book_id,row_id) REFERENCES finance_statement_rows(book_id,id)
);
CREATE VIEW finance_source_entries AS
    SELECT book_id,source_id,entry_id FROM finance_entry_sources
    UNION
    SELECT s.book_id,s.source_id,r.entry_id FROM finance_statement_sources s
    JOIN finance_statement_rows r ON (r.book_id,r.id)=(s.book_id,s.row_id)
    WHERE r.entry_id IS NOT NULL;

CREATE FUNCTION finance_resolve_source(b uuid, title text) RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE sid uuid;
BEGIN
    SELECT id INTO sid FROM finance_sources WHERE book_id=b AND lower(label)=lower(btrim(title));
    IF sid IS NULL THEN
        INSERT INTO finance_sources(book_id,label) VALUES(b,btrim(title)) RETURNING id INTO sid;
    END IF;
    RETURN sid;
END $$;

ALTER FUNCTION finance_apply(text,text,text,jsonb) RENAME TO finance_before_sources;
CREATE FUNCTION finance_apply(org text,actor text,op text,args jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    b uuid:=(args->>'book_id')::uuid;
    sid uuid:=(args->>'source_id')::uuid;
    eid uuid:=(args->>'entry_id')::uuid;
    payload jsonb;
BEGIN
    IF b IS NOT NULL AND NOT EXISTS(SELECT FROM finance_books WHERE id=b AND owner_id=actor AND organization_id=org)
        THEN RAISE NO_DATA_FOUND; END IF;
    CASE
    WHEN op='sources.list' THEN
        SELECT jsonb_agg(to_jsonb(s) ORDER BY source_id) INTO payload FROM
            (SELECT id source_id,label,revision FROM finance_sources WHERE book_id=b
             AND (args->>'after_id' IS NULL OR id>(args->>'after_id')::uuid)
             AND strpos(lower(label),lower(coalesce(args->>'query','')))>0 ORDER BY id LIMIT 100) s;
        RETURN jsonb_build_object('sources',coalesce(payload,'[]'));
    WHEN op='sources.rename' THEN
        IF EXISTS(SELECT FROM finance_sources WHERE book_id=b AND id=sid AND lower(label)='manual entry') THEN
            RAISE EXCEPTION 'Manual entry is the default source';
        END IF;
        UPDATE finance_sources SET label=btrim(args->>'label'),revision=revision+1
        WHERE book_id=b AND id=sid AND revision=(args->>'expected_revision')::bigint
        RETURNING jsonb_build_object('source_id',id,'label',label,'revision',revision) INTO payload;
        IF NOT FOUND THEN RAISE EXCEPTION 'source revision conflict' USING ERRCODE='40001'; END IF;
        RETURN payload;
    WHEN op='sources.entries' THEN
        IF NOT EXISTS(SELECT FROM finance_sources WHERE book_id=b AND id=sid) THEN RAISE NO_DATA_FOUND; END IF;
        SELECT jsonb_agg(to_jsonb(r) ORDER BY entry_id) INTO payload FROM
            (SELECT e.* FROM finance_source_entries s JOIN finance_current_entries e USING(book_id,entry_id)
             WHERE s.book_id=b AND s.source_id=sid AND (args->>'after_id' IS NULL OR s.entry_id>(args->>'after_id')::uuid)
             ORDER BY s.entry_id LIMIT 100) r;
        RETURN jsonb_build_object('entries',coalesce(payload,'[]'));
    WHEN op IN ('entries.record','entries.record_sourced','entries.record_split','sources.link') THEN
        IF op<>'sources.link' THEN
            payload:=finance_before_sources(org,actor,CASE WHEN op='entries.record_sourced' THEN 'entries.record' ELSE op END,args-'source_label');
            eid:=(payload->>'entry_id')::uuid;
        ELSE
            IF NOT EXISTS(SELECT FROM finance_entries WHERE book_id=b AND id=eid) THEN RAISE NO_DATA_FOUND; END IF;
            payload:=jsonb_build_object('entry_id',eid);
        END IF;
        sid:=finance_resolve_source(b,coalesce(args->>'source_label','Manual entry'));
        INSERT INTO finance_entry_sources VALUES(b,sid,eid) ON CONFLICT DO NOTHING;
        RETURN payload||jsonb_build_object('source_id',sid);
    WHEN op='statements.preview' THEN
        sid:=finance_resolve_source(b,args->>'source_label');
        payload:=finance_before_sources(org,actor,op,args-'source_label');
        INSERT INTO finance_statement_sources SELECT b,sid,(r->>'row_id')::uuid
            FROM jsonb_array_elements(payload->'rows') r ON CONFLICT DO NOTHING;
        RETURN payload||jsonb_build_object('source_id',sid);
    WHEN op='entries.journal' THEN
        payload:=finance_before_sources(org,actor,op,args);
        RETURN payload||jsonb_build_object('sources',coalesce((SELECT jsonb_agg(jsonb_build_object(
            'source_id',s.id,'label',s.label) ORDER BY s.label,s.id) FROM finance_source_entries l
            JOIN finance_sources s ON (s.book_id,s.id)=(l.book_id,l.source_id)
            WHERE l.book_id=b AND l.entry_id=eid),'[]'));
    WHEN op='guide.get' THEN
        payload:=finance_before_sources(org,actor,op,args);
        RETURN payload||jsonb_build_object('guide',(payload->>'guide')||' Send structured data only. Give each statement import one descriptive source_label, e.g. 2024-01 · UOB ONE Card ending 7890 · Monthly statement. Use a stable bank transaction reference per row within the account. Use entries.record_sourced to post with an explicit label. Ordinary entries default to Manual entry. Use sources.list, sources.entries, sources.link and sources.rename to trace and maintain sources. Keep original documents outside Finance.');
    ELSE RETURN finance_before_sources(org,actor,op,args);
    END CASE;
END $$;
REVOKE ALL ON FUNCTION finance_resolve_source(uuid,text),finance_apply(text,text,text,jsonb) FROM PUBLIC;
