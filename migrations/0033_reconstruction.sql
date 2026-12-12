ALTER TABLE finance_rates ADD COLUMN valuation_source text;
CREATE TABLE finance_import_events (
 sequence bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
 book_id uuid NOT NULL REFERENCES finance_books, row_id uuid, source_id uuid,
 account_id uuid, FOREIGN KEY(book_id,account_id) REFERENCES finance_accounts(book_id,id),
 source_ref text, actor text NOT NULL, action text NOT NULL, detail jsonb NOT NULL,
 recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 FOREIGN KEY(book_id,row_id) REFERENCES finance_statement_rows(book_id,id),
 FOREIGN KEY(book_id,source_id) REFERENCES finance_sources(book_id,id)
);
CREATE INDEX finance_import_events_row ON finance_import_events(book_id,row_id,sequence DESC);
CREATE INDEX finance_import_events_source ON finance_import_events(book_id,source_id,sequence DESC);
ALTER TABLE finance_statement_rows ADD COLUMN work_status text NOT NULL DEFAULT 'pending'
 CHECK(work_status IN ('pending','posted','matched','excluded','needs_review','failed','linked'));
ALTER TABLE finance_statement_rows ADD COLUMN valuation jsonb;
CREATE INDEX finance_worklist_by_source ON finance_statement_rows(book_id,document_id,id);
CREATE INDEX finance_worklist_by_disposition ON finance_statement_rows(book_id,work_status,id);
UPDATE finance_statement_rows SET work_status='linked' WHERE entry_id IS NOT NULL;

CREATE FUNCTION finance_work_transition() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
 IF OLD.entry_id IS DISTINCT FROM NEW.entry_id THEN
    IF OLD.work_status='excluded' THEN RAISE EXCEPTION 'excluded row'; END IF;
    NEW.work_status:=CASE WHEN NEW.entry_id IS NULL THEN 'pending' ELSE 'matched' END;
    IF NEW.entry_id IS NOT NULL THEN
       SELECT detail->'valuation' INTO NEW.valuation FROM finance_import_events
       WHERE book_id=NEW.book_id AND row_id=NEW.id AND action='posted' AND detail->>'entry_id'=NEW.entry_id::text
       ORDER BY sequence DESC LIMIT 1;
       IF NEW.valuation IS NOT NULL THEN NEW.work_status:='posted'; END IF;
    ELSE NEW.valuation:=NULL; END IF;
 END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER finance_work_transition BEFORE UPDATE OF entry_id ON finance_statement_rows
 FOR EACH ROW EXECUTE FUNCTION finance_work_transition();

CREATE FUNCTION finance_row_value(b uuid,r finance_statement_rows,args jsonb) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE base text; native text; rate finance_rates%ROWTYPE; value bigint; basis text; result jsonb;
BEGIN
 SELECT currency INTO STRICT base FROM finance_books WHERE id=b;
 SELECT currency INTO STRICT native FROM finance_accounts WHERE book_id=b AND id=r.account_id;
 IF args ? 'book_amount_minor' AND nullif(btrim(args->>'valuation_source'),'') IS NULL THEN RAISE EXCEPTION 'valuation source required'; END IF;
 IF args ? 'valuation_source' AND NOT args ? 'book_amount_minor' THEN RAISE EXCEPTION 'valuation conflict'; END IF;
 IF base=native THEN value:=abs(r.signed_minor); basis:='native';
 ELSIF args ? 'book_amount_minor' THEN value:=(args->>'book_amount_minor')::bigint; basis:='supplied';
 ELSE
    SELECT * INTO rate FROM finance_rates WHERE book_id=b AND currency=native AND observed_on<=r.financial_date ORDER BY observed_on DESC LIMIT 1;
    value:=round(abs(r.signed_minor)*rate.reporting_minor_per_source_minor); basis:=CASE WHEN FOUND THEN 'dated_rate' ELSE 'valuation_required' END;
 END IF;
 IF args ? 'book_amount_minor' AND value IS DISTINCT FROM (args->>'book_amount_minor')::bigint THEN RAISE EXCEPTION 'valuation conflict'; END IF;
 result:=jsonb_strip_nulls(jsonb_build_object('row_id',r.id,'account_currency',native,'account_signed_minor',r.signed_minor,
   'book_currency',base,'book_amount_minor',value,'basis',basis,'valuation_source',coalesce(args->>'valuation_source',rate.valuation_source),
   'rate_on',rate.observed_on,'book_minor_per_account_minor',rate.reporting_minor_per_source_minor::text,'date',r.financial_date));
 RETURN result||jsonb_build_object('review_token',finance_review_token(result));
END $$;

CREATE FUNCTION finance_commit_reviewed(org text,actor text,b uuid,d jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE r finance_statement_rows%ROWTYPE; v jsonb; applied jsonb; status text; prior text:=current_setting('finance.book_minor',true);
BEGIN
 SELECT * INTO STRICT r FROM finance_statement_rows WHERE book_id=b AND id=(d->>'row_id')::uuid FOR UPDATE;
 IF r.work_status='matched' AND r.entry_id IS NULL THEN RAISE EXCEPTION 'release the reviewed allocation first'; END IF;
 IF r.work_status='excluded' THEN RAISE EXCEPTION 'excluded row'; END IF;
 IF d ? 'entry_id' AND (coalesce((d->>'create_distinct')::boolean,false) OR d ?| ARRAY['category','book_amount_minor','original_currency','original_amount_minor','original_source','valuation_source','review_token']) THEN RAISE EXCEPTION 'conflicting choices'; END IF;
 IF r.entry_id IS NOT NULL AND d ?| ARRAY['book_amount_minor','original_currency','original_amount_minor','original_source','valuation_source','review_token'] AND
    NOT coalesce(r.valuation,'{}') @> (d - ARRAY['row_id','book_id','entry_id','category','create_distinct']) THEN RAISE EXCEPTION 'already applied conflict'; END IF;
 IF r.entry_id IS NULL AND NOT d ? 'entry_id' THEN
    v:=finance_row_value(b,r,d);
    IF v->>'basis'='valuation_required' THEN RAISE EXCEPTION 'book_amount_minor or dated exchange rate required' USING ERRCODE='22023'; END IF;
    IF d ? 'review_token' AND d->>'review_token'<>v->>'review_token' THEN RAISE EXCEPTION 'stale review'; END IF;
    IF d ?| ARRAY['original_currency','original_amount_minor','original_source'] THEN
       IF NOT d ?& ARRAY['original_currency','original_amount_minor','original_source'] OR nullif(btrim(d->>'original_source'),'') IS NULL
       OR NOT EXISTS(SELECT FROM finance_currencies WHERE code=d->>'original_currency') THEN RAISE EXCEPTION 'original evidence required'; END IF;
       v:=v||(d - ARRAY['row_id','book_id','category','create_distinct','book_amount_minor','valuation_source','review_token']);
    END IF;
    PERFORM set_config('finance.book_minor',coalesce(d->>'book_amount_minor',''),true);
 END IF;
 applied:=finance_before_reconstruction(org,actor,'statements.commit',d||jsonb_build_object('book_id',b));
 PERFORM set_config('finance.book_minor',coalesce(prior,''),true);
 status:=CASE WHEN r.entry_id IS NOT NULL THEN 'already_applied' WHEN d ? 'entry_id' THEN 'matched' ELSE 'posted' END;
 IF r.entry_id IS NULL THEN
    UPDATE finance_statement_rows SET work_status=status,valuation=v WHERE book_id=b AND id=r.id;
    INSERT INTO finance_import_events(book_id,row_id,source_id,source_ref,actor,action,detail)
    VALUES(b,r.id,r.document_id,r.source_ref,actor,status,applied||jsonb_build_object('valuation',v));
 END IF;
 RETURN applied||jsonb_build_object('status',status);
END $$;
ALTER FUNCTION finance_apply(text,text,text,jsonb) RENAME TO finance_before_reconstruction;
CREATE FUNCTION finance_import_error(message text) RETURNS jsonb LANGUAGE sql AS $$
 SELECT jsonb_build_object('error',code,'detail',jsonb_build_object('next_action',action,'retry_unchanged',false,'required_fields',CASE code WHEN 'valuation_required' THEN ARRAY['book_amount_minor','valuation_source'] WHEN 'valuation_source_required' THEN ARRAY['valuation_source'] WHEN 'original_evidence_required' THEN ARRAY['original_currency','original_amount_minor','original_source'] WHEN 'classification_conflict' THEN ARRAY['category'] ELSE ARRAY[]::text[] END))
 FROM (VALUES
 ('select the matching entry or confirm a distinct payment','review_match_or_distinct','Inspect candidate journals and source references; choose an entry or explicitly confirm a distinct payment.'),
 ('match conflict','different_existing_match','Inspect the current match before changing it.'),
 ('invalid match','invalid_match','Inspect native amount, account and settlement date.'),
 ('unknown or archived category','invalid_category','Select an active category.'),
 ('book_amount_minor or dated exchange rate required','valuation_required','Supply book_amount_minor and valuation_source, or register an evidenced dated rate.'),
 ('valuation source required','valuation_source_required','Supply the source of the Book valuation.'),
 ('valuation conflict','valuation_conflict','Check the account amount and Book valuation.'),
 ('original evidence required','original_evidence_required','Supply a recognized original_currency, positive original_amount_minor and original_source together.'),
 ('already applied conflict','already_applied_conflict','Inspect the linked entry and valuation before correcting it.'),
 ('stale review','stale_review','Refresh the preview and review it again.'),
 ('excluded row','excluded_row','Inspect the exclusion reason and reopen intentionally.'),
 ('conflicting choices','conflicting_choices','Choose either an existing entry or new posting instructions.'),
 ('review conflicting classification','classification_conflict','Choose an explicit category.'),
 ('query returned no rows','reference_not_found','Inspect Book-scoped row, entry and account IDs.'),
 ('source row changed','source_conflict','Compare the original date, native amount and description for this source reference.'),
 ('source merchant changed','source_conflict','Compare the merchant with the stored source row.')
 ) errors(msg,code,action) WHERE msg=message
$$;

CREATE FUNCTION finance_apply(org text,actor text,op text,args jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE b uuid:=(args->>'book_id')::uuid; a uuid:=(args->>'account_id')::uuid; sid uuid:=(args->>'source_id')::uuid;
 rid uuid:=(args->>'row_id')::uuid; r finance_statement_rows%ROWTYPE; d jsonb; o jsonb; items jsonb:='[]'; result jsonb;
 err jsonb; status text; code text; first_day date; last_day date; movement numeric; ledger_open numeric; ledger_close numeric;
 pending bigint; missing bigint; row_count bigint; seq bigint;
BEGIN
 IF op='guide.get' THEN
    result:=finance_before_reconstruction(org,actor,op,args);
    RETURN result||jsonb_build_object('guide',(result->>'guide')||
    ' Resume imports with statements.worklist and statements.history. Stage independent rows via statements.stage_batch (100 maximum, 65536 bytes per request). Keep the same source label and row references across chunks. statements.valuation previews the native settlement and Book value; provide an evidenced amount or dated rate and pass the review token. Original merchant amounts are optional evidence. Inspect each batch outcome; recover an uncertain request with identical inputs and key. Correct only failed rows with a fresh key. Use statements.decide with the row revision and reason to exclude or reopen. statements.period compares source controls to the ledger. statements.checkpoint records the review and statements.checkpoints retrieves it.');
 END IF;
 IF op='rates.record' AND args ? 'valuation_source' THEN
    IF nullif(btrim(args->>'valuation_source'),'') IS NULL THEN RAISE EXCEPTION 'valuation source required'; END IF;
    result:=finance_before_reconstruction(org,actor,op,args);
    UPDATE finance_rates SET valuation_source=args->>'valuation_source' WHERE book_id=b AND currency=args->>'currency' AND observed_on=(args->>'date')::date;
    RETURN result;
 END IF;
 IF op NOT IN ('statements.commit','statements.commit_batch','statements.valuation','statements.stage_batch','statements.worklist',
 'statements.history','statements.decide','statements.period','statements.checkpoint','statements.checkpoints') THEN
    RETURN finance_before_reconstruction(org,actor,op,args);
 END IF;
 IF NOT EXISTS(SELECT FROM finance_books WHERE id=b AND owner_id=actor AND organization_id=org) THEN RAISE NO_DATA_FOUND; END IF;
 IF op='statements.commit' THEN RETURN finance_commit_reviewed(org,actor,b,args); END IF;
 IF op='statements.valuation' THEN
    SELECT * INTO STRICT r FROM finance_statement_rows WHERE book_id=b AND id=rid;
    RETURN coalesce(r.valuation,finance_row_value(b,r,args));
 END IF;
 IF op IN ('statements.commit_batch','statements.stage_batch') THEN
    IF op='statements.stage_batch' THEN
       PERFORM id FROM finance_accounts WHERE book_id=b AND id=a;
       IF NOT FOUND THEN RAISE NO_DATA_FOUND; END IF;
       sid:=finance_resolve_source(b,args->>'source_label');
    END IF;
    FOR d IN SELECT value FROM jsonb_array_elements(coalesce(args->'reviewed_rows',args->'merchant_rows')) LOOP
       err:=NULL;
       IF op='statements.commit_batch' THEN
          rid:=(d->>'row_id')::uuid;
          SELECT * INTO r FROM finance_statement_rows WHERE book_id=b AND id=rid;
          o:=jsonb_build_object('row_id',rid,'entry_id',r.entry_id,'source_id',r.document_id,'source_ref',r.source_ref);
          IF r.id IS NULL THEN err:=jsonb_build_object('error','row_not_found','detail',jsonb_build_object('next_action','Look up the staged row in this Book.','retry_unchanged',false));
          ELSIF (SELECT count(*) FROM jsonb_array_elements(args->'reviewed_rows') x WHERE x->>'row_id'=rid::text)>1 THEN err:=jsonb_build_object('error','duplicate_row_id','detail',jsonb_build_object('next_action','Submit one reviewed decision per row.','retry_unchanged',false)); END IF;
       ELSE
          o:=jsonb_build_object('source_id',sid,'source_ref',d->>'source_ref');
       END IF;
       IF err IS NULL THEN
          BEGIN
             IF op='statements.commit_batch' THEN
                result:=finance_commit_reviewed(org,actor,b,d);
                o:=o||jsonb_build_object('status',result->'status','entry_id',result->'entry_id');
             ELSE
                result:=finance_preview_document(b,args||jsonb_build_object('rows',jsonb_build_array(d)));
                o:=o||(result#>'{rows,0}')||jsonb_build_object('status','staged');
             END IF;
             SET CONSTRAINTS ALL IMMEDIATE;
             SET CONSTRAINTS ALL DEFERRED;
          EXCEPTION WHEN raise_exception OR no_data_found OR invalid_parameter_value OR integrity_constraint_violation OR data_exception OR serialization_failure THEN
             IF SQLSTATE='40001' AND finance_import_error(SQLERRM) IS NULL THEN RAISE; END IF;
             err:=coalesce(finance_import_error(SQLERRM),jsonb_build_object('error','posting_rejected','detail',
               jsonb_build_object('validation',SQLERRM,'retry_unchanged',false,'next_action','Inspect row fields and correct the rejected input.')));
          END;
       END IF;
       IF err IS NOT NULL THEN
          o:=o||err||jsonb_build_object('status','error');
          IF op='statements.stage_batch' THEN
             SELECT * INTO r FROM finance_statement_rows WHERE book_id=b AND account_id=a AND document_id=sid AND source_ref=d->>'source_ref';
             o:=o||jsonb_build_object('row_id',r.id);
          END IF;
          INSERT INTO finance_import_events(book_id,row_id,source_id,source_ref,actor,action,detail)
          VALUES(b,r.id,(o->>'source_id')::uuid,o->>'source_ref',actor,'error',o);
          IF op='statements.commit_batch' AND r.entry_id IS NULL AND r.work_status NOT IN ('matched','excluded') THEN
             UPDATE finance_statement_rows SET work_status=CASE WHEN err->>'error' IN ('review_match_or_distinct','classification_conflict') THEN 'needs_review' ELSE 'failed' END
             WHERE book_id=b AND id=r.id;
          END IF;
       END IF;
       items:=items||jsonb_build_array(o);
    END LOOP;
    RETURN jsonb_build_object('outcomes',items);
 END IF;
 IF op='statements.decide' THEN
    SELECT * INTO STRICT r FROM finance_statement_rows WHERE book_id=b AND id=rid FOR UPDATE;
    IF r.work_status='matched' OR r.entry_id IS NOT NULL OR r.match_revision<>(args->>'expected_revision')::bigint THEN RAISE EXCEPTION 'stale review' USING ERRCODE='40001'; END IF;
    status:=args->>'disposition';
    IF status NOT IN ('excluded','pending') OR nullif(btrim(args->>'reason'),'') IS NULL THEN RAISE EXCEPTION 'expected excluded or pending and a reason'; END IF;
    UPDATE finance_statement_rows SET work_status=status,match_revision=match_revision+1 WHERE book_id=b AND id=rid;
    INSERT INTO finance_import_events(book_id,row_id,source_id,source_ref,actor,action,detail)
    VALUES(b,rid,r.document_id,r.source_ref,actor,status,jsonb_build_object('reason',args->>'reason'));
    RETURN jsonb_build_object('row_id',rid,'revision',r.match_revision+1,'disposition',status);
 END IF;
 IF op IN ('statements.history','statements.checkpoints') THEN
    RETURN jsonb_build_object('events',(SELECT coalesce(jsonb_agg(to_jsonb(e) ORDER BY sequence DESC),'[]') FROM
    (SELECT sequence,row_id,source_id,source_ref,ev.actor,action,detail,recorded_at FROM finance_import_events ev WHERE book_id=b
     AND ((op='statements.history' AND row_id=rid) OR (op='statements.checkpoints' AND source_id=sid AND action='checkpoint'))
     AND (NOT args ? 'before_sequence' OR sequence<(args->>'before_sequence')::bigint) ORDER BY sequence DESC LIMIT 50)e));
 END IF;
 IF op='statements.worklist' THEN
    RETURN jsonb_build_object('rows',(SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY row_id),'[]') FROM
     (SELECT id AS row_id,document_id AS source_id,source_ref,account_id,financial_date,signed_minor,description,entry_id,
       work_status AS disposition,match_revision AS revision,valuation,
       (SELECT currency FROM finance_accounts ac WHERE (ac.book_id,ac.id)=(s.book_id,s.account_id)) AS account_currency,
       (SELECT coalesce(jsonb_agg(jsonb_build_object('allocation_id',p.group_id,'entry_id',p.entry_id,'amount_minor',p.amount_minor) ORDER BY p.entry_id),'[]')
        FROM finance_active_parts p WHERE (p.book_id,p.row_id)=(s.book_id,s.id)) AS allocations,
       (SELECT detail FROM finance_import_events ev WHERE ev.book_id=b AND ev.row_id=s.id ORDER BY sequence DESC LIMIT 1) AS last_event
       FROM finance_statement_rows s WHERE book_id=b AND (a IS NULL OR account_id=a) AND (sid IS NULL OR document_id=sid)
       AND (rid IS NULL OR id=rid) AND (NOT args ? 'source_ref' OR source_ref=args->>'source_ref')
       AND (NOT args ? 'disposition' OR work_status=args->>'disposition') AND (NOT args ? 'after_id' OR id>(args->>'after_id')::uuid)
       ORDER BY id LIMIT 100)x));
 END IF;
 PERFORM id FROM finance_accounts WHERE book_id=b AND id=a;
 IF NOT FOUND OR NOT EXISTS(SELECT FROM finance_sources WHERE book_id=b AND id=sid) THEN RAISE NO_DATA_FOUND; END IF;
 first_day:=(args->>'from')::date; last_day:=(args->>'to')::date;
 IF first_day>last_day THEN RAISE EXCEPTION 'invalid statement period'; END IF;
 SELECT count(*),coalesce(sum(signed_minor),0),count(*) FILTER(WHERE entry_id IS NULL AND work_status NOT IN ('matched','excluded'))
 INTO row_count,movement,pending FROM finance_statement_rows WHERE book_id=b AND account_id=a AND document_id=sid AND financial_date BETWEEN first_day AND last_day;
 SELECT coalesce(sum(signed_minor) FILTER(WHERE financial_date<first_day),0),coalesce(sum(signed_minor),0)
 INTO ledger_open,ledger_close FROM finance_postings WHERE book_id=b AND account_id=a AND financial_date<=last_day;
 SELECT count(*) INTO missing FROM finance_postings p WHERE p.book_id=b AND p.account_id=a AND p.financial_date BETWEEN first_day AND last_day
 AND NOT EXISTS(SELECT FROM finance_statement_rows s WHERE s.book_id=b AND s.document_id=sid AND s.account_id=a AND s.entry_id=p.entry_id) AND NOT EXISTS(SELECT FROM finance_active_parts m WHERE (m.book_id,m.source_id,m.account_id,m.entry_id)=(b,sid,a,p.entry_id));
 result:=args||jsonb_build_object('row_count',row_count,'unresolved_rows',pending,'unmatched_postings',missing,'source_movement_minor',movement,
 'ledger_opening_minor',ledger_open,'ledger_closing_minor',ledger_close,'opening_difference_minor',(args->>'opening_minor')::numeric-ledger_open,
 'closing_difference_minor',(args->>'closing_minor')::numeric-ledger_close,'dispositions',(SELECT coalesce(jsonb_object_agg(work_status,n),'{}') FROM
 (SELECT work_status,count(*) n FROM finance_statement_rows WHERE book_id=b AND account_id=a AND document_id=sid AND financial_date BETWEEN first_day AND last_day GROUP BY work_status)t),
 'provisional',NOT (args ?& ARRAY['opening_minor','closing_minor','expected_rows']) OR args ? 'missing_evidence',
 'verified',coalesce(NOT args ? 'missing_evidence' AND pending=0 AND missing=0 AND row_count=(args->>'expected_rows')::bigint AND ledger_open=(args->>'opening_minor')::numeric
 AND ledger_close=(args->>'closing_minor')::numeric AND movement=ledger_close-ledger_open,false));
 IF op='statements.checkpoint' THEN
    INSERT INTO finance_import_events(book_id,source_id,account_id,actor,action,detail) VALUES(b,sid,a,actor,'checkpoint',result) RETURNING sequence INTO seq;
    result:=result||jsonb_build_object('sequence',seq);
 END IF;
 RETURN result;
END $$;
REVOKE ALL ON FUNCTION finance_apply(text,text,text,jsonb),finance_row_value(uuid,finance_statement_rows,jsonb),finance_commit_reviewed(text,text,uuid,jsonb),finance_import_error(text) FROM PUBLIC;
