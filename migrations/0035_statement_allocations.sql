CREATE TABLE finance_merchant_aliases (
 book_id uuid NOT NULL REFERENCES finance_books, spelling text NOT NULL, canonical text NOT NULL, reason text NOT NULL, actor text NOT NULL,
 PRIMARY KEY(book_id,spelling)
);
CREATE TABLE finance_import_sessions (
 book_id uuid NOT NULL REFERENCES finance_books,id uuid NOT NULL DEFAULT gen_random_uuid(), name text NOT NULL,
 PRIMARY KEY(book_id,id), UNIQUE(book_id,name)
);
CREATE TABLE finance_session_sources (
 book_id uuid NOT NULL, session_id uuid NOT NULL,source_id uuid NOT NULL,
 PRIMARY KEY(book_id,session_id,source_id), FOREIGN KEY(book_id,session_id) REFERENCES finance_import_sessions(book_id,id),
 FOREIGN KEY(book_id,source_id) REFERENCES finance_sources(book_id,id)
);
CREATE TABLE finance_match_groups (
 book_id uuid NOT NULL, id uuid NOT NULL DEFAULT gen_random_uuid(), source_id uuid NOT NULL,account_id uuid NOT NULL,
 reason text NOT NULL,actor text NOT NULL, released boolean NOT NULL DEFAULT false,
 PRIMARY KEY(book_id,id), FOREIGN KEY(book_id,source_id) REFERENCES finance_sources(book_id,id),
 FOREIGN KEY(book_id,account_id) REFERENCES finance_accounts(book_id,id)
);
CREATE TABLE finance_match_parts (
 book_id uuid NOT NULL, group_id uuid NOT NULL,row_id uuid NOT NULL, entry_id uuid NOT NULL, amount_minor bigint NOT NULL CHECK(amount_minor<>0),
 PRIMARY KEY(book_id,group_id,row_id,entry_id),FOREIGN KEY(book_id,group_id) REFERENCES finance_match_groups(book_id,id),
 FOREIGN KEY(book_id,row_id) REFERENCES finance_statement_rows(book_id,id), FOREIGN KEY(book_id,entry_id) REFERENCES finance_entries(book_id,id)
);
CREATE INDEX finance_parts_row ON finance_match_parts(book_id,row_id);
CREATE INDEX finance_parts_entry ON finance_match_parts(book_id,entry_id);
CREATE VIEW finance_active_parts AS SELECT p.*,g.account_id,g.source_id,g.reason FROM finance_match_parts p
 JOIN finance_match_groups g ON (g.book_id,g.id)=(p.book_id,p.group_id) WHERE NOT released;
CREATE OR REPLACE VIEW finance_source_entries AS
 SELECT book_id,source_id,entry_id FROM finance_entry_sources UNION
 SELECT s.book_id,s.source_id,r.entry_id FROM finance_statement_sources s JOIN finance_statement_rows r
 ON (r.book_id,r.id)=(s.book_id,s.row_id) WHERE r.entry_id IS NOT NULL UNION
 SELECT book_id,source_id,entry_id FROM finance_active_parts;
CREATE FUNCTION finance_guard_allocations() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
 IF TG_TABLE_NAME='finance_statement_rows' THEN
   IF NEW.entry_id IS NOT NULL AND EXISTS(SELECT FROM finance_active_parts p WHERE p.book_id=NEW.book_id AND
    (p.row_id=NEW.id OR (p.entry_id,p.account_id,p.source_id)=(NEW.entry_id,NEW.account_id,NEW.document_id))) THEN
    RAISE EXCEPTION 'release the reviewed allocation first'; END IF;
 ELSE
   IF EXISTS(SELECT FROM finance_active_parts p WHERE p.book_id=NEW.book_id AND p.entry_id=NEW.entry_id
   GROUP BY p.account_id,p.source_id HAVING sum(p.amount_minor) IS DISTINCT FROM
    (SELECT sum(j.signed_minor) FROM finance_postings j WHERE j.book_id=NEW.book_id AND j.entry_id=NEW.entry_id AND j.account_id=p.account_id))
   THEN RAISE EXCEPTION 'release the reviewed allocation before changing its movements'; END IF;
 END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER finance_guard_row BEFORE UPDATE OF entry_id ON finance_statement_rows FOR EACH ROW EXECUTE FUNCTION finance_guard_allocations();
CREATE CONSTRAINT TRIGGER finance_guard_allocation AFTER INSERT ON finance_entry_revisions DEFERRABLE INITIALLY DEFERRED
 FOR EACH ROW EXECUTE FUNCTION finance_guard_allocations();

CREATE FUNCTION finance_allocate(b uuid,actor text,op text,args jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE edges jsonb:=args->'allocations'; gid uuid:=(args->>'allocation_id')::uuid; sid uuid; aid uuid;
 d jsonb; r finance_statement_rows%ROWTYPE; j finance_current_entries%ROWTYPE; state jsonb:='[]'; token text; native bigint;
BEGIN
 IF nullif(btrim(args->>'reason'),'') IS NULL THEN RAISE EXCEPTION 'allocation evidence required'; END IF;
 IF op='statements.release_allocation' THEN
    UPDATE finance_match_groups SET released=true WHERE book_id=b AND id=gid AND NOT released RETURNING source_id INTO STRICT sid;
 ELSE
    FOR d IN SELECT value FROM jsonb_array_elements(edges) ORDER BY value->>'row_id',value->>'entry_id' LOOP
       SELECT * INTO STRICT r FROM finance_statement_rows WHERE book_id=b AND id=(d->>'row_id')::uuid;
       SELECT * INTO STRICT j FROM finance_current_entries WHERE book_id=b AND entry_id=(d->>'entry_id')::uuid;
       IF r.entry_id IS NOT NULL OR r.work_status='excluded' OR r.document_id IS NULL OR j.revision<>(d->>'expected_revision')::bigint
       OR (sid IS NOT NULL AND (r.document_id,r.account_id)<>(sid,aid)) THEN RAISE EXCEPTION 'allocation row, source, or entry changed'; END IF;
       sid:=r.document_id; aid:=r.account_id;
       SELECT sum(signed_minor) INTO native FROM finance_postings WHERE book_id=b AND entry_id=j.entry_id AND account_id=aid;
       IF native IS NULL OR (sign((d->>'amount_minor')::bigint) NOT IN (sign(native),sign(r.signed_minor))) OR
       abs((d->>'amount_minor')::bigint)>greatest(abs(native),abs(r.signed_minor)) OR EXISTS(SELECT FROM finance_active_parts p
       WHERE p.book_id=b AND (p.row_id=r.id OR (p.source_id,p.account_id,p.entry_id)=(sid,aid,j.entry_id))) OR
       EXISTS(SELECT FROM finance_statement_rows s WHERE (s.book_id,s.document_id,s.account_id,s.entry_id)=(b,sid,aid,j.entry_id))
       THEN RAISE EXCEPTION 'allocation conflicts with the account movement or an existing match'; END IF;
       state:=state||jsonb_build_array(d||jsonb_build_object('source_id',sid,'account_id',aid,'row_revision',r.match_revision,'row_minor',r.signed_minor,
         'entry_minor',native,'settlement_date',r.financial_date,'ledger_date',j.financial_date));
    END LOOP;
    IF EXISTS(SELECT FROM jsonb_array_elements(state) x GROUP BY x->>'row_id' HAVING sum((x->>'amount_minor')::bigint)<>max((x->>'row_minor')::bigint)
      OR count(*)<>count(DISTINCT x->>'entry_id')) OR EXISTS(SELECT FROM jsonb_array_elements(state) x GROUP BY x->>'entry_id'
      HAVING sum((x->>'amount_minor')::bigint)<>max((x->>'entry_minor')::bigint)) THEN RAISE EXCEPTION 'allocation totals must agree with every source row and ledger movement'; END IF;
    token:=finance_review_token(jsonb_build_array(b,state,args->>'reason'));
    IF op='statements.preview_allocation' THEN RETURN jsonb_build_object('allocations',state,'review_token',token); END IF;
    IF args->>'review_token' IS DISTINCT FROM token THEN RAISE EXCEPTION 'stale review' USING ERRCODE='40001'; END IF;
    INSERT INTO finance_match_groups(book_id,source_id,account_id,actor,reason) VALUES(b,sid,aid,actor,args->>'reason') RETURNING id INTO gid;
    INSERT INTO finance_match_parts SELECT b,gid,(x->>'row_id')::uuid,(x->>'entry_id')::uuid,(x->>'amount_minor')::bigint FROM jsonb_array_elements(state)x;
 END IF;
 UPDATE finance_statement_rows SET work_status=CASE WHEN op='statements.release_allocation' THEN 'pending' ELSE 'matched' END,match_revision=match_revision+1
 WHERE book_id=b AND id IN (SELECT row_id FROM finance_match_parts WHERE book_id=b AND group_id=gid);
 INSERT INTO finance_import_events(book_id,row_id,source_id,source_ref,actor,action,detail)
 SELECT b,r1.id,sid,r1.source_ref,actor,op,jsonb_build_object('allocation_id',gid,'reason',args->>'reason','parts',jsonb_agg(to_jsonb(p) ORDER BY p.entry_id))
 FROM finance_statement_rows r1 JOIN finance_match_parts p ON (p.book_id,p.row_id)=(r1.book_id,r1.id) WHERE p.book_id=b AND p.group_id=gid GROUP BY r1.id,r1.source_ref;
 RETURN jsonb_build_object('allocation_id',gid);
END $$;

ALTER FUNCTION finance_apply(text,text,text,jsonb) RENAME TO finance_before_allocations;
CREATE FUNCTION finance_apply(org text,actor text,op text,args jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE b uuid:=(args->>'book_id')::uuid; sid uuid:=(args->>'source_id')::uuid; session uuid; r finance_statement_rows%ROWTYPE; result jsonb;
BEGIN
 IF op='guide.get' THEN
   result:=finance_before_allocations(org,actor,op,args);
   RETURN result||jsonb_build_object('guide',(result->>'guide')||' Group statement sources with imports.attach and resume via imports.sessions. Use entries.preview_batch then entries.post_batch with per-instruction review tokens and permanent source references for income, expenses, split purchases, refunds, openings, transfers and repayments. For loan or brokerage funding choose the actual dedicated ledger account. Link a refund using purchase_id and reason. Inspect statements.candidates across settlement dates; verify independent evidence. Use statements.preview_allocation then statements.allocate for gross/net fees, settlement dates or many-to-many matches. Allocate signed minor units of the statement account. Explain the evidence and cover all source rows and movements exactly. Release the allocation before correcting its movements.');
 END IF;
 IF op NOT IN ('merchants.alias','statements.unmatched','statements.attempts','imports.attach','imports.sessions','statements.candidates','statements.preview_allocation','statements.allocate','statements.release_allocation','entries.journal') THEN
    RETURN finance_before_allocations(org,actor,op,args);
 END IF;
 IF NOT EXISTS(SELECT FROM finance_books WHERE id=b AND owner_id=actor AND organization_id=org) THEN RAISE NO_DATA_FOUND; END IF;
 IF op='merchants.alias' THEN
    IF nullif(btrim(args->>'reason'),'') IS NULL OR nullif(btrim(args->>'merchant'),'') IS NULL OR nullif(btrim(args->>'name'),'') IS NULL THEN RAISE EXCEPTION 'merchant alias and evidence required'; END IF;
    INSERT INTO finance_merchant_aliases VALUES(b,lower(btrim(args->>'merchant')),lower(btrim(args->>'name')),args->>'reason',actor) ON CONFLICT DO NOTHING;
    IF NOT EXISTS(SELECT FROM finance_merchant_aliases WHERE book_id=b AND spelling=lower(btrim(args->>'merchant')) AND canonical=lower(btrim(args->>'name'))) THEN RAISE EXCEPTION 'conflicting merchant alias'; END IF;
    RETURN jsonb_build_object('merchant',args->>'merchant','canonical',args->>'name');
 ELSIF op='statements.unmatched' THEN
    RETURN jsonb_build_object('movements',(SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY entry_id),'[]') FROM
      (SELECT p.* FROM finance_postings p WHERE p.book_id=b AND p.account_id=(args->>'account_id')::uuid AND p.financial_date BETWEEN (args->>'from')::date AND (args->>'to')::date
       AND (NOT args ? 'after_id' OR entry_id>(args->>'after_id')::uuid) AND NOT EXISTS(SELECT FROM finance_statement_rows s WHERE
       (s.book_id,s.document_id,s.account_id,s.entry_id)=(b,sid,p.account_id,p.entry_id)) AND NOT EXISTS(SELECT FROM finance_active_parts m WHERE
       (m.book_id,m.source_id,m.account_id,m.entry_id)=(b,sid,p.account_id,p.entry_id)) ORDER BY entry_id LIMIT 100)x));
 ELSIF op='statements.attempts' THEN
    RETURN jsonb_build_object('attempts',(SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY sequence DESC),'[]') FROM
      (SELECT sequence,row_id,source_ref,detail,recorded_at FROM finance_import_events WHERE book_id=b AND source_id=sid AND action='error'
       AND (NOT args ? 'before_sequence' OR sequence<(args->>'before_sequence')::bigint) AND (NOT args ? 'source_ref' OR source_ref=args->>'source_ref')
       ORDER BY sequence DESC LIMIT 50)x));
 ELSIF op='imports.attach' THEN
    INSERT INTO finance_import_sessions(book_id,name) VALUES(b,btrim(args->>'name')) ON CONFLICT DO NOTHING;
    SELECT id INTO STRICT session FROM finance_import_sessions WHERE book_id=b AND name=btrim(args->>'name');
    INSERT INTO finance_session_sources VALUES(b,session,sid) ON CONFLICT DO NOTHING;
    RETURN jsonb_build_object('session_id',session,'source_id',sid);
 ELSIF op='imports.sessions' THEN
    RETURN jsonb_build_object('sessions',(SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY id),'[]') FROM
     (SELECT id,name,(SELECT jsonb_agg(source_id ORDER BY source_id) FROM finance_session_sources WHERE book_id=b AND session_id=s.id) AS sources
     FROM finance_import_sessions s WHERE book_id=b AND (NOT args ? 'after_id' OR id>(args->>'after_id')::uuid) ORDER BY id LIMIT 50)x));
 ELSIF op='entries.journal' THEN
    RETURN finance_before_allocations(org,actor,op,args)||jsonb_build_object('statement_allocations',(SELECT coalesce(jsonb_agg(to_jsonb(p) ORDER BY row_id),'[]')
     FROM finance_active_parts p WHERE book_id=b AND entry_id=(args->>'entry_id')::uuid));
 ELSIF op='statements.candidates' THEN
    SELECT * INTO STRICT r FROM finance_statement_rows WHERE book_id=b AND id=(args->>'row_id')::uuid;
    RETURN jsonb_build_object('row',to_jsonb(r),'candidates',(SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY entry_id),'[]') FROM
    (SELECT p.entry_id,j.revision,p.financial_date,p.currency,p.signed_minor,j.memo,
     (p.signed_minor=r.signed_minor) AS same_amount,(p.financial_date=r.financial_date) AS same_date,
     ARRAY(SELECT s.source_ref FROM finance_statement_rows s WHERE s.book_id=b AND s.entry_id=p.entry_id UNION SELECT i.source_ref FROM finance_reviewed_instructions i WHERE i.book_id=b AND i.entry_id=p.entry_id ORDER BY 1 LIMIT 10) AS source_refs
     FROM finance_postings p JOIN finance_current_entries j USING(book_id,entry_id)
     WHERE p.book_id=b AND p.account_id=r.account_id AND p.financial_date BETWEEN (args->>'from')::date AND (args->>'to')::date
     AND (NOT args ? 'query' OR strpos(lower(j.memo),lower(args->>'query'))>0 OR EXISTS(
       SELECT FROM finance_merchant_aliases m WHERE m.book_id=b AND (m.canonical=lower(args->>'query') OR m.canonical=(SELECT canonical FROM finance_merchant_aliases WHERE book_id=b AND spelling=lower(args->>'query')))
       AND (strpos(lower(j.memo),m.spelling)>0 OR strpos(lower(j.memo),m.canonical)>0)) OR EXISTS(SELECT FROM finance_statement_rows s WHERE s.book_id=b AND s.entry_id=p.entry_id AND s.source_ref=args->>'query') OR EXISTS(SELECT FROM finance_reviewed_instructions i WHERE i.book_id=b AND i.entry_id=p.entry_id AND i.source_ref=args->>'query')) AND (NOT args ? 'after_id' OR p.entry_id>(args->>'after_id')::uuid)
     ORDER BY p.entry_id LIMIT 50)x));
 END IF;
 RETURN finance_allocate(b,actor,op,args);
END $$;
REVOKE ALL ON FUNCTION finance_apply(text,text,text,jsonb),finance_allocate(uuid,text,text,jsonb) FROM PUBLIC;
