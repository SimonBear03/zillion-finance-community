ALTER TABLE finance_rules DROP CONSTRAINT finance_rules_book_id_prefix_key,
    ALTER prefix DROP NOT NULL, ALTER category DROP NOT NULL,
    ADD legacy boolean NOT NULL DEFAULT true, ADD match_mode text NOT NULL DEFAULT 'prefix' CHECK(match_mode IN ('prefix','exact')),
    ADD merchant text, ADD account_id uuid, ADD currency finance_currency REFERENCES finance_currencies(code),
    ADD priority integer NOT NULL DEFAULT 0, ADD enabled boolean NOT NULL DEFAULT true, ADD revision bigint NOT NULL DEFAULT 1,
    ADD tags text[] NOT NULL DEFAULT '{}', ADD FOREIGN KEY(book_id,account_id) REFERENCES finance_accounts(book_id,id),
    ADD CHECK(prefix IS NOT NULL OR merchant IS NOT NULL), ADD CHECK(category IS NOT NULL OR cardinality(tags)>0);
CREATE UNIQUE INDEX finance_legacy_prefix ON finance_rules(book_id,prefix) WHERE legacy;
ALTER TABLE finance_statement_rows ADD merchant text, ADD suggestion jsonb, ADD rule_reviewable boolean NOT NULL DEFAULT false;
CREATE FUNCTION finance_classify(b uuid,a uuid,description0 text,merchant0 text,flow0 text) RETURNS jsonb LANGUAGE sql STABLE AS $$
    WITH candidates AS (
        SELECT r.*,dense_rank() OVER(ORDER BY priority DESC,length(coalesce(prefix,'')) DESC) precedence
        FROM finance_rules r JOIN finance_accounts w ON w.book_id=b AND w.id=a
        WHERE r.book_id=b AND r.enabled AND (r.account_id IS NULL OR r.account_id=a)
        AND (r.currency IS NULL OR r.currency=w.currency) AND (r.merchant IS NULL OR lower(r.merchant)=lower(merchant0))
        AND (r.prefix IS NULL OR CASE r.match_mode WHEN 'exact' THEN lower(description0)=lower(r.prefix)
            ELSE starts_with(lower(description0),lower(r.prefix)) END)
    ), ranked AS (
        SELECT c.*,bool_and(legacy) OVER() only_legacy,row_number() OVER(ORDER BY id) tie_order
        FROM candidates c WHERE precedence=1
    ), winners AS (
        SELECT r.*,c.name canonical FROM ranked r LEFT JOIN finance_category_aliases ca
            ON ca.book_id=b AND ca.flow=flow0 AND ca.alias=lower(trim(r.category))
        LEFT JOIN finance_categories c ON (c.book_id,c.id)=(ca.book_id,ca.category_id) AND NOT c.archived WHERE NOT only_legacy OR tie_order=1
    ), summary AS (
        SELECT count(DISTINCT canonical)>1 OR coalesce(bool_or(category IS NOT NULL AND canonical IS NULL),false) conflict,
            min(canonical) label,coalesce(jsonb_agg(jsonb_build_object('rule_id',id,'revision',revision) ORDER BY id),'[]') rules FROM winners
    )
    SELECT jsonb_build_object('conflict',conflict OR cardinality(labels)>16,'category',CASE WHEN NOT conflict AND cardinality(labels)<=16 THEN label END,
        'rules',rules,'tags',CASE WHEN cardinality(labels)<=16 THEN labels ELSE '{}'::text[] END) FROM summary
        CROSS JOIN LATERAL (SELECT finance_canonical_tags(b,ARRAY(SELECT unnest(tags) FROM winners)) labels) combined
$$;
CREATE FUNCTION finance_manage_rule(b uuid,actor text,op text,args jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE r finance_rules%ROWTYPE; prior jsonb; labels text[]; rule_id uuid:=(args->>'rule_id')::uuid; x text;
BEGIN
    IF op='rules.list' THEN RETURN jsonb_build_object('rules',coalesce((SELECT jsonb_agg(to_jsonb(v) ORDER BY id) FROM
        (SELECT * FROM finance_rules WHERE book_id=b AND (args->>'after_id' IS NULL OR id>(args->>'after_id')::uuid) ORDER BY id LIMIT 100)v),'[]')); END IF;
    IF rule_id IS NOT NULL THEN
        SELECT * INTO STRICT r FROM finance_rules WHERE book_id=b AND id=rule_id; prior:=to_jsonb(r);
        IF op='rules.inspect' THEN RETURN prior; END IF;
        IF r.revision IS DISTINCT FROM (args->>'expected_revision')::bigint THEN RAISE EXCEPTION 'rule changed' USING ERRCODE='40001'; END IF;
    END IF;
    IF op IN ('rules.create','rules.define','rules.replace') THEN
        IF args ? 'category' AND NOT EXISTS(SELECT FROM finance_category_aliases a JOIN finance_categories c ON (c.book_id,c.id)=(a.book_id,a.category_id)
            WHERE a.book_id=b AND a.alias=lower(trim(args->>'category')) AND NOT c.archived) THEN RAISE EXCEPTION 'unknown active category'; END IF;
        labels:=finance_canonical_tags(b,ARRAY(SELECT jsonb_array_elements_text(args->'tags')));
        FOREACH x IN ARRAY labels LOOP PERFORM finance_register_tag(b,x); END LOOP;
        INSERT INTO finance_rules(book_id,id,legacy,prefix,category,match_mode,merchant,account_id,currency,priority,enabled,tags)
            VALUES(b,coalesce(rule_id,gen_random_uuid()),op='rules.create',args->>'prefix',args->>'category',coalesce(args->>'match_mode','prefix'),
                args->>'merchant',(args->>'account_id')::uuid,args->>'currency',coalesce((args->>'priority')::integer,0),coalesce((args->>'enabled')::boolean,true),labels)
            ON CONFLICT(book_id,id) DO UPDATE SET legacy=excluded.legacy,prefix=excluded.prefix,category=excluded.category,match_mode=excluded.match_mode,
                merchant=excluded.merchant,account_id=excluded.account_id,currency=excluded.currency,priority=excluded.priority,
                enabled=excluded.enabled,tags=excluded.tags,revision=finance_rules.revision+1 RETURNING * INTO r;
    ELSIF op='rules.delete' THEN DELETE FROM finance_rules WHERE book_id=b AND id=rule_id;
    ELSE UPDATE finance_rules SET enabled=(args->>'enabled')::boolean,revision=revision+1 WHERE book_id=b AND id=rule_id RETURNING * INTO STRICT r;
    END IF;
    INSERT INTO finance_organization_events(book_id,actor,object_id,operation,details) VALUES(b,actor,r.id,op,jsonb_build_object('before',prior,'after',CASE WHEN op<>'rules.delete' THEN to_jsonb(r) END));
    RETURN jsonb_build_object('rule_id',r.id,'revision',r.revision,'deleted',op='rules.delete');
END $$;
CREATE OR REPLACE FUNCTION finance_preview_document(b uuid,args jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    a uuid:=(args->>'account_id')::uuid; doc uuid:=finance_resolve_source(b,args->>'source_label');
    line jsonb; r finance_statement_rows%ROWTYPE; rows jsonb:='[]'; candidates jsonb; decision jsonb;
BEGIN
    FOR line IN SELECT value FROM jsonb_array_elements(args->'rows') LOOP
        SELECT * INTO r FROM finance_statement_rows WHERE book_id=b AND account_id=a AND source_ref=line->>'source_ref'
            AND (document_id=doc OR document_id IS NULL) ORDER BY document_id NULLS LAST LIMIT 1;
        IF FOUND THEN
            IF r.merchant IS DISTINCT FROM line->>'merchant' AND line ? 'merchant' THEN RAISE EXCEPTION 'source merchant changed'; END IF;
            IF (r.financial_date,r.signed_minor,r.description) IS DISTINCT FROM ((line->>'date')::date,(line->>'amount_minor')::bigint,line->>'memo')
                THEN RAISE EXCEPTION 'source row changed' USING ERRCODE='40001'; END IF;
            IF r.document_id IS NULL THEN UPDATE finance_statement_rows SET document_id=doc WHERE book_id=b AND id=r.id; END IF;
        ELSE
            decision:=finance_classify(b,a,line->>'memo',line->>'merchant',CASE WHEN (line->>'amount_minor')::bigint>0 THEN 'income' ELSE 'expense' END);
            INSERT INTO finance_statement_rows(book_id,account_id,source_ref,financial_date,signed_minor,description,category,document_id,merchant,suggestion)
            VALUES(b,a,line->>'source_ref',(line->>'date')::date,(line->>'amount_minor')::bigint,line->>'memo',
                decision->>'category',doc,line->>'merchant',decision) RETURNING * INTO r;
        END IF;
        INSERT INTO finance_statement_sources VALUES(b,doc,r.id) ON CONFLICT DO NOTHING;
        SELECT coalesce(jsonb_agg(x.entry_id ORDER BY x.entry_id),'[]') INTO candidates FROM
            (SELECT DISTINCT entry_id FROM finance_postings WHERE book_id=b AND account_id=a AND financial_date=r.financial_date
             AND signed_minor=r.signed_minor ORDER BY entry_id LIMIT 10) x;
        rows:=rows||jsonb_build_object('row_id',r.id,'category',r.category,'suggestion',r.suggestion,'committed_entry_id',r.entry_id,'candidate_entries',candidates);
    END LOOP;
    RETURN jsonb_build_object('rows',rows,'source_id',doc);
END $$;

-- Single and batch posting both enter this domain handler after match review.
ALTER FUNCTION finance_domain(text,text,text,jsonb) RENAME TO finance_pre_classification_domain;
CREATE FUNCTION finance_domain(org text,actor text,op text,args jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE s finance_statement_rows%ROWTYPE; result jsonb; old_tags text:=current_setting('finance.tags',true);
BEGIN
    IF op='statements.commit' AND NOT args ? 'entry_id' THEN
        SELECT * INTO STRICT s FROM finance_statement_rows WHERE book_id=(args->>'book_id')::uuid AND id=(args->>'row_id')::uuid;
        IF s.entry_id IS NULL THEN
            IF coalesce((s.suggestion->>'conflict')::boolean,false) AND NOT args ? 'category' THEN RAISE EXCEPTION 'review conflicting classification'; END IF;
            PERFORM set_config('finance.tags',coalesce((s.suggestion->'tags')::text,''),true);
        END IF;
    END IF;
    result:=finance_pre_classification_domain(org,actor,op,args);
    IF s.id IS NOT NULL AND s.entry_id IS NULL THEN
        UPDATE finance_statement_rows SET rule_reviewable=NOT args ? 'category' WHERE book_id=s.book_id AND id=s.id;
    END IF;
    PERFORM set_config('finance.tags',coalesce(old_tags,''),true);
    RETURN result;
END $$;
CREATE FUNCTION finance_clear_rule_review() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF OLD.entry_id IS NOT NULL AND OLD.entry_id IS DISTINCT FROM NEW.entry_id THEN NEW.rule_reviewable:=false; END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER finance_rematched_classification BEFORE UPDATE OF entry_id ON finance_statement_rows
    FOR EACH ROW EXECUTE FUNCTION finance_clear_rule_review();
REVOKE ALL ON FUNCTION finance_clear_rule_review() FROM PUBLIC;
