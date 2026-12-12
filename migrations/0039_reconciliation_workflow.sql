CREATE FUNCTION finance_recon_category(b uuid, amount bigint, label text) RETURNS jsonb LANGUAGE sql STABLE AS $$
 SELECT jsonb_build_object('category_id',c.id,'revision',c.revision,'group_id',c.group_id)
 FROM finance_category_aliases a JOIN finance_categories c ON c.book_id=a.book_id AND c.id=a.category_id
 WHERE a.book_id=b AND a.flow=CASE WHEN amount<0 THEN 'expense' ELSE 'income' END
 AND a.alias=lower(btrim(label)) AND NOT c.archived
$$;

CREATE FUNCTION finance_recon_totals(b uuid,p uuid) RETURNS jsonb LANGUAGE sql STABLE AS $$
 SELECT jsonb_build_object('rows',count(*),'ready',count(*) FILTER(WHERE status='ready'),'exceptions',count(*) FILTER(WHERE status='exception'),
 'applied',count(*) FILTER(WHERE status='applied'),'stale',count(*) FILTER(WHERE status='stale'),'failed',count(*) FILTER(WHERE status='failed'),
 'linked',count(*) FILTER(WHERE outcome->>'status'='matched'),'posted',count(*) FILTER(WHERE outcome->>'status'='posted'),
 'excluded',count(*) FILTER(WHERE outcome->>'status'='excluded'),'settled',count(*) FILTER(WHERE outcome->>'status'='settled'),'recognized',count(*) FILTER(WHERE outcome->>'status'='recognized')) FROM finance_recon_items WHERE book_id=b AND plan_id=p
$$;

CREATE FUNCTION finance_recon_decide(org text,actor text,b uuid,p finance_recon_plans,args jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE item finance_recon_items%ROWTYPE; d jsonb; target jsonb; v jsonb; preview jsonb; rowdata finance_statement_rows%ROWTYPE;
 action text:=args->>'resolution'; reason text:=btrim(args->>'reason'); n int:=0; next_rev bigint:=p.revision+1;
BEGIN
 IF (args ? 'row_id')=(args ? 'group_key') OR nullif(reason,'') IS NULL THEN RAISE EXCEPTION 'select one fixed row or group and supply evidence'; END IF;
 IF action IN ('match','journal','settle','recognize') AND NOT args ? 'row_id' THEN RAISE EXCEPTION 'select an individual row'; END IF;
 IF (args ? 'entry_id')<>(action='match') OR (args ? 'instruction')<>(action='journal') THEN RAISE EXCEPTION 'incompatible decision fields'; END IF;
 IF (args ? 'purchase_id')<>(action='settle') OR (args ? 'account_id')<>(action='recognize') OR (args ? 'fees_minor' AND action<>'settle') THEN RAISE EXCEPTION 'incompatible purchase fields'; END IF;
 IF action NOT IN ('post','settle','recognize') AND args ?| ARRAY['category','create_distinct','valuation_source','book_amount_minor'] THEN RAISE EXCEPTION 'posting fields require a post decision'; END IF;
 FOR item IN SELECT * FROM finance_recon_items WHERE book_id=b AND plan_id=p.id AND
  ((args ? 'row_id' AND row_id=(args->>'row_id')::uuid) OR group_key=args->>'group_key') ORDER BY row_id LOOP
  IF item.status='applied' THEN CONTINUE; END IF;
  IF item.status='stale' THEN RAISE EXCEPTION 'reanalyze stale rows before deciding'; END IF;
  SELECT * INTO STRICT rowdata FROM finance_statement_rows WHERE book_id=b AND id=item.row_id;
  d:=jsonb_build_object('action',action,'reason',reason);
  CASE
  WHEN action IN ('match','confirm_candidate') THEN
    IF action='confirm_candidate' AND (item.evidence->>'candidate_count')::int<>1 THEN RAISE EXCEPTION 'a unique candidate is required for every selected row'; END IF;
    SELECT x INTO STRICT target FROM jsonb_array_elements(item.evidence->'candidates') x
      WHERE action='confirm_candidate' OR x->>'entry_id'=args->>'entry_id';
    IF args ? 'group_key' AND NOT (target->>'reference_match')::boolean AND
       (nullif(item.evidence->>'merchant','') IS NULL OR item.evidence->>'merchant'<>lower(btrim(target->>'memo')) OR (item.evidence->>'peer_count')::int>0)
     THEN RAISE EXCEPTION 'group confirmation requires independently corroborating merchant evidence for every row'; END IF;
    IF target->'amount_minor'<>item.evidence->'amount_minor' THEN RAISE EXCEPTION 'candidate amount differs; review an allocation'; END IF;
    d:=d||jsonb_build_object('action','match','target',target);
    IF target->>'date'<>rowdata.financial_date::text THEN
      v:=jsonb_build_object('allocations',jsonb_build_array(jsonb_build_object('row_id',item.row_id,'entry_id',target->'entry_id',
          'amount_minor',rowdata.signed_minor,'expected_revision',target->'revision')),'reason',reason);
      preview:=finance_allocate(b,actor,'statements.preview_allocation',v);
      d:=d||jsonb_build_object('allocation',v||jsonb_build_object('review_token',preview->'review_token'));
    END IF;
  WHEN action='post' THEN
    IF nullif(btrim(args->>'category'),'') IS NULL THEN RAISE EXCEPTION 'explicit category required'; END IF;
    IF item.evidence->>'pending_card'='true' OR (item.evidence->>'candidate_count')::int>0 OR (item.evidence->>'peer_count')::int>0 THEN
      IF NOT args ? 'row_id' OR NOT coalesce((args->>'create_distinct')::boolean,false) THEN RAISE EXCEPTION 'review possible duplicates or settlement individually'; END IF;
    END IF;
    IF args ? 'group_key' AND args ? 'book_amount_minor' THEN RAISE EXCEPTION 'supply individual evidenced valuations'; END IF;
    v:=finance_row_value(b,rowdata,args);
    IF v->>'basis'='valuation_required' THEN RAISE EXCEPTION 'evidenced Book valuation required'; END IF;
    target:=finance_recon_category(b,rowdata.signed_minor,args->>'category');
    IF target IS NULL THEN RAISE EXCEPTION 'select an active category for this transaction'; END IF;
    d:=d||jsonb_build_object('category_version',target,'posting',jsonb_strip_nulls(jsonb_build_object('category',args->'category','book_amount_minor',args->'book_amount_minor',
     'valuation_source',args->'valuation_source','create_distinct',args->'create_distinct','review_token',v->'review_token')),'valuation',v);
  WHEN action IN ('recognize','settle') THEN
    v:=jsonb_strip_nulls(jsonb_build_object('book_id',b,'category',args->'category','valuation_source',args->'valuation_source','book_amount_minor',args->'book_amount_minor','create_distinct',args->'create_distinct'));
    IF action='settle' THEN
      v:=v||jsonb_strip_nulls(jsonb_build_object('purchase_id',args->'purchase_id','row_id',item.row_id,'expected_revision',rowdata.match_revision,'reason',reason,'fees_minor',args->'fees_minor'));
    ELSE
      IF rowdata.signed_minor>=0 OR nullif(args->>'category','') IS NULL THEN RAISE EXCEPTION 'select a merchant debit and expense category'; END IF;
      v:=v||jsonb_build_object('account_id',args->'account_id','currency',item.evidence->'currency','purchase_amount_minor',-rowdata.signed_minor,'date',rowdata.financial_date,
       'source_label',(SELECT label FROM finance_sources WHERE book_id=b AND id=rowdata.document_id),'source_ref',rowdata.source_ref,'memo',rowdata.description);
    END IF;
    -- Reuse the purchase domain inside a savepoint; retain only stable valuation facts from the simulation.
    BEGIN
      preview:=finance_before_workspace(org,actor,'purchases.'||action,v);
      IF preview->>'status' NOT IN ('pending','settled') THEN RAISE EXCEPTION 'purchase already applied'; END IF;
      SELECT jsonb_build_object('carrying_minor',carrying_minor,'recognition_value',valuation,'settlement_value',settlement->'valuation') INTO STRICT preview
       FROM finance_card_purchases WHERE book_id=b AND purchase_id=(preview->>'purchase_id')::uuid;
      SET CONSTRAINTS ALL IMMEDIATE; SET CONSTRAINTS ALL DEFERRED;
      RAISE EXCEPTION USING ERRCODE='F3101';
    EXCEPTION WHEN SQLSTATE 'F3101' THEN NULL; END;
    d:=d||jsonb_build_object('purchase',v,'values',preview);
  WHEN action='journal' THEN
    v:=args->'instruction';
    IF ((item.evidence->>'candidate_count')::int>0 OR (item.evidence->>'peer_count')::int>0)
     AND NOT coalesce((v->>'create_distinct')::boolean,false) THEN RAISE EXCEPTION 'review related movements and explicitly confirm a distinct journal'; END IF;
    IF v->>'source_ref' IS DISTINCT FROM rowdata.source_ref OR NOT EXISTS(SELECT FROM finance_sources WHERE book_id=b AND id=rowdata.document_id
      AND lower(label)=lower(btrim(v->>'source_label'))) THEN RAISE EXCEPTION 'instruction must cite the selected row'; END IF;
    v:=(v-'review_token')||jsonb_build_object('row_id',item.row_id,'expected_revision',rowdata.match_revision);
    preview:=finance_review_instruction(org,actor,b,v,true);
    IF preview->>'status'<>'reviewed' THEN RAISE EXCEPTION 'instruction requires further review'; END IF;
    d:=d||jsonb_build_object('instruction',v||jsonb_build_object('review_token',preview->'review_token'),'lines',preview->'lines');
  WHEN action IN ('defer','exclude') THEN NULL;
  ELSE RAISE EXCEPTION 'unknown resolution';
  END CASE;
  INSERT INTO finance_recon_history(book_id,plan_id,row_id,revision,actor,event,detail)
   VALUES(b,p.id,item.row_id,next_rev,actor,'decision',jsonb_build_object('previous',item.decision,'current',d));
  UPDATE finance_recon_items SET decision=d,status=CASE WHEN action='defer' THEN 'exception' ELSE 'ready' END,outcome=NULL
   WHERE book_id=b AND plan_id=p.id AND row_id=item.row_id;
  n:=n+1;
 END LOOP;
 IF n=0 THEN RAISE EXCEPTION 'no editable proposals selected'; END IF;
 UPDATE finance_recon_plans SET revision=next_rev WHERE book_id=b AND id=p.id;
 RETURN jsonb_build_object('plan_id',p.id,'revision',next_rev,'changed',n,'totals',finance_recon_totals(b,p.id));
END $$;

CREATE FUNCTION finance_recon_apply(org text,actor text,b uuid,p finance_recon_plans) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE selected uuid[]; rec record; d jsonb; res jsonb; state text; processed int:=0; started timestamptz:=clock_timestamp(); diag text; entry uuid;
BEGIN
 SELECT array_agg(row_id ORDER BY row_id) INTO selected FROM
  (SELECT row_id FROM finance_recon_items WHERE book_id=b AND plan_id=p.id AND status='ready' ORDER BY row_id LIMIT 500)x;
 FOR rec IN WITH checked AS MATERIALIZED (SELECT * FROM finance_recon_evidence(b,selected))
 SELECT i.*,c.evidence current_evidence FROM finance_recon_items i LEFT JOIN checked c USING(row_id)
 WHERE i.book_id=b AND i.plan_id=p.id AND i.row_id=ANY(selected) ORDER BY i.row_id LOOP
  d:=rec.decision; state:='applied'; res:=NULL;
  IF rec.evidence IS DISTINCT FROM rec.current_evidence THEN
    state:='stale'; res:=jsonb_build_object('status',state,'reason','evidence_changed','next_action','reanalyze');
  ELSE
   BEGIN
    CASE d->>'action'
    WHEN 'match' THEN
      entry:=(d#>>'{target,entry_id}')::uuid;
      IF d ? 'allocation' THEN res:=finance_allocate(b,actor,'statements.allocate',d->'allocation')||jsonb_build_object('entry_id',entry,'status','matched');
      ELSE res:=finance_commit_reviewed(org,actor,b,jsonb_build_object('row_id',rec.row_id,'entry_id',entry)); END IF;
    WHEN 'post' THEN
      IF finance_recon_category(b,(rec.evidence->>'amount_minor')::bigint,d#>>'{posting,category}') IS DISTINCT FROM d->'category_version'
         OR jsonb_typeof(d->'category_version') IS DISTINCT FROM 'object' THEN RAISE EXCEPTION 'stale review'; END IF;
      res:=finance_commit_reviewed(org,actor,b,(d->'posting')||jsonb_build_object('row_id',rec.row_id));
    WHEN 'settle','recognize' THEN
      res:=finance_before_workspace(org,actor,'purchases.'||(d->>'action'),d->'purchase');
      IF res->>'status' NOT IN ('pending','settled') OR NOT EXISTS(SELECT FROM finance_card_purchases c WHERE c.book_id=b AND c.purchase_id=(res->>'purchase_id')::uuid AND
        jsonb_build_object('carrying_minor',c.carrying_minor,'recognition_value',c.valuation,'settlement_value',c.settlement->'valuation')=d->'values') THEN RAISE EXCEPTION 'stale review'; END IF;
      IF res->>'status'='pending' THEN res:=res||jsonb_build_object('status','recognized'); END IF;
    WHEN 'journal' THEN
      res:=finance_review_instruction(org,actor,b,d->'instruction',false);
      IF res->>'status' NOT IN ('posted','already_applied') THEN RAISE EXCEPTION 'instruction needs renewed review'; END IF;
    WHEN 'exclude' THEN
      res:=finance_before_workspace(org,actor,'statements.decide',jsonb_build_object('book_id',b,'row_id',rec.row_id,
       'disposition','excluded','expected_revision',rec.evidence->'row_revision','reason',d->>'reason'))||jsonb_build_object('status','excluded');
    ELSE RAISE EXCEPTION 'unreviewed proposal';
    END CASE;
    SET CONSTRAINTS ALL IMMEDIATE;
    SET CONSTRAINTS ALL DEFERRED;
   EXCEPTION WHEN serialization_failure OR data_exception OR integrity_constraint_violation OR no_data_found OR raise_exception THEN
    GET STACKED DIAGNOSTICS diag=MESSAGE_TEXT;
    state:=CASE WHEN SQLSTATE='40001' OR diag='stale review' THEN 'stale' ELSE 'failed' END;
    res:=jsonb_build_object('status',state,'validation',diag,'next_action',CASE state WHEN 'stale' THEN 'reanalyze' ELSE 'review decision' END);
   END;
  END IF;
  UPDATE finance_recon_items SET status=state,outcome=res WHERE book_id=b AND plan_id=p.id AND row_id=rec.row_id;
  INSERT INTO finance_recon_history(book_id,plan_id,row_id,revision,actor,event,detail) VALUES(b,p.id,rec.row_id,p.revision,actor,'apply',res);
  processed:=processed+1;
  EXIT WHEN clock_timestamp()-started >= interval '6 seconds';
 END LOOP;
 RETURN jsonb_build_object('plan_id',p.id,'revision',p.revision,'processed',processed,'totals',finance_recon_totals(b,p.id));
END $$;

CREATE FUNCTION finance_recon_groups(b uuid,p uuid,cursor_key text) RETURNS jsonb LANGUAGE sql STABLE AS $$
 SELECT coalesce(jsonb_agg(to_jsonb(q) ORDER BY group_key),'[]') FROM
 (SELECT group_key,min(proposal) proposal,min(evidence->>'merchant') merchant,min(evidence->>'currency') currency,count(*) rows,
 count(*) FILTER(WHERE status='ready') ready,count(*) FILTER(WHERE status='exception') exceptions,count(*) FILTER(WHERE status='applied') applied,
 count(*) FILTER(WHERE status IN ('stale','failed')) revisit,
 count(*) FILTER(WHERE status='ready' AND decision->>'action' IN('post','journal')) proposed_entries,
 count(*) FILTER(WHERE status='ready' AND decision->>'action'='match') proposed_links
 FROM finance_recon_items WHERE book_id=b AND plan_id=p AND (cursor_key IS NULL OR group_key>cursor_key) GROUP BY group_key ORDER BY group_key LIMIT 50)q
$$;

CREATE FUNCTION finance_recon_csv_cell(v text) RETURNS text LANGUAGE sql IMMUTABLE AS $$
 SELECT '"'||replace(CASE WHEN coalesce(v,'') ~ '^[[:space:]]*[=+@-]' OR left(v,1) IN (chr(9),chr(13),chr(10)) THEN ''''||v ELSE coalesce(v,'') END,'"','""')||'"'
$$;

CREATE FUNCTION finance_recon_report(b uuid,s uuid,op text,args jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE source record; ctl record; rowinfo jsonb; result jsonb:='[]'; checks jsonb; period_result jsonb; trial jsonb; latest jsonb; overall jsonb; dupes jsonb;
BEGIN
 FOR source IN SELECT f.id,f.label FROM finance_session_sources ss JOIN finance_sources f ON (f.book_id,f.id)=(ss.book_id,ss.source_id)
 WHERE ss.book_id=b AND ss.session_id=s AND (NOT args ? 'after_id' OR f.id>(args->>'after_id')::uuid) ORDER BY f.id LIMIT 50 LOOP
  SELECT jsonb_build_object('received',coalesce(sum(n),0),'dispositions',coalesce(jsonb_object_agg(work_status,n),'{}'))
  INTO rowinfo FROM (SELECT work_status,count(*) n FROM finance_statement_rows WHERE book_id=b AND document_id=source.id GROUP BY work_status)x;
  checks:='[]';
  FOR ctl IN SELECT account_id,controls,revision FROM finance_recon_controls WHERE book_id=b AND session_id=s AND source_id=source.id ORDER BY account_id LOOP
   SELECT jsonb_build_object('received',count(*),'expected_rows',ctl.controls->'expected_rows','account_id',ctl.account_id,'revision',ctl.revision,
    'from',ctl.controls->'from','to',ctl.controls->'to','source_kind',coalesce(ctl.controls->>'source_kind','statement'),
    'coverage',CASE WHEN NOT ctl.controls ? 'expected_rows' THEN 'unknown' WHEN count(*)=(ctl.controls->>'expected_rows')::int THEN 'expected_count_received'
      WHEN count(*)<(ctl.controls->>'expected_rows')::int THEN 'short' ELSE 'extra_rows' END,
    'reference_formats',(SELECT coalesce(jsonb_agg(jsonb_build_object('provider',f.provider,'prefix',f.prefix,'revision',f.revision) ORDER BY f.prefix),'[]')
       FROM finance_reference_formats f WHERE (f.book_id,f.source_id,f.account_id)=(b,source.id,ctl.account_id))) INTO period_result FROM finance_statement_rows WHERE book_id=b AND document_id=source.id
    AND account_id=ctl.account_id AND (NOT ctl.controls ? 'from' OR financial_date BETWEEN (ctl.controls->>'from')::date AND (ctl.controls->>'to')::date);
   IF op='reconciliation.verify' AND coalesce(ctl.controls->>'source_kind','statement')='statement' AND ctl.controls ?& ARRAY['from','to'] THEN
    period_result:=period_result||finance_before_workspace((SELECT organization_id FROM finance_books WHERE id=b),(SELECT owner_id FROM finance_books WHERE id=b),
     'statements.period',ctl.controls||jsonb_build_object('book_id',b,'account_id',ctl.account_id,'source_id',source.id));
   END IF;
   checks:=checks||jsonb_build_array(period_result);
  END LOOP;
  result:=result||jsonb_build_array(jsonb_build_object('source_id',source.id,'label',source.label,'processing',rowinfo,'controls',checks,
   'coverage',CASE WHEN checks='[]' THEN 'unknown' WHEN (rowinfo->>'received')::bigint=0 THEN 'no_rows_received' ELSE 'see_account_controls' END));
 END LOOP;
 SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY created_at DESC,id),'[]') INTO latest FROM
 (SELECT id,revision,created_at,finance_recon_totals(b,id) totals FROM finance_recon_plans WHERE book_id=b AND session_id=s ORDER BY created_at DESC,id LIMIT 10)x;
 SELECT jsonb_build_object('staged_rows',count(*),'unresolved',count(*) FILTER(WHERE w.work_status IN ('pending','failed','needs_review')),
 'posted',count(*) FILTER(WHERE w.work_status='posted'),'matched',count(*) FILTER(WHERE w.work_status='matched'),'historical_links',count(*) FILTER(WHERE w.work_status='linked'),
 'excluded',count(*) FILTER(WHERE w.work_status='excluded' AND cp.purchase_id IS NULL),
 'merchant_purchases_awaiting_settlement',count(*) FILTER(WHERE cp.purchase_id IS NOT NULL AND cp.transfer_id IS NULL),
 'merchant_purchases_settled',count(*) FILTER(WHERE cp.transfer_id IS NOT NULL),
 'attached_sources',(SELECT count(*) FROM finance_session_sources WHERE book_id=b AND session_id=s),
 'declared_controls',(SELECT count(*) FROM finance_recon_controls WHERE book_id=b AND session_id=s))
 INTO overall FROM finance_statement_rows w JOIN finance_session_sources ss ON (ss.book_id,ss.source_id)=(w.book_id,w.document_id)
 LEFT JOIN finance_card_purchases cp ON (cp.book_id,cp.merchant_source,cp.source_ref)=(w.book_id,w.document_id,w.source_ref)
 WHERE ss.book_id=b AND ss.session_id=s;
 IF op='reconciliation.verify' THEN
    trial:=finance_trial_balance(b,current_date)-'accounts';
    SELECT jsonb_build_object('repeated_identities',count(*),'identities_with_conflicting_movements',count(*) FILTER(WHERE facts>1),
      'identities_linked_to_multiple_entries',count(*) FILTER(WHERE entries>1)) INTO dupes FROM
    (SELECT w.account_id,finance_recon_identity(w.document_id,w.source_ref,f.provider,f.prefix),count(DISTINCT (w.financial_date,w.signed_minor)) facts,
      count(DISTINCT w.entry_id) entries FROM finance_statement_rows w JOIN finance_session_sources ss ON (ss.book_id,ss.source_id)=(w.book_id,w.document_id)
      LEFT JOIN LATERAL(SELECT provider,prefix FROM finance_reference_formats WHERE (book_id,source_id,account_id)=(w.book_id,w.document_id,w.account_id)
       AND starts_with(w.source_ref,prefix) ORDER BY length(prefix) DESC LIMIT 1)f ON true
      WHERE ss.book_id=b AND ss.session_id=s GROUP BY 1,2 HAVING count(*)>1)g;
 END IF;
 RETURN jsonb_strip_nulls(jsonb_build_object('session_id',s,'sources',result,'latest_plans',latest,'processing',overall,'identity_checks',dupes,'trial_balance',trial));
END $$;

ALTER FUNCTION finance_apply(text,text,text,jsonb) RENAME TO finance_before_workspace;
CREATE FUNCTION finance_apply(org text,actor text,op text,args jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE b uuid:=(args->>'book_id')::uuid; s uuid:=(args->>'session_id')::uuid; pid uuid:=(args->>'plan_id')::uuid;
 sid uuid:=(args->>'source_id')::uuid; a uuid:=(args->>'account_id')::uuid; rid uuid:=(args->>'row_id')::uuid;
 p finance_recon_plans%ROWTYPE; r finance_recon_controls%ROWTYPE; fmt finance_reference_formats%ROWTYPE;
 ids uuid[]; result jsonb; data jsonb; rows0 jsonb; csv text; reason text:=btrim(args->>'reason');
BEGIN
 IF op='guide.get' THEN
  result:=finance_before_workspace(org,actor,op,args);
  RETURN result||jsonb_build_object('guide',(result->>'guide')||' For reconstruction resume with reconciliation.summary. Attach sources to an import session. reconciliation.configure declares expected counts, dates and balances; a reviewed provider/prefix convention identifies equivalent original references on one account. Analyze once with reconciliation.analyze; this persists a plan and makes no ledger changes. reconciliation.review returns fixed groups, reasons and counts; pass group_key or row_id for evidence. Use reconciliation.decide to record exceptions or group decisions at expected_revision. reconciliation.apply approves ready decisions for that revision in bounded pages of up to 500; recover an interrupted call with exactly its key and arguments. Use a new key for the next page, inspect stale/failed rows, reanalyze changed evidence. reconciliation.verify compares statement controls and ledger balances. reconciliation.export pages JSON or CSV. Never infer identity from an amount and date.');
 END IF;
 IF op NOT LIKE 'reconciliation.%' THEN RETURN finance_before_workspace(org,actor,op,args); END IF;
 IF NOT EXISTS(SELECT FROM finance_books WHERE id=b AND owner_id=actor AND organization_id=org) THEN RAISE NO_DATA_FOUND; END IF;
 IF pid IS NOT NULL THEN
  SELECT * INTO STRICT p FROM finance_recon_plans WHERE book_id=b AND id=pid;
  s:=p.session_id;
 END IF;
 IF op='reconciliation.configure' AND args ? 'name' THEN
  IF s IS NOT NULL OR nullif(btrim(args->>'name'),'') IS NULL THEN RAISE EXCEPTION 'select a session by name or ID'; END IF;
  INSERT INTO finance_import_sessions(book_id,name) VALUES(b,btrim(args->>'name')) ON CONFLICT DO NOTHING;
  SELECT id INTO STRICT s FROM finance_import_sessions WHERE book_id=b AND name=btrim(args->>'name');
 END IF;
 IF NOT EXISTS(SELECT FROM finance_import_sessions WHERE book_id=b AND id=s) THEN RAISE NO_DATA_FOUND; END IF;
 IF op='reconciliation.configure' THEN
  IF nullif(reason,'') IS NULL OR nullif(btrim(args->>'source_label'),'') IS NULL OR NOT EXISTS(SELECT FROM finance_accounts WHERE book_id=b AND id=a)
   THEN RAISE EXCEPTION 'valid source, account and evidence required'; END IF;
  IF (args ? 'from')<>(args ? 'to') OR (args->>'from')::date>(args->>'to')::date OR (args ? 'provider')<>(args ? 'prefix') THEN RAISE EXCEPTION 'incomplete controls or reference convention'; END IF;
  sid:=finance_resolve_source(b,args->>'source_label');
  INSERT INTO finance_session_sources VALUES(b,s,sid) ON CONFLICT DO NOTHING;
  SELECT * INTO r FROM finance_recon_controls WHERE book_id=b AND session_id=s AND source_id=sid AND account_id=a;
  IF coalesce(r.revision,0)<>(args->>'expected_version')::bigint THEN RAISE EXCEPTION 'controls changed' USING ERRCODE='40001'; END IF;
  data:=coalesce(r.controls,'{}'::jsonb)||(args-ARRAY['book_id','session_id','name','account_id','source_label','expected_version','reason','provider','prefix','format_revision']);
  INSERT INTO finance_recon_controls VALUES(b,s,sid,a,coalesce(r.revision,0)+1,data)
  ON CONFLICT(book_id,session_id,source_id,account_id) DO UPDATE SET revision=excluded.revision,controls=excluded.controls;
  IF args ? 'provider' THEN
   SELECT * INTO fmt FROM finance_reference_formats WHERE book_id=b AND source_id=sid AND account_id=a AND prefix=args->>'prefix';
   IF coalesce(fmt.revision,0)<>coalesce((args->>'format_revision')::bigint,0) THEN RAISE EXCEPTION 'reference convention changed' USING ERRCODE='40001'; END IF;
   IF nullif(btrim(args->>'provider'),'') IS NULL OR nullif(args->>'prefix','') IS NULL THEN RAISE EXCEPTION 'empty convention'; END IF;
   INSERT INTO finance_reference_formats VALUES(b,sid,a,args->>'provider',args->>'prefix',1)
   ON CONFLICT(book_id,source_id,account_id,prefix) DO UPDATE SET revision=finance_reference_formats.revision+1,provider=excluded.provider,prefix=excluded.prefix
   WHERE (finance_reference_formats.provider,finance_reference_formats.prefix) IS DISTINCT FROM (excluded.provider,excluded.prefix);
  END IF;
  INSERT INTO finance_organization_events(book_id,actor,object_id,operation,details) SELECT b,actor,sid,op,args||jsonb_build_object('session_id',s,'prior_controls',r.controls,
   'format_revision',(SELECT revision FROM finance_reference_formats WHERE book_id=b AND account_id=a AND source_id=sid AND prefix=args->>'prefix'));
  RETURN jsonb_build_object('session_id',s,'source_id',sid,'revision',coalesce(r.revision,0)+1);
 ELSIF op IN ('reconciliation.summary','reconciliation.verify') THEN RETURN finance_recon_report(b,s,op,args);
 ELSIF op='reconciliation.analyze' THEN
  IF (args->>'from')::date>(args->>'to')::date THEN RAISE EXCEPTION 'invalid period'; END IF;
  IF sid IS NOT NULL AND NOT EXISTS(SELECT FROM finance_session_sources WHERE book_id=b AND session_id=s AND source_id=sid) THEN RAISE NO_DATA_FOUND; END IF;
  IF a IS NOT NULL AND NOT EXISTS(SELECT FROM finance_accounts WHERE book_id=b AND id=a) THEN RAISE NO_DATA_FOUND; END IF;
  SELECT array_agg(id ORDER BY id) INTO ids FROM finance_statement_rows w WHERE book_id=b AND work_status IN ('pending','failed','needs_review') AND entry_id IS NULL
  AND EXISTS(SELECT FROM finance_session_sources ss WHERE ss.book_id=b AND ss.session_id=s AND ss.source_id=w.document_id)
  AND (sid IS NULL OR w.document_id=sid) AND (a IS NULL OR w.account_id=a)
  AND (NOT args ? 'from' OR w.financial_date>=(args->>'from')::date) AND (NOT args ? 'to' OR w.financial_date<=(args->>'to')::date);
  IF args ? 'previous_plan_id' AND NOT EXISTS(SELECT FROM finance_recon_plans WHERE book_id=b AND session_id=s AND id=(args->>'previous_plan_id')::uuid)
   THEN RAISE NO_DATA_FOUND; END IF;
  INSERT INTO finance_recon_plans(book_id,session_id,scope,actor) VALUES(b,s,args,actor) RETURNING id INTO pid;
  INSERT INTO finance_recon_items(book_id,plan_id,row_id,evidence,proposal,group_key,decision,status)
  SELECT b,pid,row_id,e,proposal,finance_review_token(jsonb_build_array(e->'source_id',e->'account_id',e->'merchant',e->'currency',proposal,
   sign((e->>'amount_minor')::bigint),e#>'{classification,category}')),
   CASE proposal WHEN 'reference_match' THEN jsonb_build_object('action','match','target',e#>'{candidates,0}','reason','Corroborated source identity')
   WHEN 'rule_post' THEN jsonb_build_object('action','post','category_version',finance_recon_category(b,(e->>'amount_minor')::bigint,e#>>'{classification,category}'),'posting',jsonb_build_object('category',e#>'{classification,category}','review_token',e#>'{valuation,review_token}'))
   ELSE jsonb_build_object('action','defer','reason',proposal) END,
   CASE WHEN proposal IN ('reference_match','rule_post') THEN 'ready' ELSE 'exception' END
  FROM (SELECT row_id,evidence e,finance_recon_proposal(evidence) proposal FROM finance_recon_evidence(b,ids))x;
  IF args ? 'previous_plan_id' THEN
   WITH copied AS (UPDATE finance_recon_items fresh SET decision=old.decision,status=old.status
    FROM finance_recon_items old WHERE fresh.book_id=b AND fresh.plan_id=pid AND old.book_id=b AND old.plan_id=(args->>'previous_plan_id')::uuid
     AND old.row_id=fresh.row_id AND old.status IN ('ready','exception') AND old.evidence=fresh.evidence
     AND EXISTS(SELECT FROM finance_recon_history h WHERE h.book_id=b AND h.plan_id=old.plan_id AND h.row_id=old.row_id AND h.event IN ('decision','inherited'))
    RETURNING fresh.row_id,fresh.decision)
   INSERT INTO finance_recon_history(book_id,plan_id,row_id,revision,actor,event,detail)
    SELECT b,pid,row_id,1,actor,'inherited',jsonb_build_object('previous_plan_id',args->'previous_plan_id','decision',decision) FROM copied;
  END IF;
  RETURN jsonb_build_object('plan_id',pid,'revision',1,'totals',finance_recon_totals(b,pid));
 ELSIF op IN ('reconciliation.decide','reconciliation.apply') THEN
  IF p.revision IS DISTINCT FROM (args->>'expected_revision')::bigint THEN RAISE EXCEPTION 'plan revision changed' USING ERRCODE='40001'; END IF;
  IF op='reconciliation.decide' THEN RETURN finance_recon_decide(org,actor,b,p,args); END IF;
  RETURN finance_recon_apply(org,actor,b,p);
 END IF;
 IF op='reconciliation.review' AND rid IS NULL AND NOT args ? 'group_key' THEN
  RETURN jsonb_build_object('plan_id',pid,'revision',p.revision,'scope',p.scope,'totals',finance_recon_totals(b,pid),'groups',finance_recon_groups(b,pid,args->>'after_group'));
 END IF;
 WITH page AS (SELECT to_jsonb(x) doc,x.row_id FROM
  (SELECT i.row_id,i.group_key,i.proposal,i.evidence,i.decision,i.status,i.outcome FROM finance_recon_items i
  WHERE book_id=b AND plan_id=pid AND (rid IS NULL OR i.row_id=rid) AND (NOT args ? 'group_key' OR i.group_key=args->>'group_key')
   AND (NOT args ? 'after_id' OR i.row_id>(args->>'after_id')::uuid) ORDER BY row_id LIMIT 25)x), sized AS (
 SELECT doc,row_id,row_number() OVER w n,sum(octet_length(doc::text)) OVER w bytes FROM page WINDOW w AS (ORDER BY row_id))
 SELECT coalesce(jsonb_agg(doc ORDER BY row_id),'[]') INTO rows0 FROM sized WHERE n=1 OR bytes<=240000;
 IF op='reconciliation.export' AND args->>'format'='csv' THEN
  SELECT 'row_id,source_ref,date,currency,amount_minor,proposal,status,evidence,decision,outcome'||chr(10)||coalesce(string_agg(
   concat_ws(',',x->>'row_id',finance_recon_csv_cell(x#>>'{evidence,source_ref}'),x#>>'{evidence,date}',x#>>'{evidence,currency}',x#>>'{evidence,amount_minor}',
   x->>'proposal',x->>'status',finance_recon_csv_cell((x->'evidence')::text),finance_recon_csv_cell((x->'decision')::text),finance_recon_csv_cell((x->'outcome')::text)),chr(10) ORDER BY x->>'row_id'),'')
  INTO csv FROM jsonb_array_elements(rows0)x;
  RETURN jsonb_build_object('csv',csv,'after_id',rows0->-1->'row_id','revision',p.revision);
 END IF;
 result:=jsonb_build_object('plan_id',pid,'revision',p.revision,'rows',rows0,'after_id',rows0->-1->'row_id');
 IF rid IS NOT NULL THEN
   SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY sequence DESC),'[]') INTO data FROM
   (SELECT sequence,revision,h.actor,event,detail,at_time FROM finance_recon_history h WHERE book_id=b AND plan_id=pid AND row_id=rid
    AND (NOT args ? 'before_sequence' OR sequence<(args->>'before_sequence')::bigint) ORDER BY sequence DESC LIMIT 10)x;
   result:=result||jsonb_build_object('history',data);
 END IF;
 RETURN result;
END $$;
REVOKE ALL ON FUNCTION finance_recon_category(uuid,bigint,text),finance_apply(text,text,text,jsonb),finance_recon_totals(uuid,uuid),finance_recon_decide(text,text,uuid,finance_recon_plans,jsonb),
 finance_recon_apply(text,text,uuid,finance_recon_plans),finance_recon_groups(uuid,uuid,text),finance_recon_csv_cell(text),finance_recon_report(uuid,uuid,text,jsonb) FROM PUBLIC;
