CREATE TABLE finance_budget_funding (
    book_id uuid NOT NULL,account_id uuid NOT NULL,enabled boolean NOT NULL,effective date NOT NULL,sequence bigint GENERATED ALWAYS AS IDENTITY,
    PRIMARY KEY(book_id,account_id,effective,sequence),FOREIGN KEY(book_id,account_id) REFERENCES finance_accounts(book_id,id)
);
CREATE TABLE finance_budget_targets (
    book_id uuid NOT NULL REFERENCES finance_books,id uuid NOT NULL DEFAULT gen_random_uuid(), category_id uuid,group_id uuid,
    currency finance_currency NOT NULL REFERENCES finance_currencies(code),cadence text NOT NULL CHECK(cadence IN ('month','year','once')),
    starts date NOT NULL,ends date,PRIMARY KEY(book_id,id),CHECK(num_nonnulls(category_id,group_id)=1),
    CHECK(ends IS NULL OR ends>=starts),CHECK(cadence<>'once' OR ends IS NOT NULL),
    FOREIGN KEY(book_id,category_id) REFERENCES finance_categories(book_id,id),
    FOREIGN KEY(book_id,group_id) REFERENCES finance_category_groups(book_id,id)
);
CREATE TABLE finance_target_revisions (
    book_id uuid NOT NULL,target_id uuid NOT NULL,revision bigint NOT NULL,effective date NOT NULL,amount_minor bigint NOT NULL CHECK(amount_minor>0),
    PRIMARY KEY(book_id,target_id,revision),FOREIGN KEY(book_id,target_id) REFERENCES finance_budget_targets(book_id,id)
);
INSERT INTO finance_budget_targets(book_id,id,category_id,currency,cadence,starts,ends)
SELECT p.book_id,p.id,a.category_id,p.currency,'once',p.starts,p.ends FROM finance_plans p
JOIN finance_category_aliases a ON (a.book_id,a.flow,a.alias)=(p.book_id,'expense',lower(trim(p.category))) WHERE p.kind='budget';
INSERT INTO finance_target_revisions SELECT p.book_id,p.id,1,p.starts,p.target_minor FROM finance_plans p
JOIN finance_budget_targets t USING(book_id,id);

CREATE TABLE finance_budget_envelopes (
    book_id uuid NOT NULL,id uuid NOT NULL DEFAULT gen_random_uuid(),category_id uuid,group_id uuid,
    opened date NOT NULL,PRIMARY KEY(book_id,id),UNIQUE(book_id,category_id),UNIQUE(book_id,group_id),
    CHECK(num_nonnulls(category_id,group_id)=1),
    FOREIGN KEY(book_id,category_id) REFERENCES finance_categories(book_id,id),
    FOREIGN KEY(book_id,group_id) REFERENCES finance_category_groups(book_id,id)
);
CREATE TABLE finance_budget_allocations (
    book_id uuid NOT NULL,id uuid NOT NULL DEFAULT gen_random_uuid(),effective date NOT NULL,actor text NOT NULL,
    from_envelope uuid,to_envelope uuid,amount_minor bigint NOT NULL CHECK(amount_minor>0),
    PRIMARY KEY(book_id,id),CHECK(from_envelope IS DISTINCT FROM to_envelope),
    FOREIGN KEY(book_id,from_envelope) REFERENCES finance_budget_envelopes(book_id,id),
    FOREIGN KEY(book_id,to_envelope) REFERENCES finance_budget_envelopes(book_id,id)
);
CREATE INDEX finance_allocations_by_date ON finance_budget_allocations(book_id,effective);
ALTER TABLE finance_obligations ADD COLUMN category_id uuid;
ALTER TABLE finance_obligations ADD FOREIGN KEY(book_id,category_id) REFERENCES finance_categories(book_id,id);

CREATE FUNCTION finance_envelope_balances(b uuid,dt date)
RETURNS TABLE(envelope_id uuid,category_id uuid,group_id uuid,balance_minor numeric) LANGUAGE sql STABLE AS $$
    SELECT e.id,e.category_id,e.group_id,
        coalesce((SELECT sum(CASE WHEN a.to_envelope=e.id THEN a.amount_minor ELSE -a.amount_minor END)
        FROM finance_budget_allocations a WHERE a.book_id=b AND a.effective<=dt AND e.id IN (a.from_envelope,a.to_envelope)),0)
        -coalesce((SELECT sum(CASE WHEN s.kind='refund' THEN -s.book_minor ELSE s.book_minor END)
        FROM finance_current_activity s JOIN finance_categories c ON (c.book_id,c.id)=(s.book_id,s.category_id)
        WHERE s.book_id=b AND s.role='spending' AND s.financial_date BETWEEN e.opened AND dt
        AND (s.category_id=e.category_id OR c.group_id=e.group_id)),0)
    FROM finance_budget_envelopes e WHERE e.book_id=b AND e.opened<=dt;
$$;
CREATE FUNCTION finance_budget_funds(b uuid,dt date) RETURNS numeric LANGUAGE sql STABLE AS $$
    WITH pool AS (
        SELECT a.currency,sum(coalesce((SELECT sum(p.signed_minor) FROM finance_postings p WHERE p.book_id=b AND p.account_id=a.id AND p.financial_date<=dt),0)) amount
        FROM (SELECT DISTINCT ON(account_id) * FROM finance_budget_funding WHERE book_id=b AND effective<=dt ORDER BY account_id,effective DESC,sequence DESC) f JOIN finance_accounts a ON (a.book_id,a.id)=(f.book_id,f.account_id)
        WHERE f.book_id=b AND f.enabled GROUP BY a.currency
    ), valued AS (
        SELECT amount,CASE WHEN p.currency=bk.currency THEN 1 ELSE (SELECT reporting_minor_per_source_minor FROM finance_rates r
            WHERE r.book_id=b AND r.currency=p.currency AND r.observed_on<=dt ORDER BY r.observed_on DESC LIMIT 1) END rate
        FROM pool p JOIN finance_books bk ON bk.id=b
    )
    SELECT CASE WHEN count(*) FILTER (WHERE amount<>0 AND rate IS NULL)=0 THEN coalesce(sum(round(amount*rate)),0) END FROM valued;
$$;
CREATE FUNCTION finance_budget_action(b uuid,actor text,op text,args jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    cid uuid:=(args->>'category_id')::uuid;
    gid uuid:=(args->>'group_id')::uuid;
    resolved_group uuid;
    eid uuid;
    src uuid:=(args->>'from_envelope_id')::uuid;
    dest uuid:=(args->>'to_envelope_id')::uuid;
    amt bigint:=(args->>'amount_minor')::bigint;
    dt date:=(args->>'date')::date;
    today date;
    currency_code text;
    rev bigint;
    available numeric;
    pool numeric;
    result jsonb;
    target finance_budget_targets%ROWTYPE;
BEGIN
    SELECT currency,(now() AT TIME ZONE timezone)::date INTO STRICT currency_code,today FROM finance_books WHERE id=b;
    dt:=coalesce(dt,today);
    IF op<>'budgets.inspect' THEN PERFORM pg_advisory_xact_lock(hashtextextended(b::text,1)); END IF;
    IF op IN ('budgets.target','budgets.envelope') THEN
        IF num_nonnulls(cid,gid)<>1 THEN RAISE EXCEPTION 'one category or group required'; END IF;
        IF cid IS NOT NULL THEN
            SELECT c.group_id INTO STRICT resolved_group FROM finance_categories c JOIN finance_category_groups g
            ON (g.book_id,g.id)=(c.book_id,c.group_id) WHERE c.book_id=b AND c.id=cid AND NOT c.archived AND g.flow='expense';
        ELSE
            SELECT id INTO STRICT resolved_group FROM finance_category_groups WHERE book_id=b AND id=gid AND flow='expense';
        END IF;
    END IF;
    CASE op
    WHEN 'budgets.funding' THEN
        PERFORM id FROM finance_accounts WHERE book_id=b AND id=(args->>'account_id')::uuid AND kind IN ('bank','cash','credit','liability');
        IF NOT FOUND THEN RAISE NO_DATA_FOUND; END IF;
        INSERT INTO finance_budget_funding(book_id,account_id,enabled,effective)
        VALUES(b,(args->>'account_id')::uuid,(args->>'enabled')::boolean,dt);
        RETURN jsonb_build_object('account_id',args->>'account_id','enabled',args->'enabled');
    WHEN 'budgets.target' THEN
        INSERT INTO finance_budget_targets(book_id,category_id,group_id,currency,cadence,starts,ends)
        VALUES(b,cid,gid,currency_code,args->>'cadence',(args->>'from')::date,(args->>'to')::date) RETURNING * INTO target;
        INSERT INTO finance_target_revisions VALUES(b,target.id,1,target.starts,amt);
        RETURN jsonb_build_object('target_id',target.id,'revision',1);
    WHEN 'budgets.revise' THEN
        SELECT * INTO STRICT target FROM finance_budget_targets WHERE book_id=b AND id=(args->>'target_id')::uuid;
        SELECT max(revision) INTO rev FROM finance_target_revisions WHERE book_id=b AND target_id=target.id;
        IF rev<>(args->>'expected_revision')::bigint THEN RAISE EXCEPTION 'target changed' USING ERRCODE='40001'; END IF;
        IF NOT args ? 'date' AND target.cadence<>'once' THEN
            dt:=(date_trunc(target.cadence,today)+CASE target.cadence WHEN 'month' THEN interval '1 month' ELSE interval '1 year' END)::date;
        END IF;
        IF dt<target.starts OR dt>target.ends THEN RAISE EXCEPTION 'date outside target'; END IF;
        INSERT INTO finance_target_revisions VALUES(b,target.id,rev+1,dt,amt);
        RETURN jsonb_build_object('target_id',target.id,'revision',rev+1,'effective',dt);
    WHEN 'budgets.envelope' THEN
        IF EXISTS(SELECT FROM finance_budget_envelopes e LEFT JOIN finance_categories c ON (c.book_id,c.id)=(e.book_id,e.category_id)
            WHERE e.book_id=b AND (e.group_id=resolved_group OR (gid IS NOT NULL AND c.group_id=gid)))
        THEN RAISE EXCEPTION 'overlapping funded envelope'; END IF;
        INSERT INTO finance_budget_envelopes(book_id,category_id,group_id,opened) VALUES(b,cid,gid,dt) RETURNING id INTO eid;
        RETURN jsonb_build_object('envelope_id',eid);
    WHEN 'budgets.allocate' THEN
        IF dt<>today OR src IS NOT DISTINCT FROM dest OR amt<=0 THEN RAISE EXCEPTION 'invalid allocation'; END IF;
        IF dest IS NOT NULL AND NOT EXISTS(SELECT FROM finance_budget_envelopes WHERE book_id=b AND id=dest AND opened<=dt)
        THEN RAISE NO_DATA_FOUND; END IF;
        IF src IS NULL THEN
            SELECT finance_budget_funds(b,dt)-coalesce(sum(balance_minor),0) INTO available FROM finance_envelope_balances(b,dt);
        ELSE
            SELECT balance_minor INTO STRICT available FROM finance_envelope_balances(b,dt) WHERE envelope_id=src;
        END IF;
        IF available IS NULL OR available<amt THEN RAISE EXCEPTION 'insufficient valued funds'; END IF;
        INSERT INTO finance_budget_allocations(book_id,effective,actor,from_envelope,to_envelope,amount_minor)
        VALUES(b,dt,actor,src,dest,amt) RETURNING id INTO eid;
        RETURN jsonb_build_object('allocation_id',eid,'date',dt,'amount_minor',amt);
    WHEN 'budgets.inspect' THEN
        pool:=finance_budget_funds(b,dt);
        SELECT jsonb_build_object('currency',currency_code,'as_of',dt,'pool_minor',pool::text,
            'unassigned_minor',(pool-coalesce(sum(balance_minor),0))::text,'envelopes',coalesce(jsonb_agg(to_jsonb(e) ORDER BY envelope_id),'[]'::jsonb))
        INTO result FROM finance_envelope_balances(b,dt) e;
        RETURN result||jsonb_build_object('targets',coalesce((SELECT jsonb_agg(to_jsonb(x)||jsonb_build_object(
            'remaining_minor',(x.amount_minor-x.spent_minor)::text,
            'after_commitments_minor',(x.amount_minor-x.spent_minor-x.committed_minor)::text) ORDER BY id) FROM (
            SELECT t.*,tr.revision,tr.amount_minor,
                coalesce((SELECT sum(CASE WHEN a.kind='refund' THEN -1 ELSE 1 END *
                    CASE WHEN t.currency=currency_code THEN a.book_minor ELSE a.native_minor END)
                FROM finance_current_activity a JOIN finance_categories c ON (c.book_id,c.id)=(a.book_id,a.category_id)
                WHERE a.book_id=b AND a.role='spending' AND (t.currency=currency_code OR t.currency=a.currency)
                AND (t.category_id=c.id OR t.group_id=c.group_id) AND a.financial_date BETWEEN
                greatest(t.starts,CASE WHEN t.cadence='once' THEN t.starts ELSE date_trunc(t.cadence,dt)::date END) AND dt),0) AS spent_minor,
                (SELECT CASE WHEN count(*) FILTER(WHERE v.converted IS NULL)>0 THEN NULL ELSE coalesce(sum(v.converted),0) END
                 FROM finance_obligations o JOIN finance_installments i ON (i.book_id,i.obligation_id)=(o.book_id,o.id)
                 JOIN finance_categories c ON (c.book_id,c.id)=(o.book_id,o.category_id)
                 LEFT JOIN finance_current_entries paid ON (paid.book_id,paid.entry_id)=(i.book_id,i.payment_id)
                 CROSS JOIN LATERAL (SELECT CASE WHEN t.currency=o.currency THEN o.amount_minor
                    WHEN t.currency=currency_code THEN round(o.amount_minor*(SELECT reporting_minor_per_source_minor
                    FROM finance_rates WHERE book_id=b AND currency=o.currency AND observed_on<=dt ORDER BY observed_on DESC LIMIT 1)) END converted) v
                 WHERE o.book_id=b AND (t.category_id=c.id OR t.group_id=c.group_id) AND (paid.entry_id IS NULL OR paid.financial_date>dt)
                 AND i.due>=greatest(t.starts,CASE WHEN t.cadence='once' THEN t.starts ELSE date_trunc(t.cadence,dt)::date END)
                 AND i.due<=least(t.ends,CASE WHEN t.cadence='once' THEN t.ends ELSE
                    (date_trunc(t.cadence,dt)+CASE t.cadence WHEN 'month' THEN interval '1 month' ELSE interval '1 year' END-interval '1 day')::date END)
                ) AS committed_minor
            FROM finance_budget_targets t JOIN LATERAL (SELECT * FROM finance_target_revisions r WHERE r.book_id=b AND r.target_id=t.id
            AND r.effective<=dt ORDER BY r.effective DESC,r.revision DESC LIMIT 1) tr ON true WHERE t.book_id=b AND t.starts<=dt AND (t.ends IS NULL OR t.ends>=dt)
        ) x),'[]'::jsonb));
    ELSE RAISE EXCEPTION 'unknown budget operation';
    END CASE;
END;
$$;
REVOKE ALL ON FUNCTION finance_budget_action(uuid,text,text,jsonb),finance_budget_funds(uuid,date),finance_envelope_balances(uuid,date) FROM PUBLIC;
