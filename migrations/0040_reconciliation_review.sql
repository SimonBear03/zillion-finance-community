CREATE OR REPLACE FUNCTION finance_recon_evidence(b uuid,ids uuid[]) RETURNS TABLE(row_id uuid,evidence jsonb)
LANGUAGE sql STABLE SET jit=off AS $$
 WITH observations AS MATERIALIZED (
  SELECT r.*,a.currency,finance_recon_identity(r.document_id,r.source_ref,f.provider,f.prefix) identity_key,
   f.revision format_revision,coalesce(m.canonical,lower(btrim(coalesce(r.merchant,r.description)))) merchant_key
  FROM finance_statement_rows r JOIN finance_accounts a ON (a.book_id,a.id)=(r.book_id,r.account_id)
  LEFT JOIN LATERAL (SELECT provider,prefix,revision FROM finance_reference_formats
   WHERE (book_id,source_id,account_id)=(r.book_id,r.document_id,r.account_id) AND starts_with(r.source_ref,prefix)
   ORDER BY length(prefix) DESC LIMIT 1) f ON true
  LEFT JOIN finance_merchant_aliases m ON m.book_id=b AND m.spelling=lower(btrim(coalesce(r.merchant,r.description)))
  WHERE r.book_id=b
 ), selected AS MATERIALIZED (SELECT * FROM observations WHERE id=ANY(ids)),
 movements AS MATERIALIZED (
  SELECT p.account_id,p.entry_id,p.financial_date,p.currency,sum(p.signed_minor) amount,e.kind,e.memo,e.revision
  FROM finance_postings p JOIN finance_current_entries e USING(book_id,entry_id) WHERE p.book_id=b
  GROUP BY p.account_id,p.entry_id,p.financial_date,p.currency,e.kind,e.memo,e.revision
 ), related AS (
  SELECT id,jsonb_agg(jsonb_build_object('entry_id',entry_id,'account_id',account_id,'date',financial_date,
    'amount_minor',amount,'revision',revision,'reason',reason) ORDER BY n) hints
  FROM (
   SELECT s.id,m.*,CASE WHEN m.kind='expense' THEN 'possible_refund' ELSE 'possible_transfer' END reason,
     row_number() OVER(PARTITION BY s.id ORDER BY abs(s.financial_date-m.financial_date),m.entry_id,m.account_id) n
   FROM selected s JOIN movements m ON m.currency=s.currency AND m.financial_date BETWEEN s.financial_date-90 AND s.financial_date+3
   LEFT JOIN finance_merchant_aliases ma ON ma.book_id=b AND ma.spelling=lower(btrim(m.memo))
   WHERE (m.kind='expense' AND s.signed_minor>0 AND m.amount<=-s.signed_minor AND m.financial_date<=s.financial_date
     AND nullif(s.merchant_key,'')=coalesce(ma.canonical,lower(btrim(m.memo))))
   OR (m.kind IN ('transfer','credit_card_payment','repayment') AND m.account_id<>s.account_id
     AND m.amount=-s.signed_minor AND m.financial_date>=s.financial_date-3)
  ) hits WHERE n<=8 GROUP BY id
 ), refs AS MATERIALIZED (
  SELECT account_id,entry_id,identity_key,document_id,source_ref FROM observations WHERE entry_id IS NOT NULL
  UNION SELECT o.account_id,p.entry_id,o.identity_key,o.document_id,o.source_ref FROM observations o JOIN finance_active_parts p ON p.book_id=b AND p.row_id=o.id
  UNION SELECT coalesce(w.account_id,j.account_id),i.entry_id,finance_recon_identity(i.source_id,i.source_ref,f.provider,f.prefix),i.source_id,i.source_ref
   FROM finance_reviewed_instructions i JOIN finance_current_entries j USING(book_id,entry_id) LEFT JOIN finance_statement_rows w ON w.book_id=b AND w.id=(i.payload->>'row_id')::uuid
   LEFT JOIN LATERAL (SELECT provider,prefix FROM finance_reference_formats
    WHERE (book_id,source_id,account_id)=(i.book_id,i.source_id,coalesce(w.account_id,j.account_id)) AND starts_with(i.source_ref,prefix) ORDER BY length(prefix) DESC LIMIT 1)f ON true WHERE i.book_id=b
 ), matches AS (
  SELECT s.id,m.entry_id,false reference_match,NULL::jsonb reference FROM selected s JOIN movements m ON m.account_id=s.account_id
   AND m.amount=s.signed_minor AND m.financial_date BETWEEN s.financial_date-3 AND s.financial_date+3
  UNION ALL SELECT s.id,r.entry_id,true,jsonb_build_object('source_id',r.document_id,'source_ref',r.source_ref) FROM selected s JOIN refs r ON r.account_id=s.account_id AND r.identity_key=s.identity_key
 ), ranked AS (
  SELECT u.*,m.revision,m.kind,m.financial_date,m.amount,m.memo,row_number() OVER(PARTITION BY u.id ORDER BY u.strong DESC,u.entry_id) n
  FROM (SELECT id,entry_id,bool_or(reference_match) strong,min(reference::text)::jsonb reference FROM matches GROUP BY id,entry_id)u JOIN selected s ON s.id=u.id
  JOIN movements m ON m.entry_id=u.entry_id AND m.account_id=s.account_id
 ), candidates AS (
  SELECT id,count(*) total,jsonb_agg(jsonb_build_object('entry_id',entry_id,'revision',revision,'kind',kind,'date',financial_date,
   'amount_minor',amount,'memo',memo,'reference_match',strong,'supporting_reference',reference) ORDER BY n) FILTER(WHERE n<=8) examples FROM ranked GROUP BY id
 ), peer_pairs AS (
  SELECT s.id,o.id peer_id FROM selected s JOIN observations o ON o.account_id=s.account_id AND o.identity_key=s.identity_key AND o.id<>s.id
  UNION
  SELECT s.id,o.id FROM selected s JOIN observations o ON o.currency=s.currency AND abs(o.signed_minor)=abs(s.signed_minor)
   AND o.financial_date BETWEEN s.financial_date-3 AND s.financial_date+3 AND o.id<>s.id AND
   ((o.signed_minor=s.signed_minor AND (o.account_id=s.account_id OR o.merchant_key=s.merchant_key))
    OR (o.signed_minor=-s.signed_minor AND (o.account_id<>s.account_id OR o.merchant_key=s.merchant_key)))
 ), peer_hits AS (
  SELECT s.id,o.id peer_id,o.entry_id,o.work_status,o.document_id,o.source_ref,o.signed_minor,o.financial_date,
   CASE WHEN s.account_id=o.account_id AND s.identity_key=o.identity_key THEN 'shared_reference'
   WHEN o.signed_minor=-s.signed_minor AND o.account_id<>s.account_id THEN 'possible_transfer'
   WHEN o.signed_minor=-s.signed_minor THEN 'possible_refund' ELSE 'similar_payment' END reason
  FROM peer_pairs k JOIN selected s ON s.id=k.id JOIN observations o ON o.id=k.peer_id
 ), peers AS (
  SELECT id,count(*) total,bool_or(reason='shared_reference' AND own_source=document_id) repeated,bool_or(reason='shared_reference' AND (signed_minor<>own_amount OR financial_date<>own_date)) conflicting,
   jsonb_agg(jsonb_build_object('row_id',peer_id,'source_id',document_id,'source_ref',source_ref,'entry_id',entry_id,'reason',reason,
    'amount_minor',signed_minor,'date',financial_date,'status',work_status) ORDER BY n) FILTER(WHERE n<=8) examples
  FROM (SELECT h.*,s.signed_minor own_amount,s.financial_date own_date,s.document_id own_source,row_number() OVER(PARTITION BY h.id ORDER BY (reason='shared_reference') DESC,peer_id) n
   FROM peer_hits h JOIN selected s ON s.id=h.id)x GROUP BY id
 )
 SELECT s.id,CASE WHEN rel.hints IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('related_movements',rel.hints) END || jsonb_build_object('source_id',s.document_id,'source_ref',s.source_ref,'identity',s.identity_key,'format_revision',s.format_revision,
 'account_id',s.account_id,'date',s.financial_date,'currency',s.currency,'amount_minor',s.signed_minor,'merchant',s.merchant_key,'description',s.description,
 'row_revision',s.match_revision,'disposition',s.work_status,'entry_id',s.entry_id,
 'classification',finance_classify(b,s.account_id,s.description,s.merchant,CASE WHEN s.signed_minor>0 THEN 'income' ELSE 'expense' END),
 'staged_classification',s.suggestion,'valuation',finance_row_value(b,r,'{}'),
 'candidate_count',coalesce(c.total,0),'candidates',coalesce(c.examples,'[]'),'peer_count',coalesce(h.total,0),
 'peers',coalesce(h.examples,'[]'),'reference_conflict',coalesce(h.conflicting,false),'repeated_in_source',coalesce(h.repeated,false),
 'pending_card',EXISTS(SELECT FROM finance_card_purchases p WHERE p.book_id=b AND p.funding_id=s.account_id AND p.transfer_id IS NULL
  AND s.signed_minor<0 AND (p.recognition->>'date')::date<=s.financial_date))
 FROM selected s JOIN finance_statement_rows r ON r.book_id=b AND r.id=s.id LEFT JOIN related rel ON rel.id=s.id LEFT JOIN candidates c ON c.id=s.id LEFT JOIN peers h ON h.id=s.id
$$;

CREATE OR REPLACE FUNCTION finance_recon_proposal(e jsonb) RETURNS text LANGUAGE sql IMMUTABLE AS $$
 SELECT CASE
 WHEN (e->>'reference_conflict')::boolean THEN 'reference_conflict'
 WHEN (e->>'repeated_in_source')::boolean THEN 'duplicate_observation'
 WHEN (e->>'candidate_count')::int=1 AND (e#>>'{candidates,0,reference_match}')::boolean AND e#>'{candidates,0,amount_minor}'=e->'amount_minor'
 AND e#>'{candidates,0,date}'=e->'date' THEN 'reference_match'
 WHEN (e->>'candidate_count')::int>0 THEN 'review_candidates'
 WHEN (e->>'peer_count')::int>0 THEN 'review_related_rows'
 WHEN (e->>'pending_card')::boolean THEN 'pending_settlement'
 WHEN e#>>'{valuation,basis}'='valuation_required' THEN 'valuation_required'
 WHEN e ? 'related_movements' THEN 'review_related_movements'
 WHEN e->'classification'=e->'staged_classification' AND NOT (e#>>'{classification,conflict}')::boolean
 AND e#>>'{classification,category}' IS NOT NULL THEN 'rule_post'
 ELSE 'review_classification' END
$$;
CREATE OR REPLACE FUNCTION finance_recon_totals(b uuid,p uuid) RETURNS jsonb LANGUAGE sql STABLE AS $$
 SELECT jsonb_build_object('exception_counts',(SELECT coalesce(jsonb_object_agg(proposal,n),'{}') FROM
 (SELECT proposal,count(*) n FROM finance_recon_items WHERE book_id=b AND plan_id=p AND status='exception' GROUP BY proposal) reasons),
 'rows',count(*),'ready',count(*) FILTER(WHERE status='ready'),'exceptions',count(*) FILTER(WHERE status='exception'),
 'applied',count(*) FILTER(WHERE status='applied'),'stale',count(*) FILTER(WHERE status='stale'),'failed',count(*) FILTER(WHERE status='failed'),
 'linked',count(*) FILTER(WHERE outcome->>'status'='matched'),'posted',count(*) FILTER(WHERE outcome->>'status'='posted'),
 'excluded',count(*) FILTER(WHERE outcome->>'status'='excluded'),'settled',count(*) FILTER(WHERE outcome->>'status'='settled'),'recognized',count(*) FILTER(WHERE outcome->>'status'='recognized')) FROM finance_recon_items WHERE book_id=b AND plan_id=p
$$;

CREATE OR REPLACE FUNCTION finance_recon_decide(org text,actor text,b uuid,p finance_recon_plans,args jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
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
    IF item.evidence ? 'related_movements' OR item.evidence->>'pending_card'='true' OR (item.evidence->>'candidate_count')::int>0 OR (item.evidence->>'peer_count')::int>0 THEN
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
    IF (item.evidence ? 'related_movements' OR (item.evidence->>'candidate_count')::int>0 OR (item.evidence->>'peer_count')::int>0)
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

CREATE OR REPLACE FUNCTION finance_recon_groups(b uuid,p uuid,cursor_key text) RETURNS jsonb LANGUAGE sql STABLE AS $$
 SELECT coalesce(jsonb_agg(to_jsonb(q) ORDER BY group_key),'[]') FROM
 (SELECT group_key,min(proposal) proposal,min(evidence->>'account_id') account_id,min(evidence->>'source_id') source_id,
 min(evidence->>'date') first_date,max(evidence->>'date') last_date,sum((evidence->>'amount_minor')::numeric)::text signed_minor,
 min(evidence->>'merchant') merchant,min(evidence->>'currency') currency,count(*) rows,
 count(*) FILTER(WHERE status='ready') ready,count(*) FILTER(WHERE status='exception') exceptions,count(*) FILTER(WHERE status='applied') applied,
 count(*) FILTER(WHERE status IN ('stale','failed')) revisit,
 count(*) FILTER(WHERE status='ready' AND decision->>'action' IN('post','journal')) proposed_entries,
 count(*) FILTER(WHERE status='ready' AND decision->>'action'='match') proposed_links
 FROM finance_recon_items WHERE book_id=b AND plan_id=p AND (cursor_key IS NULL OR group_key>cursor_key) GROUP BY group_key ORDER BY group_key LIMIT 50)q
$$;

CREATE OR REPLACE FUNCTION finance_recon_report(b uuid,s uuid,op text,args jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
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
      count(DISTINCT coalesce(w.entry_id,part.entry_id)) entries FROM finance_statement_rows w JOIN finance_session_sources ss ON (ss.book_id,ss.source_id)=(w.book_id,w.document_id)
      LEFT JOIN finance_active_parts part ON part.book_id=w.book_id AND part.row_id=w.id
      LEFT JOIN LATERAL(SELECT provider,prefix FROM finance_reference_formats WHERE (book_id,source_id,account_id)=(w.book_id,w.document_id,w.account_id)
       AND starts_with(w.source_ref,prefix) ORDER BY length(prefix) DESC LIMIT 1)f ON true
      WHERE ss.book_id=b AND ss.session_id=s GROUP BY 1,2 HAVING count(DISTINCT w.id)>1)g;
 END IF;
 RETURN jsonb_strip_nulls(jsonb_build_object('session_id',s,'sources',result,'latest_plans',latest,'processing',overall,'identity_checks',dupes,'trial_balance',trial));
END $$;
