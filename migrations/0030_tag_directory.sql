CREATE TABLE finance_tags (
    book_id uuid NOT NULL REFERENCES finance_books,id uuid NOT NULL DEFAULT gen_random_uuid(),name text NOT NULL,
    revision bigint NOT NULL DEFAULT 1,merged_into uuid,PRIMARY KEY(book_id,id),
    FOREIGN KEY(book_id,merged_into) REFERENCES finance_tags(book_id,id)
);
CREATE UNIQUE INDEX finance_active_tag_name ON finance_tags(book_id,name) WHERE merged_into IS NULL;
CREATE TABLE finance_tag_aliases (
    book_id uuid NOT NULL,label text NOT NULL,tag_id uuid NOT NULL,PRIMARY KEY(book_id,label),
    FOREIGN KEY(book_id,tag_id) REFERENCES finance_tags(book_id,id)
);
INSERT INTO finance_tags(book_id,name) SELECT DISTINCT book_id,unnest(tags) FROM finance_posting_lines;
INSERT INTO finance_tag_aliases SELECT book_id,name,id FROM finance_tags;
CREATE FUNCTION finance_register_tag(b uuid,label0 text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE tid uuid;
BEGIN
    IF EXISTS(SELECT FROM finance_tag_aliases WHERE book_id=b AND label=label0) THEN RETURN; END IF;
    INSERT INTO finance_tags(book_id,name) VALUES(b,label0) RETURNING id INTO tid;
    INSERT INTO finance_tag_aliases VALUES(b,label0,tid);
END $$;
CREATE FUNCTION finance_register_line_tags() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public,pg_temp AS $$
DECLARE label0 text;
BEGIN
    FOREACH label0 IN ARRAY NEW.tags LOOP PERFORM finance_register_tag(NEW.book_id,label0); END LOOP;
    RETURN NEW;
END $$;
CREATE TRIGGER finance_register_tags AFTER INSERT OR UPDATE OF tags ON finance_posting_lines FOR EACH ROW EXECUTE FUNCTION finance_register_line_tags();
CREATE FUNCTION finance_canonical_tags(b uuid,labels text[]) RETURNS text[] LANGUAGE sql STABLE AS $$
    SELECT ARRAY(SELECT DISTINCT coalesce(t.name,x) FROM unnest(labels)x LEFT JOIN finance_tag_aliases a ON a.book_id=b AND a.label=x
        LEFT JOIN finance_tags t ON (t.book_id,t.id)=(a.book_id,a.tag_id) ORDER BY 1)
$$;
CREATE VIEW finance_current_tag_lines AS
    SELECT DISTINCT l.book_id,a.tag_id,l.entry_id,l.logical_id,l.revision,r.financial_date,r.memo
    FROM finance_posting_lines l JOIN finance_current_entries r USING(book_id,entry_id,revision)
    CROSS JOIN LATERAL unnest(l.tags)x JOIN finance_tag_aliases a ON a.book_id=l.book_id AND a.label=x;
CREATE FUNCTION finance_manage_tag(b uuid,actor text,op text,args jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE t finance_tags%ROWTYPE; dest finance_tags%ROWTYPE; impact jsonb; token text; lines jsonb;
BEGIN
    IF op='tags.list' THEN
        RETURN jsonb_build_object('tags',coalesce((SELECT jsonb_agg(to_jsonb(x) ORDER BY id) FROM
            (SELECT t0.*,count(DISTINCT l.entry_id) transactions,count(l.logical_id) lines FROM finance_tags t0
             LEFT JOIN finance_current_tag_lines l ON (l.book_id,l.tag_id)=(t0.book_id,t0.id)
             WHERE t0.book_id=b AND t0.merged_into IS NULL AND (args->>'after_id' IS NULL OR t0.id>(args->>'after_id')::uuid)
             GROUP BY t0.book_id,t0.id ORDER BY t0.id LIMIT 100)x),'[]'));
    END IF;
    SELECT * INTO STRICT t FROM finance_tags WHERE book_id=b AND id=(args->>'tag_id')::uuid;
    IF t.merged_into IS NOT NULL THEN
        IF op<>'tags.inspect' THEN RAISE EXCEPTION 'tag already merged' USING ERRCODE='40001'; END IF;
        SELECT active.* INTO STRICT t FROM finance_tag_aliases alias JOIN finance_tags active
            ON (active.book_id,active.id)=(alias.book_id,alias.tag_id) WHERE alias.book_id=b AND alias.label=t.name;
    END IF;
    IF args ? 'destination_id' THEN
        SELECT * INTO STRICT dest FROM finance_tags WHERE book_id=b AND id=(args->>'destination_id')::uuid AND merged_into IS NULL AND id<>t.id;
    END IF;
    SELECT jsonb_build_object('tag',t,'destination',CASE WHEN dest.id IS NOT NULL THEN to_jsonb(dest) END,
        'transactions',count(DISTINCT entry_id),'line_count',count(*)) INTO impact FROM finance_current_tag_lines WHERE book_id=b AND tag_id=t.id;
    token:=finance_review_token(jsonb_build_array(impact,(SELECT md5(string_agg(logical_id::text||':'||revision::text,',' ORDER BY logical_id))
        FROM finance_current_tag_lines WHERE book_id=b AND tag_id=t.id)));
    IF op='tags.inspect' THEN
        SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY logical_id),'[]') INTO lines FROM
            (SELECT * FROM finance_current_tag_lines WHERE book_id=b AND tag_id=t.id AND
            (args->>'after_id' IS NULL OR logical_id>(args->>'after_id')::uuid) ORDER BY logical_id LIMIT 100)x;
        RETURN impact||jsonb_build_object('lines',lines,'review_token',token);
    END IF;
    IF t.revision IS DISTINCT FROM (args->>'expected_revision')::bigint THEN RAISE EXCEPTION 'tag changed' USING ERRCODE='40001'; END IF;
    IF op='tags.merge' THEN
        IF dest.id IS NULL OR args->>'review_token' IS DISTINCT FROM token THEN RAISE EXCEPTION 'review expired' USING ERRCODE='40001'; END IF;
        UPDATE finance_tag_aliases SET tag_id=dest.id WHERE book_id=b AND tag_id=t.id;
        UPDATE finance_tags SET merged_into=dest.id,revision=revision+1 WHERE book_id=b AND id=t.id;
        UPDATE finance_tags SET revision=revision+1 WHERE book_id=b AND id=dest.id;
    ELSE
        IF length(trim(args->>'name')) NOT BETWEEN 1 AND 64 THEN RAISE EXCEPTION 'invalid tag'; END IF;
        IF EXISTS(SELECT FROM finance_tag_aliases WHERE book_id=b AND label=args->>'name' AND tag_id<>t.id) THEN RAISE EXCEPTION 'tag alias already used'; END IF;
        INSERT INTO finance_tag_aliases VALUES(b,args->>'name',t.id) ON CONFLICT DO NOTHING;
        UPDATE finance_tags SET name=args->>'name',revision=revision+1 WHERE book_id=b AND id=t.id;
    END IF;
    INSERT INTO finance_organization_events(book_id,actor,object_id,operation,details) VALUES(b,actor,t.id,op,impact||jsonb_build_object('name',args->>'name'));
    RETURN jsonb_build_object('tag_id',coalesce(dest.id,t.id),'revision',coalesce(dest.revision,t.revision)+1);
END $$;
CREATE OR REPLACE FUNCTION finance_ledger_detail(b uuid,args jsonb) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE result jsonb;
BEGIN
    IF (args->>'from')::date>(args->>'to')::date THEN RAISE EXCEPTION 'reversed date range'; END IF;
    SELECT jsonb_agg(to_jsonb(x) ORDER BY line_id) INTO result FROM (
        SELECT l.logical_id line_id,l.entry_id,l.revision,r.financial_date,r.recorded_at,r.recorded_by,r.kind,r.memo,
            l.ledger_account_id,l.side,l.currency,l.native_minor::text,l.book_minor::text,l.conversion_basis,
            l.category_id journal_category_id,m.current_id reporting_category_id,l.fact_source,finance_canonical_tags(b,l.tags) AS tags
        FROM finance_posting_lines l JOIN finance_entry_revisions r USING(book_id,entry_id,revision)
        JOIN finance_current_entries current USING(book_id,entry_id,revision)
        LEFT JOIN finance_category_reporting m ON (m.book_id,m.original_id)=(l.book_id,l.category_id)
        WHERE l.book_id=b AND r.financial_date BETWEEN (args->>'from')::date AND (args->>'to')::date
        AND (args->>'ledger_account_id' IS NULL OR l.ledger_account_id=(args->>'ledger_account_id')::uuid)
        AND (args->>'tag' IS NULL OR finance_canonical_tags(b,ARRAY[args->>'tag']) && finance_canonical_tags(b,l.tags))
        AND (args->>'category_id' IS NULL OR m.current_id=(args->>'category_id')::uuid)
        AND (args->>'after_id' IS NULL OR l.logical_id>(args->>'after_id')::uuid)
        ORDER BY l.logical_id LIMIT 100
    ) x;
    RETURN jsonb_build_object('lines',coalesce(result,'[]'::jsonb));
END;
$$;
CREATE OR REPLACE FUNCTION finance_journal_trigger() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public,pg_temp AS $$
DECLARE edit jsonb:=nullif(current_setting('finance.annotation',true),'')::jsonb;
BEGIN
    IF edit IS NULL THEN
        PERFORM finance_build_lines(NEW,nullif(current_setting('finance.book_minor',true),'')::bigint);
    ELSE
        INSERT INTO finance_posting_lines(book_id,entry_id,revision,line_no,logical_id,ledger_account_id,category,fact_source,tags,
            side,currency,native_minor,book_minor,conversion_basis,category_id)
        SELECT book_id,entry_id,NEW.revision,line_no,logical_id,ledger_account_id,
            CASE WHEN change IS NOT NULL THEN coalesce(change->>'category',category) ELSE category END,
            fact_source,CASE WHEN change IS NOT NULL AND change ? 'tags'
                THEN ARRAY(SELECT jsonb_array_elements_text(change->'tags')) ELSE tags END,
            side,currency,native_minor,book_minor,conversion_basis,
            CASE WHEN change IS NOT NULL AND change ? 'category' THEN NULL ELSE category_id END
        FROM finance_posting_lines CROSS JOIN LATERAL (SELECT edit->'lines'->logical_id::text AS change) annotation WHERE (book_id,entry_id,revision)=(NEW.book_id,NEW.entry_id,NEW.revision-1);
    END IF;
    RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION finance_annotate(b uuid,actor text,args jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    e uuid:=(args->>'entry_id')::uuid; r finance_current_entries%ROWTYPE;
    l finance_posting_lines%ROWTYPE; edit jsonb; updated_tags text[]; edits jsonb:='{}'; patch jsonb;
    patches jsonb:=coalesce(args->'line_edits',jsonb_build_array(args-'memo')); header_category text;
BEGIN
    SELECT * INTO STRICT r FROM finance_current_entries WHERE book_id=b AND entry_id=e;
    IF r.revision<>(args->>'expected_revision')::bigint THEN RAISE EXCEPTION 'stale revision' USING ERRCODE='40001'; END IF;
    IF NOT args ?| ARRAY['category','add_tags','remove_tags','memo','line_edits'] THEN RAISE EXCEPTION 'empty edit'; END IF;
    FOR patch IN SELECT value FROM jsonb_array_elements(patches) LOOP
        IF args ? 'line_edits' AND NOT patch ?| ARRAY['category','add_tags','remove_tags'] THEN RAISE EXCEPTION 'empty line edit'; END IF;
        IF patch ?| ARRAY['category','add_tags','remove_tags'] THEN
            IF patch ? 'line_id' THEN
                SELECT * INTO STRICT l FROM finance_posting_lines WHERE (book_id,entry_id,revision,logical_id)=(b,e,r.revision,(patch->>'line_id')::uuid);
            ELSE
                IF EXISTS(SELECT FROM finance_posting_lines WHERE (book_id,entry_id,revision)=(b,e,r.revision) AND line_no>2)
                    THEN RAISE EXCEPTION 'select a split line'; END IF;
                SELECT * INTO STRICT l FROM finance_posting_lines WHERE (book_id,entry_id,revision,line_no)=(b,e,r.revision,2);
            END IF;
            IF edits ? l.logical_id::text THEN RAISE EXCEPTION 'duplicate line edit'; END IF;
            edit:=jsonb_build_object('line_id',l.logical_id);
            IF patch ? 'category' THEN edit:=edit||jsonb_build_object('category',patch->>'category'); END IF;
            IF patch ?| ARRAY['add_tags','remove_tags'] THEN
                IF EXISTS(SELECT unnest(finance_canonical_tags(b,ARRAY(SELECT jsonb_array_elements_text(patch->'add_tags')))) INTERSECT SELECT unnest(finance_canonical_tags(b,ARRAY(SELECT jsonb_array_elements_text(patch->'remove_tags')))))
                    THEN RAISE EXCEPTION 'tag both added and removed'; END IF;
                SELECT ARRAY(SELECT t FROM (SELECT unnest(finance_canonical_tags(b,l.tags)) t UNION SELECT unnest(finance_canonical_tags(b,ARRAY(SELECT jsonb_array_elements_text(patch->'add_tags'))))
                    EXCEPT SELECT unnest(finance_canonical_tags(b,ARRAY(SELECT jsonb_array_elements_text(patch->'remove_tags'))))) merged ORDER BY t) INTO updated_tags;
                IF cardinality(updated_tags)>16 THEN RAISE EXCEPTION 'too many tags'; END IF;
                edit:=edit||jsonb_build_object('tags',updated_tags);
            END IF;
            edits:=edits||jsonb_build_object(l.logical_id::text,edit);
            IF l.line_no=2 AND EXISTS(SELECT FROM finance_line_identities WHERE book_id=b AND entry_id=e AND id=l.logical_id AND slot='offset') THEN header_category:=patch->>'category'; END IF;
        END IF;
    END LOOP;
    PERFORM set_config('finance.annotation',jsonb_build_object('lines',edits)::text,true);
    INSERT INTO finance_entry_revisions(book_id,entry_id,revision,kind,financial_date,account_id,currency,amount_minor,
        counter_account_id,counter_currency,counter_amount_minor,category,memo,recorded_by)
    VALUES(b,e,r.revision+1,r.kind,r.financial_date,r.account_id,r.currency,r.amount_minor,r.counter_account_id,r.counter_currency,
        r.counter_amount_minor,coalesce(header_category,r.category),coalesce(args->>'memo',r.memo),actor);
    PERFORM set_config('finance.annotation','',true);
    RETURN jsonb_build_object('entry_id',e,'revision',r.revision+1);
END $$;
