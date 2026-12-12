CREATE TABLE finance_purchase_clearing (
 book_id uuid PRIMARY KEY REFERENCES finance_books, account_id uuid NOT NULL,
 FOREIGN KEY(book_id,account_id) REFERENCES finance_accounts(book_id,id)
);
CREATE TABLE finance_card_purchases (
 book_id uuid NOT NULL, purchase_id uuid NOT NULL, funding_id uuid NOT NULL,
 merchant_source uuid NOT NULL, source_ref text NOT NULL, recognition jsonb NOT NULL,
 carrying_minor bigint NOT NULL CHECK(carrying_minor>0), valuation jsonb NOT NULL,
 settlement_row uuid, transfer_id uuid, fee_id uuid, difference_id uuid, settlement jsonb,
 PRIMARY KEY(book_id,purchase_id), UNIQUE(book_id,merchant_source,source_ref), UNIQUE(book_id,settlement_row),
 FOREIGN KEY(book_id,purchase_id) REFERENCES finance_entries(book_id,id),
 FOREIGN KEY(book_id,funding_id) REFERENCES finance_accounts(book_id,id),
 FOREIGN KEY(book_id,merchant_source) REFERENCES finance_sources(book_id,id),
 FOREIGN KEY(book_id,settlement_row) REFERENCES finance_statement_rows(book_id,id),
 FOREIGN KEY(book_id,transfer_id) REFERENCES finance_entries(book_id,id),
 FOREIGN KEY(book_id,fee_id) REFERENCES finance_entries(book_id,id),
 FOREIGN KEY(book_id,difference_id) REFERENCES finance_entries(book_id,id)
);

-- Protect the controlled amounts even when a caller takes another journal path.
CREATE FUNCTION finance_check_clearing_revision() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE clearing uuid; original finance_entry_revisions%ROWTYPE;
BEGIN
 SELECT account_id INTO clearing FROM finance_purchase_clearing WHERE book_id=NEW.book_id;
 IF clearing IS NULL THEN RETURN NULL; END IF;
 IF EXISTS(SELECT FROM finance_posting_lines l JOIN finance_ledger_accounts a ON (a.book_id,a.id)=(l.book_id,l.ledger_account_id)
    WHERE l.book_id=NEW.book_id AND l.entry_id=NEW.entry_id AND l.revision=NEW.revision AND a.account_id=clearing)
 OR EXISTS(SELECT FROM finance_card_purchases p WHERE p.book_id=NEW.book_id AND NEW.entry_id IN(p.purchase_id,p.transfer_id,p.fee_id,p.difference_id)) THEN
    IF NOT EXISTS(SELECT FROM finance_card_purchases p WHERE p.book_id=NEW.book_id AND NEW.entry_id IN(p.purchase_id,p.transfer_id,p.fee_id,p.difference_id))
    THEN RAISE EXCEPTION 'Use the pending purchase workflow for the clearing account'; END IF;
    SELECT * INTO STRICT original FROM finance_entry_revisions WHERE book_id=NEW.book_id AND entry_id=NEW.entry_id AND revision=1;
    IF (original.kind,original.financial_date,original.account_id,original.amount_minor,original.counter_account_id,original.counter_amount_minor)
      IS DISTINCT FROM (NEW.kind,NEW.financial_date,NEW.account_id,NEW.amount_minor,NEW.counter_account_id,NEW.counter_amount_minor)
      OR (SELECT jsonb_agg(jsonb_build_array(ledger_account_id,side,currency,native_minor,book_minor) ORDER BY line_no) FROM finance_posting_lines
           WHERE book_id=NEW.book_id AND entry_id=NEW.entry_id AND revision=1) IS DISTINCT FROM
         (SELECT jsonb_agg(jsonb_build_array(ledger_account_id,side,currency,native_minor,book_minor) ORDER BY line_no) FROM finance_posting_lines
           WHERE book_id=NEW.book_id AND entry_id=NEW.entry_id AND revision=NEW.revision)
    THEN RAISE EXCEPTION 'Purchase clearing financial facts are linked'; END IF;
 END IF;
 RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER finance_clearing_revision AFTER INSERT ON finance_entry_revisions DEFERRABLE INITIALLY DEFERRED
 FOR EACH ROW EXECUTE FUNCTION finance_check_clearing_revision();

CREATE FUNCTION finance_guard_purchase_row() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE purchase uuid;
BEGIN
 SELECT purchase_id INTO purchase FROM finance_card_purchases WHERE book_id=NEW.book_id AND merchant_source=NEW.document_id AND source_ref=NEW.source_ref;
 IF FOUND THEN
    IF TG_OP='UPDATE' AND OLD.work_status='excluded' AND NEW.work_status<>'excluded' THEN RAISE EXCEPTION 'Merchant purchase is already recognized'; END IF;
    IF NOT EXISTS(SELECT FROM finance_card_purchases p JOIN finance_accounts a ON a.book_id=p.book_id AND a.id=NEW.account_id
       WHERE p.book_id=NEW.book_id AND p.purchase_id=purchase AND p.recognition->>'currency'=a.currency
         AND NEW.signed_minor=-(p.recognition->>'purchase_amount_minor')::bigint AND NEW.financial_date=(p.recognition->>'date')::date)
    THEN RAISE EXCEPTION 'source row changed' USING ERRCODE='40001'; END IF;
    IF NEW.entry_id IS NOT NULL OR NEW.work_status='matched' THEN RAISE EXCEPTION 'Merchant evidence already recognized as a pending card purchase'; END IF;
    NEW.work_status:='excluded';
 END IF;
 IF TG_OP='UPDATE' AND OLD.entry_id IS DISTINCT FROM NEW.entry_id AND EXISTS(SELECT FROM finance_card_purchases p
   WHERE p.book_id=OLD.book_id AND p.settlement_row=OLD.id AND p.transfer_id IS DISTINCT FROM NEW.entry_id)
 THEN RAISE EXCEPTION 'Settlement statement row is linked to its clearing transfer'; END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER finance_z_purchase_row BEFORE INSERT OR UPDATE ON finance_statement_rows FOR EACH ROW EXECUTE FUNCTION finance_guard_purchase_row();

ALTER FUNCTION finance_apply(text,text,text,jsonb) RENAME TO finance_before_pending_purchases;
CREATE FUNCTION finance_apply(org text,actor text,op text,args jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE b uuid:=(args->>'book_id')::uuid; funding uuid:=(args->>'account_id')::uuid; pid uuid:=(args->>'purchase_id')::uuid;
 base text; native text; sid uuid; clear_id uuid; val bigint; rate finance_rates%ROWTYPE; basis jsonb; result jsonb;
 p finance_card_purchases%ROWTYPE; rowdata finance_statement_rows%ROWTYPE; payload jsonb; common jsonb;
 transfer uuid; fee uuid; diff_entry uuid; fees bigint:=coalesce((args->>'fees_minor')::bigint,0); difference bigint;
BEGIN
 IF op='guide.get' THEN
    result:=finance_before_pending_purchases(org,actor,op,args);
    RETURN result||jsonb_build_object('guide',(result->>'guide')||' For a wallet-funded purchase post an expense to that wallet. When merchant evidence establishes a card-funded purchase before its settlement is known, use purchases.recognize with merchant currency, positive purchase_amount_minor, expected card account and stable merchant source/ref. Supply an evidenced Book value or dated rate when needed. Find open records with purchases.pending. Stage the actual signed debit against the funding account, independently verify the merchant reference, then use purchases.settle with purchase_id, row_id, row revision and reason. Specify fees_minor in Book currency only for evidenced fees. A remaining exchange difference requires an explicit income or expense category. Inspect a completed purchase by ID. Never commit the funding row as a second expense.');
 END IF;
 IF op='entries.journal' THEN
    result:=finance_before_pending_purchases(org,actor,op,args);
    SELECT * INTO p FROM finance_card_purchases WHERE book_id=b AND (args->>'entry_id')::uuid IN(purchase_id,transfer_id,fee_id,difference_id);
    IF FOUND THEN RETURN result||jsonb_build_object('card_purchase',jsonb_build_object('purchase_id',p.purchase_id,'transfer_id',p.transfer_id,
       'fee_id',p.fee_id,'difference_id',p.difference_id,'settlement_row',p.settlement_row,'status',CASE WHEN p.transfer_id IS NULL THEN 'pending' ELSE 'settled' END)); END IF;
    RETURN result;
 END IF;
 IF op NOT IN ('purchases.pending','purchases.recognize','purchases.settle') THEN RETURN finance_before_pending_purchases(org,actor,op,args); END IF;
 SELECT currency INTO STRICT base FROM finance_books WHERE id=b AND organization_id=org AND owner_id=actor;
 IF op='purchases.pending' THEN
    RETURN jsonb_build_object('purchases',(SELECT coalesce(jsonb_agg(to_jsonb(q) ORDER BY purchase_id),'[]') FROM
     (SELECT p1.*,CASE WHEN transfer_id IS NULL THEN 'pending' ELSE 'settled' END AS status FROM finance_card_purchases p1
      WHERE book_id=b AND (funding IS NULL OR funding_id=funding) AND
      ((pid IS NULL AND transfer_id IS NULL) OR purchase_id=pid) AND (NOT args ? 'after_id' OR purchase_id>(args->>'after_id')::uuid)
      ORDER BY purchase_id LIMIT 100)q));
 END IF;
 SELECT account_id INTO clear_id FROM finance_purchase_clearing WHERE book_id=b;
 IF op='purchases.recognize' THEN
    sid:=finance_resolve_source(b,args->>'source_label');
    SELECT * INTO p FROM finance_card_purchases WHERE book_id=b AND merchant_source=sid AND source_ref=args->>'source_ref';
    IF FOUND THEN
       IF p.recognition-'source_label'<>args-'source_label' THEN RAISE EXCEPTION 'merchant source reference conflict' USING ERRCODE='40001'; END IF;
       RETURN jsonb_build_object('purchase_id',p.purchase_id,'status','already_applied');
    END IF;
    IF NOT EXISTS(SELECT FROM finance_accounts WHERE book_id=b AND id=funding AND kind IN('bank','credit') AND NOT archived)
       OR NOT EXISTS(SELECT FROM finance_currencies WHERE code=args->>'currency') THEN RAISE EXCEPTION 'active funding account and merchant currency required'; END IF;
    IF nullif(btrim(args->>'source_ref'),'') IS NULL THEN RAISE EXCEPTION 'source reference required'; END IF;
    IF EXISTS(SELECT FROM finance_reviewed_instructions WHERE book_id=b AND source_id=sid AND source_ref=args->>'source_ref') OR
       EXISTS(SELECT FROM finance_statement_rows WHERE book_id=b AND document_id=sid AND source_ref=args->>'source_ref' AND
       (entry_id IS NOT NULL OR work_status='matched' OR signed_minor<>-(args->>'purchase_amount_minor')::bigint OR financial_date<>(args->>'date')::date OR
        NOT EXISTS(SELECT FROM finance_accounts a WHERE a.book_id=b AND a.id=finance_statement_rows.account_id AND a.currency=args->>'currency')))
       THEN RAISE EXCEPTION 'merchant source already used or inconsistent'; END IF;
    IF NOT coalesce((args->>'create_distinct')::boolean,false) AND EXISTS(SELECT FROM finance_card_purchases WHERE book_id=b AND funding_id=funding
      AND recognition->>'date'=args->>'date' AND recognition->>'currency'=args->>'currency' AND recognition->'purchase_amount_minor'=args->'purchase_amount_minor')
      THEN RAISE EXCEPTION 'review previous merchant purchase before confirming distinct payment'; END IF;
    val:=(args->>'book_amount_minor')::bigint;
    IF val IS NOT NULL AND nullif(btrim(args->>'valuation_source'),'') IS NULL THEN RAISE EXCEPTION 'valuation source required'; END IF;
    IF args->>'currency'=base THEN
       IF val IS NOT NULL AND val<>(args->>'purchase_amount_minor')::bigint THEN RAISE EXCEPTION 'conflicting Book amount'; END IF;
       val:=(args->>'purchase_amount_minor')::bigint; basis:=jsonb_build_object('basis','merchant_book_currency');
    ELSIF val IS NOT NULL THEN basis:=jsonb_build_object('basis','supplied','source',args->>'valuation_source');
    ELSE
       SELECT * INTO rate FROM finance_rates WHERE book_id=b AND currency=args->>'currency' AND observed_on<=(args->>'date')::date ORDER BY observed_on DESC LIMIT 1;
       IF NOT FOUND THEN RAISE EXCEPTION 'book_amount_minor with valuation_source or dated rate required'; END IF;
       val:=round((args->>'purchase_amount_minor')::numeric*rate.reporting_minor_per_source_minor);
       basis:=jsonb_build_object('basis','dated_rate','rate',rate.reporting_minor_per_source_minor::text,'date',rate.observed_on,'source',rate.valuation_source);
    END IF;
    IF val<=0 THEN RAISE EXCEPTION 'positive purchase valuation required'; END IF;
    IF clear_id IS NULL THEN
       INSERT INTO finance_accounts(book_id,name,kind,currency) VALUES(b,'Pending card settlements ('||base||')','liability',base) RETURNING id INTO clear_id;
       INSERT INTO finance_purchase_clearing VALUES(b,clear_id);
    END IF;
    payload:=args||jsonb_build_object('kind','expense','account_id',clear_id,'amount_minor',val);
    result:=finance_before_pending_purchases(org,actor,'entries.record_sourced',payload);
    pid:=(result->>'entry_id')::uuid;
    INSERT INTO finance_card_purchases(book_id,purchase_id,funding_id,merchant_source,source_ref,recognition,carrying_minor,valuation)
    VALUES(b,pid,funding,sid,args->>'source_ref',args,val,basis||jsonb_build_object('currency',base));
    INSERT INTO finance_reviewed_instructions VALUES(b,sid,args->>'source_ref',payload,pid);
    UPDATE finance_statement_rows SET work_status='excluded',match_revision=match_revision+1
    WHERE book_id=b AND document_id=sid AND source_ref=args->>'source_ref';
    INSERT INTO finance_import_events(book_id,row_id,source_id,source_ref,actor,action,detail)
    SELECT b,id,sid,source_ref,actor,'excluded',jsonb_build_object('reason','Merchant evidence for card purchase','purchase_id',pid)
    FROM finance_statement_rows WHERE book_id=b AND document_id=sid AND source_ref=args->>'source_ref';
    RETURN jsonb_build_object('purchase_id',pid,'status','pending','book_currency',base,'book_amount_minor',val);
 END IF;

 SELECT * INTO STRICT p FROM finance_card_purchases WHERE book_id=b AND purchase_id=pid FOR UPDATE;
 IF p.transfer_id IS NOT NULL THEN
    IF p.settlement->'decision'<>args THEN RAISE EXCEPTION 'purchase already settled' USING ERRCODE='40001'; END IF;
    RETURN jsonb_build_object('purchase_id',pid,'status','already_applied','entry_id',p.transfer_id);
 END IF;
 SELECT * INTO STRICT rowdata FROM finance_statement_rows WHERE book_id=b AND id=(args->>'row_id')::uuid FOR UPDATE;
 IF rowdata.account_id<>p.funding_id OR rowdata.signed_minor>=0 OR rowdata.document_id IS NULL OR rowdata.entry_id IS NOT NULL
    OR rowdata.work_status IN('excluded','matched') OR rowdata.match_revision<>(args->>'expected_revision')::bigint
    OR rowdata.financial_date<(p.recognition->>'date')::date OR nullif(btrim(args->>'reason'),'') IS NULL
 THEN RAISE EXCEPTION 'review the pending purchase and an unprocessed debit on its expected funding account'; END IF;
 IF NOT coalesce((args->>'create_distinct')::boolean,false) AND EXISTS(SELECT FROM finance_postings WHERE book_id=b AND account_id=rowdata.account_id
     AND signed_minor=rowdata.signed_minor AND financial_date=rowdata.financial_date)
 THEN RAISE EXCEPTION 'review existing funding movement before confirming distinct payment'; END IF;
 basis:=finance_row_value(b,rowdata,args);
 IF basis->>'basis'='valuation_required' AND p.recognition->>'currency'=base THEN
    val:=p.carrying_minor+fees; basis:=jsonb_build_object('basis','paired_merchant_and_card_evidence','book_amount_minor',val);
 ELSE val:=(basis->>'book_amount_minor')::bigint; END IF;
 IF val IS NULL OR val<=0 OR fees>=val THEN RAISE EXCEPTION 'positive evidenced funding valuation required'; END IF;
 difference:=val-p.carrying_minor-fees;
 IF (difference<>0)<>(args ? 'category') THEN RAISE EXCEPTION 'supply a separate exchange difference category exactly when a difference exists'; END IF;
 common:=jsonb_build_object('book_id',b,'date',rowdata.financial_date,'memo',args->>'reason','source_label',
    (SELECT label FROM finance_sources WHERE book_id=b AND id=rowdata.document_id));
 transfer:=(finance_before_pending_purchases(org,actor,'entries.record_sourced',common||jsonb_build_object('kind','transfer','account_id',p.funding_id,
     'counter_account_id',clear_id,'amount_minor',abs(rowdata.signed_minor),'counter_amount_minor',val))->>'entry_id')::uuid;
 IF fees>0 THEN
    fee:=(finance_before_pending_purchases(org,actor,'entries.record_sourced',common||jsonb_build_object('kind','expense','account_id',clear_id,'amount_minor',fees,'category','Fees'))->>'entry_id')::uuid;
 END IF;
 IF difference<>0 THEN
    diff_entry:=(finance_before_pending_purchases(org,actor,'entries.record_sourced',common||jsonb_build_object('kind',CASE WHEN difference>0 THEN 'expense' ELSE 'income' END,
      'account_id',clear_id,'amount_minor',abs(difference),'category',args->>'category'))->>'entry_id')::uuid;
 END IF;
 UPDATE finance_card_purchases SET transfer_id=transfer,fee_id=fee,difference_id=diff_entry,settlement_row=rowdata.id,
    settlement=jsonb_build_object('decision',args,'valuation',basis,'source_ref',rowdata.source_ref,'source_id',rowdata.document_id,'signed_minor',rowdata.signed_minor)
 WHERE book_id=b AND purchase_id=pid;
 PERFORM finance_before_pending_purchases(org,actor,'statements.commit',jsonb_build_object('book_id',b,'row_id',rowdata.id,'entry_id',transfer));
 PERFORM finance_before_pending_purchases(org,actor,'sources.link',common||jsonb_build_object('entry_id',pid));
 RETURN jsonb_build_object('purchase_id',pid,'status','settled','entry_id',transfer,'fee_entry_id',fee,'difference_entry_id',diff_entry);
END $$;
REVOKE ALL ON FUNCTION finance_apply(text,text,text,jsonb),finance_check_clearing_revision(),finance_guard_purchase_row() FROM PUBLIC;

-- An ordinary expense import must review unresolved merchant purchases on this card.
ALTER FUNCTION finance_commit_reviewed(text,text,uuid,jsonb) RENAME TO finance_before_pending_commit;
CREATE FUNCTION finance_commit_reviewed(org text,actor text,b uuid,d jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
 IF NOT d ? 'entry_id' AND NOT coalesce((d->>'create_distinct')::boolean,false) AND EXISTS(
    SELECT FROM finance_statement_rows r JOIN finance_card_purchases p ON p.book_id=r.book_id AND p.funding_id=r.account_id
    WHERE r.book_id=b AND r.id=(d->>'row_id')::uuid AND r.signed_minor<0 AND r.entry_id IS NULL AND r.work_status NOT IN ('matched','excluded')
    AND p.transfer_id IS NULL AND (p.recognition->>'date')::date<=r.financial_date) THEN
    RAISE EXCEPTION 'select the matching entry or confirm a distinct payment' USING ERRCODE='40001';
 END IF;
 RETURN finance_before_pending_commit(org,actor,b,d);
END $$;
REVOKE ALL ON FUNCTION finance_commit_reviewed(text,text,uuid,jsonb) FROM PUBLIC;

ALTER FUNCTION finance_review_instruction(text,text,uuid,jsonb,boolean) RENAME TO finance_before_pending_instruction;
CREATE FUNCTION finance_review_instruction(org text,actor text,b uuid,d jsonb,preview boolean) RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
 IF d->>'kind'='expense' AND d ? 'row_id' AND NOT coalesce((d->>'create_distinct')::boolean,false) AND EXISTS(
    SELECT FROM finance_statement_rows r JOIN finance_card_purchases p ON p.book_id=r.book_id AND p.funding_id=r.account_id
    WHERE r.book_id=b AND r.id=(d->>'row_id')::uuid AND r.entry_id IS NULL AND r.signed_minor<0 AND p.transfer_id IS NULL
      AND (p.recognition->>'date')::date<=r.financial_date) THEN
    RETURN jsonb_build_object('status','needs_review','error','review_pending_card_purchase',
      'next_action','Inspect purchases.pending for this account. Settle the verified purchase or explicitly confirm a separate expense.');
 END IF;
 RETURN finance_before_pending_instruction(org,actor,b,d,preview);
END $$;
REVOKE ALL ON FUNCTION finance_review_instruction(text,text,uuid,jsonb,boolean) FROM PUBLIC;

CREATE FUNCTION finance_trace_merchant_evidence() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
 INSERT INTO finance_import_events(book_id,row_id,source_id,source_ref,actor,action,detail)
 SELECT NEW.book_id,NEW.id,NEW.document_id,NEW.source_ref,b.owner_id,'excluded',
   jsonb_build_object('reason','Merchant evidence for card purchase','purchase_id',p.purchase_id)
 FROM finance_card_purchases p JOIN finance_books b ON b.id=p.book_id
 WHERE p.book_id=NEW.book_id AND p.merchant_source=NEW.document_id AND p.source_ref=NEW.source_ref;
 RETURN NULL;
END $$;
CREATE TRIGGER finance_merchant_evidence AFTER INSERT ON finance_statement_rows FOR EACH ROW
 WHEN (NEW.work_status='excluded') EXECUTE FUNCTION finance_trace_merchant_evidence();
REVOKE ALL ON FUNCTION finance_trace_merchant_evidence() FROM PUBLIC;

CREATE FUNCTION finance_guard_clearing_archive() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
 IF EXISTS(SELECT FROM finance_purchase_clearing WHERE book_id=NEW.book_id AND account_id=NEW.id)
 OR EXISTS(SELECT FROM finance_card_purchases WHERE book_id=NEW.book_id AND funding_id=NEW.id AND transfer_id IS NULL)
 THEN RAISE EXCEPTION 'The account is required for card settlement'; END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER finance_clearing_archive BEFORE UPDATE OF archived ON finance_accounts FOR EACH ROW
 WHEN (NEW.archived AND NOT OLD.archived) EXECUTE FUNCTION finance_guard_clearing_archive();
REVOKE ALL ON FUNCTION finance_guard_clearing_archive() FROM PUBLIC;
