CREATE TABLE finance_reviewed_instructions (
 book_id uuid NOT NULL, source_id uuid NOT NULL, source_ref text NOT NULL, payload jsonb NOT NULL, entry_id uuid NOT NULL,
 PRIMARY KEY(book_id,source_id,source_ref), FOREIGN KEY(book_id,entry_id) REFERENCES finance_entries(book_id,id),
 FOREIGN KEY(book_id,source_id) REFERENCES finance_sources(book_id,id)
);
CREATE TABLE finance_refund_links (
 book_id uuid NOT NULL, purchase_id uuid NOT NULL,refund_id uuid NOT NULL,reason text NOT NULL,
 PRIMARY KEY(book_id,refund_id), FOREIGN KEY(book_id,purchase_id) REFERENCES finance_entries(book_id,id),
 FOREIGN KEY(book_id,refund_id) REFERENCES finance_entries(book_id,id)
);
CREATE INDEX finance_refunds_by_purchase ON finance_refund_links(book_id,purchase_id);

CREATE FUNCTION finance_check_refund(b uuid,p uuid,f uuid) RETURNS void LANGUAGE plpgsql AS $$
DECLARE purchase finance_current_entries%ROWTYPE; refund finance_current_entries%ROWTYPE; allocated numeric;
BEGIN
 SELECT * INTO STRICT purchase FROM finance_current_entries WHERE book_id=b AND entry_id=p;
 SELECT * INTO STRICT refund FROM finance_current_entries WHERE book_id=b AND entry_id=f;
 IF purchase.kind<>'expense' OR refund.kind<>'refund' OR purchase.currency<>refund.currency OR purchase.financial_date>refund.financial_date
 THEN RAISE EXCEPTION 'refund must agree with purchase currency and chronology'; END IF;
 SELECT coalesce(sum(e.amount_minor),0) INTO allocated FROM finance_refund_links l JOIN finance_current_entries e ON (e.book_id,e.entry_id)=(l.book_id,l.refund_id)
 WHERE l.book_id=b AND l.purchase_id=p AND l.refund_id<>f;
 IF allocated+refund.amount_minor>purchase.amount_minor THEN RAISE EXCEPTION 'refund exceeds remaining purchase amount'; END IF;
END $$;
CREATE FUNCTION finance_refund_revision_check() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE l finance_refund_links%ROWTYPE;
BEGIN
 FOR l IN SELECT * FROM finance_refund_links WHERE book_id=NEW.book_id AND NEW.entry_id IN (purchase_id,refund_id) LOOP
   PERFORM finance_check_refund(l.book_id,l.purchase_id,l.refund_id);
 END LOOP;
 RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER finance_refund_check AFTER INSERT ON finance_entry_revisions DEFERRABLE INITIALLY DEFERRED
 FOR EACH ROW EXECUTE FUNCTION finance_refund_revision_check();

CREATE FUNCTION finance_review_instruction(org text,actor text,b uuid,d jsonb,preview boolean) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE sid uuid; prior finance_reviewed_instructions%ROWTYPE; e uuid; result jsonb; lines jsonb; token text;
 payload jsonb:=d-'review_token'; aid uuid:=(d->>'account_id')::uuid; dt date:=(d->>'date')::date; candidates jsonb; staged finance_statement_rows%ROWTYPE; purchase_review jsonb;
BEGIN
 IF (d ? 'expected_revision')<>(d ? 'row_id') THEN RAISE EXCEPTION 'row_id and expected_revision must be supplied together'; END IF;
 IF nullif(btrim(d->>'source_ref'),'') IS NULL THEN RAISE EXCEPTION 'source reference required'; END IF;
 sid:=finance_resolve_source(b,d->>'source_label');
 SELECT * INTO prior FROM finance_reviewed_instructions WHERE book_id=b AND source_id=sid AND source_ref=d->>'source_ref';
 IF FOUND THEN
    IF prior.payload-'source_label'<>payload-'source_label' THEN RAISE EXCEPTION 'source row changed'; END IF;
    RETURN jsonb_build_object('status','already_applied','entry_id',prior.entry_id);
 END IF;
 SELECT * INTO staged FROM finance_statement_rows WHERE book_id=b AND document_id=sid AND source_ref=d->>'source_ref'
 AND account_id IN (aid,(d->>'counter_account_id')::uuid)
 AND (NOT d ? 'row_id' OR id=(d->>'row_id')::uuid);
 IF d ? 'row_id' AND staged.id IS NULL THEN RAISE EXCEPTION 'source row changed'; END IF;
 IF staged.id IS NOT NULL AND (NOT d ? 'row_id' OR staged.entry_id IS NOT NULL OR staged.work_status IN ('matched','excluded')
 OR (d->>'expected_revision')::bigint IS DISTINCT FROM staged.match_revision) THEN RAISE EXCEPTION 'stale review'; END IF;
 IF d ? 'book_amount_minor' AND nullif(btrim(d->>'valuation_source'),'') IS NULL THEN RAISE EXCEPTION 'valuation source required'; END IF;
 SELECT coalesce(jsonb_agg(entry_id ORDER BY entry_id),'[]') INTO candidates FROM
 (SELECT DISTINCT entry_id FROM finance_postings WHERE book_id=b AND financial_date=dt AND account_id=aid AND
 signed_minor=(d->>'amount_minor')::bigint*(CASE WHEN d->>'kind' IN ('expense','transfer','repayment') THEN -1 ELSE 1 END) ORDER BY entry_id LIMIT 20) c;
 IF candidates<>'[]' AND NOT coalesce((d->>'create_distinct')::boolean,false) THEN
   RETURN jsonb_build_object('status','needs_review','error','review_match_or_distinct','candidate_entries',candidates);
 END IF;
 -- Run the ordinary journal path; previews roll back this entire block including sources.
 BEGIN
    result:=finance_before_reconstruction(org,actor,'entries.record_sourced',payload||jsonb_build_object('book_id',b));
    e:=(result->>'entry_id')::uuid;
    IF staged.id IS NOT NULL THEN
       IF NOT EXISTS(SELECT FROM finance_postings WHERE book_id=b AND entry_id=e AND account_id=staged.account_id AND signed_minor=staged.signed_minor AND financial_date=staged.financial_date)
       THEN RAISE EXCEPTION 'invalid match'; END IF;
       UPDATE finance_statement_rows SET entry_id=e WHERE book_id=b AND id=staged.id;
       UPDATE finance_statement_rows SET work_status='posted' WHERE book_id=b AND id=staged.id;
       INSERT INTO finance_import_events(book_id,row_id,source_id,source_ref,actor,action,detail)
       VALUES(b,staged.id,sid,staged.source_ref,actor,'posted',jsonb_build_object('entry_id',e,'instruction',payload));
    END IF;
    IF d ? 'purchase_id' THEN
       IF nullif(btrim(d->>'reason'),'') IS NULL THEN RAISE EXCEPTION 'refund link reason required'; END IF;
       PERFORM finance_check_refund(b,(d->>'purchase_id')::uuid,e);
       SELECT jsonb_build_array(j.revision,(SELECT coalesce(jsonb_agg(jsonb_build_array(l.refund_id,f.revision) ORDER BY l.refund_id),'[]') FROM finance_refund_links l
          JOIN finance_current_entries f ON (f.book_id,f.entry_id)=(l.book_id,l.refund_id) WHERE l.book_id=b AND l.purchase_id=j.entry_id))
       INTO purchase_review FROM finance_current_entries j WHERE j.book_id=b AND j.entry_id=(d->>'purchase_id')::uuid;
       INSERT INTO finance_refund_links VALUES(b,(d->>'purchase_id')::uuid,e,d->>'reason');
    END IF;
    SELECT jsonb_agg(to_jsonb(l)-ARRAY['entry_id','logical_id','book_id'] ORDER BY line_no) INTO lines FROM finance_posting_lines l WHERE book_id=b AND entry_id=e;
    token:=finance_review_token(jsonb_build_array(b,payload,lines,candidates,purchase_review));
    IF NOT preview AND d->>'review_token' IS DISTINCT FROM token THEN RAISE EXCEPTION 'stale review'; END IF;
    INSERT INTO finance_reviewed_instructions VALUES(b,sid,d->>'source_ref',payload,e);
    SET CONSTRAINTS ALL IMMEDIATE;
    SET CONSTRAINTS ALL DEFERRED;
    IF preview THEN RAISE EXCEPTION USING ERRCODE='F3002'; END IF;
 EXCEPTION WHEN SQLSTATE 'F3002' THEN NULL;
 END;
 RETURN CASE WHEN preview THEN jsonb_build_object('status','reviewed','review_token',token,'lines',lines)
 ELSE jsonb_build_object('status','posted','entry_id',e) END;
END $$;

ALTER FUNCTION finance_apply(text,text,text,jsonb) RENAME TO finance_before_journal_batches;
CREATE FUNCTION finance_apply(org text,actor text,op text,args jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE b uuid:=(args->>'book_id')::uuid; e uuid:=(args->>'entry_id')::uuid; d jsonb; o jsonb; outcomes jsonb:='[]'; r finance_statement_rows%ROWTYPE;
BEGIN
 IF op NOT IN ('entries.preview_batch','entries.post_batch','entries.journal') THEN RETURN finance_before_journal_batches(org,actor,op,args); END IF;
 IF NOT EXISTS(SELECT FROM finance_books WHERE id=b AND owner_id=actor AND organization_id=org) THEN RAISE NO_DATA_FOUND; END IF;
 IF op='entries.journal' THEN RETURN finance_before_journal_batches(org,actor,op,args)||jsonb_build_object('refund_links',
 (SELECT coalesce(jsonb_agg(to_jsonb(l) ORDER BY refund_id),'[]') FROM finance_refund_links l WHERE book_id=b AND e IN (purchase_id,refund_id))); END IF;
 FOR d IN SELECT value FROM jsonb_array_elements(args->'instructions') LOOP
    BEGIN
       -- Roll back source resolution as well as postings during a preview.
       o:=finance_review_instruction(org,actor,b,d,op='entries.preview_batch');
       IF op='entries.preview_batch' OR o->>'status'='needs_review' THEN RAISE EXCEPTION USING ERRCODE='F3003'; END IF;
    EXCEPTION WHEN SQLSTATE 'F3003' THEN NULL;
       WHEN raise_exception OR data_exception OR integrity_constraint_violation OR no_data_found THEN
       o:=jsonb_build_object('status','error')||coalesce(finance_import_error(SQLERRM),jsonb_build_object('error','invalid_instruction','detail',SQLERRM));
    END;
    IF op='entries.post_batch' AND o->>'status' IN ('needs_review','error') AND d ? 'row_id' THEN
       SELECT * INTO r FROM finance_statement_rows WHERE book_id=b AND id=(d->>'row_id')::uuid;
       IF FOUND THEN
          INSERT INTO finance_import_events(book_id,row_id,source_id,source_ref,actor,action,detail)
          VALUES(b,r.id,r.document_id,r.source_ref,actor,'error',o||jsonb_build_object('operation',op,'row_id',r.id));
          IF r.entry_id IS NULL AND r.work_status NOT IN ('matched','excluded') AND r.match_revision=(d->>'expected_revision')::bigint THEN
             UPDATE finance_statement_rows SET work_status=CASE WHEN o->>'status'='needs_review' THEN 'needs_review' ELSE 'failed' END WHERE book_id=b AND id=r.id;
          END IF;
       END IF;
    END IF;
    outcomes:=outcomes||jsonb_build_array(o||jsonb_strip_nulls(jsonb_build_object('row_id',d->'row_id','source_ref',d->>'source_ref','source_label',d->>'source_label')));
 END LOOP;
 RETURN jsonb_build_object('outcomes',outcomes);
END $$;
REVOKE ALL ON FUNCTION finance_apply(text,text,text,jsonb),finance_review_instruction(text,text,uuid,jsonb,boolean),finance_check_refund(uuid,uuid,uuid) FROM PUBLIC;
