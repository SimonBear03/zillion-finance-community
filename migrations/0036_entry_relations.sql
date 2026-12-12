ALTER TABLE finance_refund_links ADD COLUMN purchase_minor bigint CHECK(purchase_minor>0),
 ADD COLUMN valued_refund_minor bigint, ADD COLUMN valuation_source text, ADD COLUMN purchase_currency finance_currency, ADD COLUMN refund_currency finance_currency;

CREATE OR REPLACE FUNCTION finance_check_refund(b uuid,p uuid,f uuid) RETURNS void LANGUAGE plpgsql AS $$
DECLARE purchase finance_current_entries%ROWTYPE; refund finance_current_entries%ROWTYPE; link finance_refund_links%ROWTYPE; allocated numeric; value bigint;
BEGIN
 SELECT * INTO STRICT purchase FROM finance_current_entries WHERE book_id=b AND entry_id=p;
 SELECT * INTO STRICT refund FROM finance_current_entries WHERE book_id=b AND entry_id=f;
 SELECT * INTO link FROM finance_refund_links WHERE book_id=b AND refund_id=f;
 IF purchase.kind<>'expense' OR refund.kind<>'refund' OR purchase.financial_date>refund.financial_date THEN RAISE EXCEPTION 'invalid purchase or refund chronology'; END IF;
 IF link.purchase_minor IS NOT NULL THEN
    IF link.valued_refund_minor<>refund.amount_minor OR link.purchase_currency<>purchase.currency OR link.refund_currency<>refund.currency THEN RAISE EXCEPTION 'review the evidenced refund valuation first'; END IF;
    value:=link.purchase_minor;
 ELSIF purchase.currency=refund.currency THEN value:=refund.amount_minor;
 ELSE RAISE EXCEPTION 'evidenced purchase currency valuation required'; END IF;
 SELECT coalesce(sum(coalesce(l.purchase_minor,e.amount_minor)),0) INTO allocated FROM finance_refund_links l
 JOIN finance_current_entries e ON (e.book_id,e.entry_id)=(l.book_id,l.refund_id) WHERE l.book_id=b AND l.purchase_id=p AND l.refund_id<>f;
 IF allocated+value>purchase.amount_minor THEN RAISE EXCEPTION 'refund exceeds remaining purchase amount'; END IF;
END $$;

CREATE TABLE finance_payment_relations (
 book_id uuid NOT NULL,entry_id uuid NOT NULL,destination_id uuid NOT NULL,relation text NOT NULL,reason text NOT NULL,
 PRIMARY KEY(book_id,entry_id,destination_id,relation),FOREIGN KEY(book_id,entry_id) REFERENCES finance_entries(book_id,id),
 FOREIGN KEY(book_id,destination_id) REFERENCES finance_entries(book_id,id),CHECK(entry_id<>destination_id)
);
CREATE UNIQUE INDEX finance_fee_parent ON finance_payment_relations(book_id,entry_id) WHERE relation='transfer_fee';
CREATE FUNCTION finance_check_payment_relation(b uuid,e uuid,d uuid,rel text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE entry finance_current_entries%ROWTYPE; dest finance_current_entries%ROWTYPE;
BEGIN
 SELECT * INTO STRICT entry FROM finance_current_entries WHERE book_id=b AND entry_id=e;
 SELECT * INTO STRICT dest FROM finance_current_entries WHERE book_id=b AND entry_id=d;
 IF rel='transfer_fee' THEN
   IF entry.kind<>'expense' OR dest.kind NOT IN ('transfer','repayment') OR entry.account_id NOT IN (dest.account_id,dest.counter_account_id)
   THEN RAISE EXCEPTION 'fee must be an expense on one of the transfer accounts'; END IF;
 ELSIF rel='principal_settlement' THEN
   IF entry.kind NOT IN ('transfer','repayment') OR dest.kind NOT IN ('transfer','repayment') OR dest.financial_date>entry.financial_date OR
   NOT EXISTS(SELECT FROM finance_loans l JOIN finance_postings p ON (p.book_id,p.account_id)=(l.book_id,l.account_id)
   JOIN finance_postings q ON (q.book_id,q.account_id)=(l.book_id,l.account_id)
   WHERE l.book_id=b AND p.entry_id=e AND q.entry_id=d AND sign(p.signed_minor)=-sign(q.signed_minor)
   AND sign(p.signed_minor)=CASE l.direction WHEN 'borrowed' THEN 1 ELSE -1 END)
   THEN RAISE EXCEPTION 'principal movements must settle the same agreement in opposite directions'; END IF;
 ELSE RAISE EXCEPTION 'unknown relationship'; END IF;
END $$;
CREATE FUNCTION finance_payment_relation_guard() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE l finance_payment_relations%ROWTYPE;
BEGIN
 FOR l IN SELECT * FROM finance_payment_relations WHERE book_id=NEW.book_id AND NEW.entry_id IN(entry_id,destination_id) LOOP
    PERFORM finance_check_payment_relation(l.book_id,l.entry_id,l.destination_id,l.relation);
 END LOOP;
 RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER finance_payment_relation_guard AFTER INSERT ON finance_entry_revisions DEFERRABLE INITIALLY DEFERRED
 FOR EACH ROW EXECUTE FUNCTION finance_payment_relation_guard();

ALTER FUNCTION finance_apply(text,text,text,jsonb) RENAME TO finance_before_relations;
CREATE FUNCTION finance_apply(org text,actor text,op text,args jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE b uuid:=(args->>'book_id')::uuid; e uuid:=(args->>'entry_id')::uuid; d uuid:=(args->>'destination_id')::uuid; rel text:=args->>'relation';
 src finance_current_entries%ROWTYPE; dest finance_current_entries%ROWTYPE; token text; impact jsonb; removing boolean:=coalesce((args->>'unlink')::boolean,false);
BEGIN
 IF op='guide.get' THEN
    impact:=finance_before_relations(org,actor,op,args);
    RETURN impact||jsonb_build_object('guide',(impact->>'guide')||' Link existing refunds, transfer fees or loan settlements with entries.preview_relation and entries.relate. entry_id identifies the refund, fee, or settlement; destination_id identifies the original purchase, transfer or advance. Supply both revisions and a reason. A refund in a different currency needs its evidenced purchase_amount_minor and valuation_source. Inspect both journals. Use unlink:true and a new review to release a mistaken link. Use statements.attempts for staging errors, statements.unmatched for unsupported ledger movements and merchants.alias for evidenced search spellings.');
 END IF;
 IF op NOT IN ('entries.journal','entries.preview_relation','entries.relate') THEN RETURN finance_before_relations(org,actor,op,args); END IF;
 IF NOT EXISTS(SELECT FROM finance_books WHERE id=b AND owner_id=actor AND organization_id=org) THEN RAISE NO_DATA_FOUND; END IF;
 IF op='entries.journal' THEN RETURN finance_before_relations(org,actor,op,args)||jsonb_build_object('statement_valuations',
 (SELECT coalesce(jsonb_agg(jsonb_build_object('row_id',s.id,'source_ref',s.source_ref,'source_id',s.document_id,'valuation',s.valuation) ORDER BY s.id),'[]')
  FROM finance_statement_rows s WHERE s.book_id=b AND s.entry_id=e AND s.valuation IS NOT NULL),'payment_relations',
  (SELECT coalesce(jsonb_agg(to_jsonb(l) ORDER BY entry_id,destination_id),'[]') FROM finance_payment_relations l WHERE book_id=b AND e IN(entry_id,destination_id))); END IF;
 SELECT * INTO STRICT src FROM finance_current_entries WHERE book_id=b AND entry_id=e;
 SELECT * INTO STRICT dest FROM finance_current_entries WHERE book_id=b AND entry_id=d;
 IF e=d OR nullif(btrim(args->>'reason'),'') IS NULL OR src.revision<>(args->>'expected_revision')::bigint OR dest.revision<>(args->>'destination_revision')::bigint
 THEN RAISE EXCEPTION 'stale or invalid relation' USING ERRCODE='40001'; END IF;
 impact:=jsonb_build_object('source_revision',src.revision,'destination_revision',dest.revision,'prior_refunds',
  (SELECT coalesce(jsonb_agg(jsonb_build_array(l.refund_id,rev.revision,coalesce(l.purchase_minor,rev.amount_minor)) ORDER BY l.refund_id),'[]') FROM finance_refund_links l
  JOIN finance_current_entries rev ON (rev.book_id,rev.entry_id)=(l.book_id,l.refund_id) WHERE l.book_id=b AND l.purchase_id=d));
 token:=finance_review_token(jsonb_build_array(args-'review_token',impact));
 IF op='entries.relate' AND args->>'review_token' IS DISTINCT FROM token THEN RAISE EXCEPTION 'stale review' USING ERRCODE='40001'; END IF;
 BEGIN
    IF removing THEN
       IF rel='refund' THEN DELETE FROM finance_refund_links WHERE book_id=b AND purchase_id=d AND refund_id=e;
       ELSE DELETE FROM finance_payment_relations WHERE book_id=b AND entry_id=e AND destination_id=d AND relation=rel; END IF;
       IF NOT FOUND THEN RAISE NO_DATA_FOUND; END IF;
    ELSIF rel='refund' THEN
       IF src.currency<>dest.currency THEN
          IF NOT args ? 'purchase_amount_minor' OR nullif(btrim(args->>'valuation_source'),'') IS NULL THEN RAISE EXCEPTION 'evidenced purchase currency valuation required'; END IF;
          INSERT INTO finance_refund_links VALUES(b,d,e,args->>'reason',(args->>'purchase_amount_minor')::bigint,src.amount_minor,args->>'valuation_source',dest.currency,src.currency);
       ELSE
          IF args ? 'purchase_amount_minor' AND (args->>'purchase_amount_minor')::bigint<>src.amount_minor THEN RAISE EXCEPTION 'conflicting refund value'; END IF;
          INSERT INTO finance_refund_links(book_id,purchase_id,refund_id,reason) VALUES(b,d,e,args->>'reason');
       END IF;
       PERFORM finance_check_refund(b,d,e);
    ELSE
       PERFORM finance_check_payment_relation(b,e,d,rel);
       INSERT INTO finance_payment_relations VALUES(b,e,d,rel,args->>'reason');
    END IF;
    IF op='entries.preview_relation' THEN RAISE EXCEPTION USING ERRCODE='F3004'; END IF;
    INSERT INTO finance_edit_events(book_id,entry_id,actor,operation,details) VALUES(b,e,actor,op,args||jsonb_build_object('to_entry_id',d));
 EXCEPTION WHEN SQLSTATE 'F3004' THEN NULL;
 END;
 RETURN impact||jsonb_build_object('review_token',token,'entry_id',e,'destination_id',d,'relation',rel);
END $$;
REVOKE ALL ON FUNCTION finance_apply(text,text,text,jsonb),finance_check_payment_relation(uuid,uuid,uuid,text) FROM PUBLIC;
