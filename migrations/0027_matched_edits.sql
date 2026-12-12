-- A source row matches one payment. Several documents may corroborate it.
ALTER TABLE finance_statement_rows DROP CONSTRAINT finance_statement_rows_book_id_account_id_entry_id_key;
CREATE INDEX finance_rows_by_entry ON finance_statement_rows(book_id,entry_id) WHERE entry_id IS NOT NULL;
ALTER TABLE finance_statement_rows ADD COLUMN match_revision bigint NOT NULL DEFAULT 1;
-- Preserve distinct documents even when providers use the same row reference.
ALTER TABLE finance_statement_rows DROP CONSTRAINT finance_statement_rows_book_id_account_id_source_ref_key;
ALTER TABLE finance_statement_rows ADD COLUMN document_id uuid,
    ADD FOREIGN KEY(book_id,document_id) REFERENCES finance_sources(book_id,id);
CREATE UNIQUE INDEX finance_document_row_ref ON finance_statement_rows(book_id,account_id,document_id,source_ref) NULLS NOT DISTINCT;
DO $$
DECLARE link record; original finance_statement_rows%ROWTYPE; new_id uuid;
BEGIN
    FOR link IN SELECT * FROM finance_statement_sources ORDER BY book_id,row_id,source_id LOOP
        SELECT * INTO STRICT original FROM finance_statement_rows WHERE book_id=link.book_id AND id=link.row_id;
        IF original.document_id IS NULL THEN
            UPDATE finance_statement_rows SET document_id=link.source_id WHERE book_id=link.book_id AND id=link.row_id;
        ELSE
            INSERT INTO finance_statement_rows(book_id,account_id,source_ref,financial_date,signed_minor,description,category,entry_id,document_id)
            VALUES(original.book_id,original.account_id,original.source_ref,original.financial_date,original.signed_minor,
                original.description,original.category,original.entry_id,link.source_id) RETURNING id INTO new_id;
            UPDATE finance_statement_sources SET row_id=new_id WHERE (book_id,row_id,source_id)=(link.book_id,link.row_id,link.source_id);
        END IF;
    END LOOP;
END $$;

CREATE FUNCTION finance_preview_document(b uuid,args jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    a uuid:=(args->>'account_id')::uuid; doc uuid:=finance_resolve_source(b,args->>'source_label');
    line jsonb; r finance_statement_rows%ROWTYPE; rows jsonb:='[]'; candidates jsonb;
BEGIN
    FOR line IN SELECT value FROM jsonb_array_elements(args->'rows') LOOP
        SELECT * INTO r FROM finance_statement_rows WHERE book_id=b AND account_id=a AND source_ref=line->>'source_ref'
            AND (document_id=doc OR document_id IS NULL) ORDER BY document_id NULLS LAST LIMIT 1;
        IF FOUND THEN
            IF (r.financial_date,r.signed_minor,r.description) IS DISTINCT FROM ((line->>'date')::date,(line->>'amount_minor')::bigint,line->>'memo')
                THEN RAISE EXCEPTION 'source row changed' USING ERRCODE='40001'; END IF;
            IF r.document_id IS NULL THEN UPDATE finance_statement_rows SET document_id=doc WHERE book_id=b AND id=r.id; END IF;
        ELSE
            INSERT INTO finance_statement_rows(book_id,account_id,source_ref,financial_date,signed_minor,description,category,document_id)
            VALUES(b,a,line->>'source_ref',(line->>'date')::date,(line->>'amount_minor')::bigint,line->>'memo',
                (SELECT category FROM finance_rules WHERE book_id=b AND starts_with(lower(line->>'memo'),lower(prefix))
                 ORDER BY length(prefix) DESC,id LIMIT 1),doc) RETURNING * INTO r;
        END IF;
        INSERT INTO finance_statement_sources VALUES(b,doc,r.id) ON CONFLICT DO NOTHING;
        SELECT coalesce(jsonb_agg(x.entry_id ORDER BY x.entry_id),'[]') INTO candidates FROM
            (SELECT DISTINCT entry_id FROM finance_postings WHERE book_id=b AND account_id=a AND financial_date=r.financial_date
             AND signed_minor=r.signed_minor ORDER BY entry_id LIMIT 10) x;
        rows:=rows||jsonb_build_object('row_id',r.id,'category',r.category,'committed_entry_id',r.entry_id,'candidate_entries',candidates);
    END LOOP;
    RETURN jsonb_build_object('rows',rows,'source_id',doc);
END $$;

CREATE FUNCTION finance_bump_match() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.entry_id IS DISTINCT FROM OLD.entry_id THEN NEW.match_revision:=OLD.match_revision+1; END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER finance_match_revision BEFORE UPDATE OF entry_id ON finance_statement_rows
FOR EACH ROW EXECUTE FUNCTION finance_bump_match();

CREATE TABLE finance_edit_events (
    book_id uuid NOT NULL REFERENCES finance_books,id uuid NOT NULL DEFAULT gen_random_uuid(),
    entry_id uuid NOT NULL,actor text NOT NULL,at_time timestamptz NOT NULL DEFAULT now(),
    operation text NOT NULL,details jsonb NOT NULL, PRIMARY KEY(book_id,id),
    FOREIGN KEY(book_id,entry_id) REFERENCES finance_entries
);
CREATE INDEX finance_edits_by_entry ON finance_edit_events(book_id,entry_id);

-- Copying a historical classification must also work after a category is archived.
CREATE OR REPLACE FUNCTION finance_resolve_category_trigger() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,public,pg_temp AS $$
BEGIN
    IF NEW.category IS NOT NULL THEN
        IF TG_OP='INSERT' AND NEW.category_id IS NOT NULL AND EXISTS(
            SELECT FROM finance_posting_lines l WHERE (l.book_id,l.entry_id,l.revision,l.logical_id)=
            (NEW.book_id,NEW.entry_id,NEW.revision-1,NEW.logical_id) AND l.category_id=NEW.category_id
            AND l.category=NEW.category AND l.ledger_account_id=NEW.ledger_account_id) THEN RETURN NEW; END IF;
        SELECT c.category_id INTO NEW.category_id FROM finance_category_aliases c
        JOIN finance_ledger_accounts a ON a.book_id=c.book_id AND a.class=c.flow
        JOIN finance_categories active ON (active.book_id,active.id)=(c.book_id,c.category_id)
        WHERE c.book_id=NEW.book_id AND c.alias=lower(trim(NEW.category)) AND a.id=NEW.ledger_account_id AND NOT active.archived;
        IF NOT FOUND THEN RAISE EXCEPTION 'unknown or archived category'; END IF;
    END IF;
    RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION finance_journal_trigger() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public,pg_temp AS $$
DECLARE edit jsonb:=nullif(current_setting('finance.annotation',true),'')::jsonb;
BEGIN
    IF edit IS NULL THEN
        PERFORM finance_build_lines(NEW,nullif(current_setting('finance.book_minor',true),'')::bigint);
    ELSE
        INSERT INTO finance_posting_lines(book_id,entry_id,revision,line_no,logical_id,ledger_account_id,category,fact_source,tags,
            side,currency,native_minor,book_minor,conversion_basis,category_id)
        SELECT book_id,entry_id,NEW.revision,line_no,logical_id,ledger_account_id,
            CASE WHEN logical_id=(edit->>'line_id')::uuid THEN coalesce(edit->>'category',category) ELSE category END,
            fact_source,CASE WHEN logical_id=(edit->>'line_id')::uuid AND edit ? 'tags'
                THEN ARRAY(SELECT jsonb_array_elements_text(edit->'tags')) ELSE tags END,
            side,currency,native_minor,book_minor,conversion_basis,
            CASE WHEN logical_id=(edit->>'line_id')::uuid AND edit ? 'category' THEN NULL ELSE category_id END
        FROM finance_posting_lines WHERE (book_id,entry_id,revision)=(NEW.book_id,NEW.entry_id,NEW.revision-1);
    END IF;
    RETURN NEW;
END $$;

CREATE FUNCTION finance_annotate(b uuid,actor text,args jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    e uuid:=(args->>'entry_id')::uuid; r finance_current_entries%ROWTYPE;
    l finance_posting_lines%ROWTYPE; edit jsonb:='{}'; updated_tags text[];
BEGIN
    SELECT * INTO STRICT r FROM finance_current_entries WHERE book_id=b AND entry_id=e;
    IF r.revision<>(args->>'expected_revision')::bigint THEN RAISE EXCEPTION 'stale revision' USING ERRCODE='40001'; END IF;
    IF NOT args ?| ARRAY['category','add_tags','remove_tags','memo'] THEN RAISE EXCEPTION 'empty edit'; END IF;
    IF args ?| ARRAY['category','add_tags','remove_tags'] THEN
        IF args ? 'line_id' THEN
            SELECT * INTO STRICT l FROM finance_posting_lines WHERE (book_id,entry_id,revision,logical_id)=(b,e,r.revision,(args->>'line_id')::uuid);
        ELSE
            IF EXISTS(SELECT FROM finance_posting_lines WHERE (book_id,entry_id,revision)=(b,e,r.revision) AND line_no>2)
                THEN RAISE EXCEPTION 'select a split line'; END IF;
            SELECT * INTO STRICT l FROM finance_posting_lines WHERE (book_id,entry_id,revision,line_no)=(b,e,r.revision,2);
        END IF;
        edit:=jsonb_build_object('line_id',l.logical_id);
        IF args ? 'category' THEN edit:=edit||jsonb_build_object('category',args->>'category'); END IF;
        IF args ?| ARRAY['add_tags','remove_tags'] THEN
            IF EXISTS(SELECT jsonb_array_elements_text(args->'add_tags') INTERSECT SELECT jsonb_array_elements_text(args->'remove_tags'))
                THEN RAISE EXCEPTION 'tag both added and removed'; END IF;
            SELECT ARRAY(SELECT t FROM (SELECT unnest(l.tags) t UNION SELECT jsonb_array_elements_text(args->'add_tags')
                EXCEPT SELECT jsonb_array_elements_text(args->'remove_tags')) merged ORDER BY t) INTO updated_tags;
            IF cardinality(updated_tags)>16 THEN RAISE EXCEPTION 'too many tags'; END IF;
            edit:=edit||jsonb_build_object('tags',updated_tags);
        END IF;
    END IF;
    PERFORM set_config('finance.annotation',edit::text,true);
    INSERT INTO finance_entry_revisions(book_id,entry_id,revision,kind,financial_date,account_id,currency,amount_minor,
        counter_account_id,counter_currency,counter_amount_minor,category,memo,recorded_by)
    VALUES(b,e,r.revision+1,r.kind,r.financial_date,r.account_id,r.currency,r.amount_minor,r.counter_account_id,r.counter_currency,
        r.counter_amount_minor,CASE WHEN l.line_no=2 AND EXISTS(SELECT FROM finance_line_identities WHERE book_id=b AND entry_id=e AND id=l.logical_id AND slot='offset')
        THEN coalesce(args->>'category',r.category) ELSE r.category END,coalesce(args->>'memo',r.memo),actor);
    PERFORM set_config('finance.annotation','',true);
    RETURN jsonb_build_object('entry_id',e,'revision',r.revision+1);
END $$;

CREATE FUNCTION finance_entry_postings(b uuid,e uuid) RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT coalesce(jsonb_agg(to_jsonb(p) ORDER BY account_id,financial_date,signed_minor),'[]') FROM
       (SELECT account_id,financial_date,currency,signed_minor FROM finance_postings WHERE book_id=b AND entry_id=e) p;
$$;

CREATE VIEW finance_match_details AS
    SELECT r.*,coalesce((SELECT jsonb_agg(jsonb_build_object('source_id',s.id,'label',s.label) ORDER BY s.id)
        FROM finance_statement_sources link JOIN finance_sources s ON (s.book_id,s.id)=(link.book_id,link.source_id)
        WHERE link.book_id=r.book_id AND link.row_id=r.id),'[]') AS sources
    FROM finance_statement_rows r;

CREATE FUNCTION finance_review_changes(b uuid,old_lines jsonb,new_lines jsonb,match_rows jsonb) RETURNS jsonb LANGUAGE sql STABLE AS $$
    WITH movements AS (
        SELECT account_id,financial_date,currency,-signed_minor AS delta FROM jsonb_to_recordset(old_lines)
            x(account_id uuid,financial_date date,currency text,signed_minor bigint)
        UNION ALL SELECT * FROM jsonb_to_recordset(new_lines) x(account_id uuid,financial_date date,currency text,signed_minor bigint)
    ), deltas AS (
        SELECT account_id,financial_date,currency,sum(delta) AS delta_minor FROM movements GROUP BY 1,2,3 HAVING sum(delta)<>0
    ), reviews AS (
        SELECT r.id reconciliation_id,r.account_id,r.closing_date,
            coalesce((SELECT sum(d.delta_minor) FROM deltas d WHERE d.account_id=r.account_id AND d.financial_date<=r.closing_date),0) AS balance_delta_minor
        FROM finance_reconciliations r WHERE r.book_id=b AND
            (EXISTS(SELECT FROM deltas d WHERE d.account_id=r.account_id AND d.financial_date<=r.closing_date)
            OR EXISTS(SELECT FROM jsonb_to_recordset(match_rows) m(account_id uuid,financial_date date)
                WHERE m.account_id=r.account_id AND m.financial_date<=r.closing_date))
    )
    SELECT jsonb_build_object('account_deltas',coalesce((SELECT jsonb_agg(to_jsonb(d) ORDER BY account_id,financial_date) FROM deltas d),'[]'),
        'reconciliations',coalesce((SELECT jsonb_agg(to_jsonb(r) ORDER BY reconciliation_id) FROM reviews r),'[]'));
$$;

ALTER FUNCTION finance_apply(text,text,text,jsonb) RENAME TO finance_before_edits;
CREATE FUNCTION finance_apply(org text,actor text,op text,args jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    b uuid:=(args->>'book_id')::uuid; e uuid:=(args->>'entry_id')::uuid; dest uuid:=(args->>'destination_id')::uuid;
    rowdata finance_statement_rows%ROWTYPE; result jsonb; impact jsonb; matches jsonb; released jsonb;
    old_lines jsonb; proposed jsonb; token text; target_revision bigint; old_revision bigint;
BEGIN
    IF b IS NOT NULL AND NOT EXISTS(SELECT FROM finance_books WHERE id=b AND organization_id=org AND owner_id=actor) THEN RAISE NO_DATA_FOUND; END IF;
    CASE
    WHEN op='statements.preview' THEN RETURN finance_preview_document(b,args);
    WHEN op='statements.commit' THEN
        SELECT * INTO STRICT rowdata FROM finance_statement_rows WHERE book_id=b AND id=(args->>'row_id')::uuid;
        IF e IS NULL AND rowdata.entry_id IS NULL AND NOT coalesce((args->>'create_distinct')::boolean,false) AND EXISTS(
            SELECT FROM finance_postings WHERE (book_id,account_id,financial_date,signed_minor)=
            (b,rowdata.account_id,rowdata.financial_date,rowdata.signed_minor)) THEN
            RAISE EXCEPTION 'select the matching entry or confirm a distinct payment' USING ERRCODE='40001';
        END IF;
        result:=finance_before_edits(org,actor,op,args-'create_distinct');
        IF rowdata.entry_id IS NULL THEN
            impact:=finance_review_changes(b,'[]','[]',jsonb_build_array(to_jsonb(rowdata)))||
                jsonb_build_object('row_id',rowdata.id,'to_entry_id',result->'entry_id');
            INSERT INTO finance_edit_events(book_id,entry_id,actor,operation,details)
                VALUES(b,(result->>'entry_id')::uuid,actor,op,impact);
        END IF;
        RETURN result;
    WHEN op='entries.edit_metadata' THEN RETURN finance_annotate(b,actor,args);
    WHEN op IN ('statements.preview_match','statements.change_match') THEN
        SELECT * INTO STRICT rowdata FROM finance_statement_rows WHERE book_id=b AND id=(args->>'row_id')::uuid;
        IF rowdata.entry_id IS DISTINCT FROM e OR dest=e THEN RAISE EXCEPTION 'match changed or same destination' USING ERRCODE='40001'; END IF;
        SELECT revision INTO STRICT old_revision FROM finance_current_entries WHERE book_id=b AND entry_id=e;
        IF dest IS NOT NULL THEN
            SELECT revision INTO STRICT target_revision FROM finance_current_entries WHERE book_id=b AND entry_id=dest;
            IF NOT EXISTS(SELECT FROM finance_postings WHERE (book_id,entry_id,account_id,financial_date,signed_minor)=
                (b,dest,rowdata.account_id,rowdata.financial_date,rowdata.signed_minor)) THEN RAISE EXCEPTION 'destination does not agree with statement'; END IF;
        END IF;
        impact:=finance_review_changes(b,'[]','[]',jsonb_build_array(to_jsonb(rowdata)))||
            jsonb_build_object('row',to_jsonb(rowdata),'from_entry_id',e,'to_entry_id',dest,'from_revision',old_revision,'to_revision',target_revision);
    WHEN op IN ('entries.preview_correction','entries.apply_correction','entries.correct') THEN
        old_lines:=finance_entry_postings(b,e);
        SELECT coalesce(jsonb_agg(to_jsonb(r) ORDER BY r.id),'[]') INTO matches FROM finance_match_details r WHERE book_id=b AND entry_id=e;
        -- The same posting code calculates the preview and the write. A preview rolls back the entire subtransaction.
        BEGIN
            UPDATE finance_statement_rows SET entry_id=NULL WHERE book_id=b AND entry_id=e;
            result:=finance_before_edits(org,actor,'entries.correct',args-'review_token');
            proposed:=finance_entry_postings(b,e);
            SELECT coalesce(jsonb_agg(m ORDER BY m->>'id'),'[]') INTO released FROM jsonb_array_elements(matches) m
            WHERE NOT EXISTS(SELECT FROM finance_postings WHERE book_id=b AND entry_id=e AND account_id=(m->>'account_id')::uuid
                AND financial_date=(m->>'financial_date')::date AND signed_minor=(m->>'signed_minor')::bigint);
            UPDATE finance_statement_rows r SET entry_id=e WHERE r.book_id=b AND EXISTS(SELECT FROM jsonb_array_elements(matches) m
                WHERE (m->>'id')::uuid=r.id AND NOT released @> jsonb_build_array(m));
            impact:=finance_review_changes(b,old_lines,proposed,released)||jsonb_build_object('matches_before',matches,'released_matches',released,
                'previous_postings',old_lines,'proposed_postings',proposed,'revision',result->'revision');
            SET CONSTRAINTS ALL IMMEDIATE;
            IF op='entries.preview_correction' THEN RAISE EXCEPTION USING ERRCODE='F2001'; END IF;
            IF op='entries.correct' THEN
                IF matches<>'[]' OR impact->'reconciliations'<>'[]' THEN RAISE EXCEPTION 'preview correction first' USING ERRCODE='40001'; END IF;
                RETURN result;
            END IF;
        EXCEPTION WHEN SQLSTATE 'F2001' THEN NULL;
        END;
    WHEN op='entries.journal' THEN
        result:=finance_before_edits(org,actor,op,args);
        RETURN result||jsonb_build_object('statement_matches',coalesce((SELECT jsonb_agg(to_jsonb(r) ORDER BY id) FROM finance_match_details r WHERE book_id=b AND entry_id=e),'[]'),
            'edit_events',coalesce((SELECT jsonb_agg(to_jsonb(v) ORDER BY at_time,id) FROM finance_edit_events v WHERE book_id=b AND (entry_id=e OR details->>'to_entry_id'=e::text)),'[]'));
    WHEN op='reconciliations.review' THEN
        RETURN jsonb_build_object('records',coalesce((SELECT jsonb_agg(to_jsonb(v) ORDER BY id) FROM
            (SELECT r.*,coalesce((SELECT jsonb_agg(jsonb_build_object('event_id',x.id,'operation',x.operation,'date',x.at_time) ORDER BY x.at_time,x.id)
             FROM finance_edit_events x WHERE x.book_id=b AND x.details->'reconciliations' @> jsonb_build_array(jsonb_build_object('reconciliation_id',r.id))),'[]') AS subsequent_edits
             FROM finance_reconciliations r WHERE book_id=b AND (args->>'account_id' IS NULL OR account_id=(args->>'account_id')::uuid)
             AND (args->>'after_id' IS NULL OR id>(args->>'after_id')::uuid) ORDER BY id LIMIT 100) v),'[]'));
    WHEN op='guide.get' THEN
        result:=finance_before_edits(org,actor,op,args);
        RETURN result||jsonb_build_object('guide',(result->>'guide')||' Use entries.edit_metadata for tags, category and personal memo even after matching. Use entries.journal to inspect matches. Use stable provider-qualified row references for independent imports. Two statements for one payment may match the same entry on its funding account. When an exact candidate exists, supply its entry_id or confirm create_distinct for a separate payment. Compare source descriptions and merchant references before matching. For changes to payment details or moving one statement match, show the preview to the user, then submit the same arguments and review_token. Corrections replace the full revision including tags and split details.');
    ELSE RETURN finance_before_edits(org,actor,op,args);
    END CASE;
    token:=encode(sha256(convert_to(jsonb_build_array(b,e,args-'review_token',impact)::text,'UTF8')),'hex');
    IF op IN ('entries.preview_correction','statements.preview_match') THEN RETURN impact||jsonb_build_object('review_token',token); END IF;
    IF args->>'review_token' IS DISTINCT FROM token THEN RAISE EXCEPTION 'review expired' USING ERRCODE='40001'; END IF;
    IF op='statements.change_match' THEN UPDATE finance_statement_rows SET entry_id=dest WHERE book_id=b AND id=rowdata.id; END IF;
    INSERT INTO finance_edit_events(book_id,entry_id,actor,operation,details) VALUES(b,e,actor,op,impact);
    RETURN impact||coalesce(result,'{}');
END $$;
REVOKE ALL ON FUNCTION finance_preview_document(uuid,jsonb),finance_apply(text,text,text,jsonb),finance_annotate(uuid,text,jsonb),
    finance_review_changes(uuid,jsonb,jsonb,jsonb),finance_entry_postings(uuid,uuid) FROM PUBLIC;
