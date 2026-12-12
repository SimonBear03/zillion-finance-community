SET ROLE finance_app;
CREATE FUNCTION pg_temp.recon(op text,args jsonb) RETURNS jsonb LANGUAGE sql AS $$
 SELECT finance_apply('org:recon','acct:owner',$1,$2)
$$;
DO $$
DECLARE b uuid;a uuid;s uuid;sid uuid;sid2 uuid; origin uuid; e uuid; r uuid; p uuid; review jsonb; res jsonb; d jsonb;
 scope jsonb; plan jsonb; ctl jsonb; decisions jsonb; before_trial jsonb; group0 text; dup uuid; stale_id uuid; i int;
BEGIN
 b:=(pg_temp.recon('books.create','{"name":"Workspace fixture","currency":"CNY","timezone":"UTC"}')->>'book_id')::uuid;
 scope:=jsonb_build_object('book_id',b);
 a:=(pg_temp.recon('accounts.create',scope||'{"name":"Card","account_kind":"credit","currency":"CNY"}')->>'account_id')::uuid;
 sid:=finance_resolve_source(b,'Fixture UOB October'); origin:=finance_resolve_source(b,'Previous UOB extraction');
 s:=(pg_temp.recon('imports.attach',scope||jsonb_build_object('source_id',sid,'name','Synthetic reconstruction'))->>'session_id')::uuid;
 ctl:=scope||jsonb_build_object('session_id',s,'account_id',a,'expected_version',0,'provider','uob-fixture','reason','Reviewed fixture provider format');
 PERFORM pg_temp.recon('reconciliation.configure',ctl||'{"source_label":"Previous UOB extraction","prefix":"uob:"}');
 PERFORM pg_temp.recon('reconciliation.configure',ctl||'{"source_label":"Fixture UOB October","prefix":"uob-sg-6357:","from":"2025-10-01","to":"2025-10-31","expected_rows":39,"opening_minor":0,"closing_minor":-39780}');
 PERFORM pg_temp.recon('reconciliation.configure',ctl||'{"source_label":"Fixture UOB October","prefix":"secondary:","expected_version":1}');
 ASSERT (SELECT controls->>'expected_rows'='39' FROM finance_recon_controls WHERE book_id=b AND session_id=s AND source_id=sid AND account_id=a);
 FOR i IN 1..39 LOOP
  d:=jsonb_build_object('account_id',a,'date','2025-10-22','amount_minor',1000+i,'kind','expense','category','Dining',
    'memo','Amap','source_label','Previous UOB extraction','source_ref','uob:'||i);
  review:=finance_review_instruction('org:recon','acct:owner',b,d,true);
  res:=finance_review_instruction('org:recon','acct:owner',b,d||jsonb_build_object('review_token',review->'review_token'),false);
  ASSERT res->>'status'='posted',res::text;
 END LOOP;
 SELECT jsonb_agg(jsonb_build_object('date','2025-10-22','amount_minor',-(1000+n),'merchant','Amap','memo','Amap','source_ref','uob-sg-6357:'||n)) INTO decisions FROM generate_series(1,39)n;
 PERFORM pg_temp.recon('statements.stage_batch',scope||jsonb_build_object('source_label','Fixture UOB October','account_id',a,'merchant_rows',decisions));
 before_trial:=finance_trial_balance(b,'2025-10-31');
 res:=pg_temp.recon('reconciliation.analyze',scope||jsonb_build_object('session_id',s,'source_id',sid));
 ASSERT res#>>'{totals,ready}'='39',res::text;
 p:=(res->>'plan_id')::uuid; plan:=scope||jsonb_build_object('plan_id',p);
 review:=pg_temp.recon('reconciliation.review',plan);
 ASSERT review#>>'{groups,0,signed_minor}'='-39780' AND review#>>'{groups,0,account_id}'=a::text AND review#>>'{groups,0,first_date}'='2025-10-22';
 ASSERT review#>>'{groups,0,proposed_links}'='39' AND review#>>'{groups,0,proposed_entries}'='0',review::text;
 group0:=review#>>'{groups,0,group_key}';
 ASSERT jsonb_array_length(pg_temp.recon('reconciliation.review',plan||jsonb_build_object('group_key',group0))->'rows')=25;
 -- A later unrelated row is outside the approved membership.
 PERFORM pg_temp.recon('statements.stage_batch',scope||jsonb_build_object('source_label','Fixture UOB October','account_id',a,'merchant_rows',
 '[{"source_ref":"next","date":"2025-11-01","amount_minor":-9999,"memo":"New row"}]'::jsonb));
 res:=pg_temp.recon('reconciliation.apply',plan||'{"expected_revision":1}');
 ASSERT res#>>'{totals,linked}'='39' AND res#>>'{totals,posted}'='0',res::text;
 ASSERT pg_temp.recon('reconciliation.apply',plan||'{"expected_revision":1}')->>'processed'='0';
 ASSERT finance_trial_balance(b,'2025-10-31')=before_trial;
 res:=pg_temp.recon('reconciliation.verify',scope||jsonb_build_object('session_id',s));
 ASSERT EXISTS(SELECT FROM jsonb_array_elements(res->'sources') x WHERE x->>'source_id'=sid::text AND x#>>'{controls,0,verified}'='true'),res::text;
 ASSERT (SELECT count(*)=39 FROM finance_current_entries WHERE book_id=b);
 BEGIN
  PERFORM finance_apply('org:recon','acct:other','reconciliation.export',plan);
  RAISE EXCEPTION 'unauthorized disclosure';
 EXCEPTION WHEN no_data_found THEN NULL; END;
 -- Same date/amount alone remains ambiguous. Even a unique weak candidate needs review.
 sid2:=finance_resolve_source(b,'Wallet');
 PERFORM pg_temp.recon('imports.attach',scope||jsonb_build_object('source_id',sid2,'name','Synthetic reconstruction'));
 res:=pg_temp.recon('statements.stage_batch',scope||jsonb_build_object('source_label','Wallet','account_id',a,'merchant_rows',
 '[{"source_ref":"wallet:1","date":"2025-10-22","amount_minor":-1001,"memo":"different purpose"}]'::jsonb));
 r:=(res#>>'{outcomes,0,row_id}')::uuid;
 res:=pg_temp.recon('reconciliation.analyze',scope||jsonb_build_object('session_id',s,'source_id',sid2));
 plan:=scope||jsonb_build_object('plan_id',res->'plan_id');
 ASSERT res#>>'{totals,exceptions}'='1';
 review:=pg_temp.recon('reconciliation.review',plan||jsonb_build_object('row_id',r));
 e:=(review#>>'{rows,0,evidence,candidates,0,entry_id}')::uuid;
 res:=pg_temp.recon('reconciliation.decide',plan||jsonb_build_object('row_id',r,'expected_revision',1,'resolution','match','entry_id',e,'reason','Independent fixture order evidence'));
 ASSERT res->>'revision'='2';
 BEGIN
  PERFORM pg_temp.recon('reconciliation.apply',plan||'{"expected_revision":1}');
  RAISE EXCEPTION 'stale revision accepted';
 EXCEPTION WHEN serialization_failure THEN NULL; END;
 PERFORM pg_temp.recon('entries.edit_metadata',scope||jsonb_build_object('entry_id',e,'expected_revision',1,'memo','Updated evidence'));
 res:=pg_temp.recon('reconciliation.apply',plan||'{"expected_revision":2}');
 ASSERT res#>>'{totals,stale}'='1' AND res#>>'{totals,linked}'='0',res::text;
 ASSERT pg_temp.recon('reconciliation.export',plan||'{"format":"csv"}')->>'csv' LIKE '%Updated%' OR
   pg_temp.recon('reconciliation.export',plan||'{"format":"csv"}')->>'csv' LIKE '%evidence_changed%';
 -- Newly classified rows need an evidenced decision; keep a log, never post a guessed category.
 res:=pg_temp.recon('reconciliation.analyze',scope||jsonb_build_object('session_id',s,'source_id',sid,'from','2025-11-01'));
 plan:=scope||jsonb_build_object('plan_id',res->'plan_id');
 group0:=pg_temp.recon('reconciliation.review',plan)#>>'{groups,0,group_key}';
 PERFORM pg_temp.recon('reconciliation.decide',plan||jsonb_build_object('group_key',group0,'resolution','post','expected_revision',1,'category','Dining','reason','Reviewed receipt'));
 d:=finance_recon_category(b,-1,'Dining');
 PERFORM pg_temp.recon('categories.rename',scope||jsonb_build_object('category_id',d->'category_id','expected_revision',d->'revision','name','Dining out'));
 res:=pg_temp.recon('reconciliation.apply',plan||'{"expected_revision":2}');
 ASSERT res#>>'{totals,stale}'='1' AND res#>>'{totals,posted}'='0',res::text;
 res:=pg_temp.recon('reconciliation.analyze',scope||jsonb_build_object('session_id',s,'source_id',sid,'from','2025-11-01'));
 plan:=scope||jsonb_build_object('plan_id',res->'plan_id');
 PERFORM pg_temp.recon('reconciliation.decide',plan||jsonb_build_object('group_key',group0,'resolution','post','expected_revision',1,'category','Dining out','reason','Reviewed renamed category'));
 res:=pg_temp.recon('reconciliation.apply',plan||'{"expected_revision":2}');
 ASSERT res#>>'{totals,posted}'='1',res::text;
 ASSERT (SELECT count(*)=40 FROM finance_current_entries WHERE book_id=b);
 res:=pg_temp.recon('statements.stage_batch',scope||jsonb_build_object('source_label','Wallet','account_id',a,'merchant_rows',
 '[{"source_ref":"wallet:credit","date":"2025-11-02","amount_minor":500,"merchant":"Amap","memo":"credit"}]'::jsonb));
 r:=(res#>>'{outcomes,0,row_id}')::uuid;
 res:=pg_temp.recon('reconciliation.analyze',scope||jsonb_build_object('session_id',s,'source_id',sid2,'from','2025-11-02'));
 ASSERT res#>>'{totals,exception_counts,review_related_movements}'='1',res::text;
 review:=pg_temp.recon('reconciliation.review',scope||jsonb_build_object('plan_id',res->'plan_id','row_id',r));
 ASSERT review#>>'{rows,0,evidence,related_movements,0,reason}'='possible_refund' AND jsonb_array_length(review#>'{rows,0,evidence,related_movements}')=8;
END $$;
RESET ROLE;

SET ROLE finance_app;
DO $$
DECLARE b uuid; a uuid; fx uuid; sid uuid; s uuid; rid uuid; pid uuid; args jsonb; base jsonb; d jsonb; result jsonb; plan jsonb; group0 text; started timestamptz; processed int;
BEGIN
 b:=(pg_temp.recon('books.create','{"name":"Synthetic archive","currency":"CNY","timezone":"UTC"}')->>'book_id')::uuid;
 base:=jsonb_build_object('book_id',b);
 a:=(pg_temp.recon('accounts.create',base||'{"name":"Local","currency":"CNY","account_kind":"bank"}')->>'account_id')::uuid;
 fx:=(pg_temp.recon('accounts.create',base||'{"name":"Other","currency":"SGD","account_kind":"credit"}')->>'account_id')::uuid;
 sid:=finance_resolve_source(b,'Bulk fixture');
 s:=(pg_temp.recon('imports.attach',base||jsonb_build_object('source_id',sid,'name','Archive'))->>'session_id')::uuid;
 args:=base||jsonb_build_object('session_id',s);
 INSERT INTO finance_statement_rows(book_id,account_id,document_id,source_ref,financial_date,signed_minor,description,work_status)
 SELECT b,a,sid,'fixture:'||n,date '2025-01-01'+(n%365),-n,'Synthetic merchant',
 CASE WHEN n<=3144 THEN 'excluded' ELSE 'pending' END FROM generate_series(1,4753)n;
 started:=clock_timestamp();
 result:=pg_temp.recon('reconciliation.analyze',args);
 ASSERT result#>>'{totals,rows}'='1609' AND result#>>'{totals,exceptions}'='1609',result::text;
 RAISE NOTICE 'Synthetic 4,753-row archive; 1,609 proposals analyzed in %',clock_timestamp()-started;
 plan:=base||jsonb_build_object('plan_id',result->'plan_id');
 group0:=pg_temp.recon('reconciliation.review',plan)#>>'{groups,0,group_key}';
 PERFORM pg_temp.recon('reconciliation.decide',plan||jsonb_build_object('group_key',group0,'expected_revision',1,'resolution','exclude','reason','Synthetic archive reviewed'));
 result:=pg_temp.recon('reconciliation.apply',plan||'{"expected_revision":2}');
 processed:=(result->>'processed')::int; ASSERT processed BETWEEN 1 AND 500 AND (result#>>'{totals,ready}')::int=1609-processed,result::text;
 result:=pg_temp.recon('reconciliation.apply',plan||'{"expected_revision":2}');
 processed:=processed+(result->>'processed')::int; ASSERT (result#>>'{totals,excluded}')::int=processed;
 result:=pg_temp.recon('reconciliation.summary',args);
 ASSERT result#>>'{processing,staged_rows}'='4753' AND (result#>>'{processing,unresolved}')::int=1609-processed;
 -- A rule and a later evidenced rate determine which FX rows can be posted as reviewed.
 result:=pg_temp.recon('reconciliation.configure',args||jsonb_build_object('account_id',fx,'source_label','SGD statement','expected_version',0,
 'from','2025-06-01','to','2025-06-30','expected_rows',2,'reason','Fixture manifest'));
 sid:=(result->>'source_id')::uuid;
 ASSERT EXISTS(SELECT FROM jsonb_array_elements(pg_temp.recon('reconciliation.summary',args)->'sources') x WHERE x->>'source_id'=sid::text AND x->>'coverage'='no_rows_received');
 PERFORM pg_temp.recon('rules.define',base||jsonb_build_object('merchant','Cafe','match_mode','exact','account_id',fx,'category','Dining','tags',jsonb_build_array('fixture')));
 PERFORM pg_temp.recon('statements.stage_batch',base||jsonb_build_object('account_id',fx,'source_label','SGD statement','merchant_rows',
 '[{"source_ref":"bank:1","date":"2025-06-02","amount_minor":-200,"memo":"Cafe","merchant":"Cafe"},{"source_ref":"bank:2","date":"2025-06-03","amount_minor":-202,"memo":"Cafe","merchant":"Cafe"}]'::jsonb));
 args:=args||jsonb_build_object('source_id',sid);
 result:=pg_temp.recon('reconciliation.analyze',args);
 ASSERT result#>>'{totals,exceptions}'='2';
 PERFORM pg_temp.recon('rates.record',base||'{"currency":"SGD","date":"2025-06-01","rate":"5","valuation_source":"Fixture rate"}');
 result:=pg_temp.recon('reconciliation.analyze',args);
 ASSERT result#>>'{totals,ready}'='2',result::text;
 plan:=base||jsonb_build_object('plan_id',result->'plan_id');
 PERFORM pg_temp.recon('rates.record',base||'{"currency":"SGD","date":"2025-06-03","rate":"4.9","valuation_source":"Second fixture"}');
 result:=pg_temp.recon('reconciliation.apply',plan||'{"expected_revision":1}');
 ASSERT result#>>'{totals,stale}'='1' AND result#>>'{totals,posted}'='1',result::text;
 ASSERT (SELECT count(*)=1 FROM finance_current_entries WHERE book_id=b);
 -- Explicit card decision runs the existing settlement path and links exactly one funding movement.
 pid:=(pg_temp.recon('purchases.recognize',base||jsonb_build_object('account_id',fx,'currency','CNY','purchase_amount_minor',990,
 'date','2025-06-02','category','Dining','source_label','Merchant receipt','source_ref','receipt:a'))->>'purchase_id')::uuid;
 result:=pg_temp.recon('reconciliation.analyze',args); plan:=base||jsonb_build_object('plan_id',result->'plan_id');
 SELECT id INTO rid FROM finance_statement_rows WHERE book_id=b AND document_id=sid AND source_ref='bank:2';
 d:=plan||jsonb_build_object('row_id',rid,'expected_revision',1,'resolution','settle','purchase_id',pid,'reason','Confirmed order reference',
  'book_amount_minor',990,'valuation_source','Fixture paired advice');
 result:=pg_temp.recon('reconciliation.decide',d);
 ASSERT result#>>'{totals,ready}'='1',result::text;
 ASSERT (SELECT transfer_id IS NULL FROM finance_card_purchases WHERE book_id=b AND purchase_id=pid);
 result:=pg_temp.recon('reconciliation.apply',plan||'{"expected_revision":2}');
 ASSERT result#>>'{totals,settled}'='1',result::text;
END $$;
RESET ROLE;
