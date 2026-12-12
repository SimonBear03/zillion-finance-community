CREATE TABLE finance_claim_allocations (
    book_id uuid NOT NULL,agreement_id uuid NOT NULL,payment_id uuid NOT NULL,claim_id uuid NOT NULL,
    amount_minor bigint NOT NULL CHECK(amount_minor>0),PRIMARY KEY(book_id,payment_id,claim_id),
    FOREIGN KEY(book_id,agreement_id) REFERENCES finance_loans(book_id,id),
    FOREIGN KEY(book_id,payment_id) REFERENCES finance_entries(book_id,id),
    FOREIGN KEY(book_id,claim_id) REFERENCES finance_entries(book_id,id)
);
CREATE INDEX finance_claim_payment_totals ON finance_claim_allocations(book_id,agreement_id,claim_id);
CREATE VIEW finance_claim_movements AS
SELECT l.book_id,l.id agreement_id,l.counterparty,l.account_id,p.entry_id,p.financial_date,r.memo,p.currency,sum(p.signed_minor) amount
FROM finance_loans l JOIN finance_postings p ON (p.book_id,p.account_id)=(l.book_id,l.account_id)
JOIN finance_current_entries r ON (r.book_id,r.entry_id)=(p.book_id,p.entry_id)
WHERE l.direction='reimbursable' GROUP BY l.book_id,l.id,p.entry_id,p.financial_date,r.memo,p.currency;

CREATE FUNCTION finance_claims(b uuid,dt date,agreement uuid) RETURNS TABLE(
    agreement_id uuid,counterparty text,currency text,claim_id uuid,financial_date date,memo text,original_minor numeric,outstanding_minor numeric
) LANGUAGE sql STABLE AS $$
SELECT m.agreement_id,m.counterparty,m.currency::text,m.entry_id,m.financial_date,m.memo,m.amount,m.amount-coalesce(pay.allocated,0)
FROM finance_claim_movements m CROSS JOIN LATERAL (SELECT sum(a.amount_minor) allocated FROM finance_claim_allocations a
    JOIN finance_current_entries e ON (e.book_id,e.entry_id)=(a.book_id,a.payment_id)
    WHERE a.book_id=b AND a.agreement_id=m.agreement_id AND a.claim_id=m.entry_id AND e.financial_date<=dt) pay
WHERE m.book_id=b AND m.financial_date<=dt AND m.amount>0 AND (agreement IS NULL OR m.agreement_id=agreement);
$$;
CREATE FUNCTION finance_reimbursement_action(org text,actor text,op text,args jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    b uuid:=(args->>'book_id')::uuid;
    dt date:=(args->>'date')::date;
    agreement uuid:=(args->>'loan_id')::uuid;
    loan finance_loans%ROWTYPE;
    remaining bigint:=(args->>'amount_minor')::bigint;
    allocated bigint;
    allocations jsonb:='[]';
    accounts jsonb;
    claims jsonb;
    rowdata record;
    payment uuid;
    requested jsonb:=args->'claim_ids';
BEGIN
    IF agreement IS NOT NULL THEN
        SELECT * INTO STRICT loan FROM finance_loans WHERE book_id=b AND id=agreement AND direction='reimbursable';
    END IF;
    IF op='reimbursements.open' THEN
        SELECT coalesce(jsonb_agg(to_jsonb(c)||jsonb_build_object('original_minor',original_minor::text,'outstanding_minor',outstanding_minor::text)
            ORDER BY financial_date,claim_id),'[]') INTO claims FROM finance_claims(b,dt,agreement) c WHERE outstanding_minor>0;
        SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY agreement_id),'[]') INTO accounts FROM (
            SELECT l.id agreement_id,l.counterparty,a.currency,coalesce(sum(m.amount),0)::text balance_minor,
                (coalesce((SELECT sum(c.outstanding_minor) FROM finance_claims(b,dt,l.id) c),0)-coalesce(sum(m.amount),0))::text unallocated_credit_minor
            FROM finance_loans l JOIN finance_accounts a ON (a.book_id,a.id)=(l.book_id,l.account_id)
            LEFT JOIN finance_claim_movements m ON m.book_id=b AND m.agreement_id=l.id AND m.financial_date<=dt
            WHERE l.book_id=b AND l.direction='reimbursable' AND (agreement IS NULL OR l.id=agreement)
            GROUP BY l.book_id,l.id,a.currency) x;
        RETURN jsonb_build_object('accounts',accounts,'claims',claims,'as_of',dt);
    END IF;
    IF op='reimbursements.allocate_payment' THEN
        payment:=(args->>'payment_id')::uuid;
        SELECT -m.amount INTO STRICT remaining FROM finance_claim_movements m WHERE m.book_id=b AND m.agreement_id=agreement
        AND m.entry_id=payment AND m.financial_date=dt AND m.amount<0;
        remaining:=remaining-(SELECT coalesce(sum(a.amount_minor),0) FROM finance_claim_allocations a WHERE a.book_id=b AND a.payment_id=payment AND a.agreement_id=agreement);
        IF remaining<=0 THEN RAISE EXCEPTION 'payment already allocated' USING ERRCODE='40001'; END IF;
    ELSIF remaining<=0 OR NOT EXISTS(SELECT FROM finance_accounts dest JOIN finance_accounts src ON src.book_id=b AND src.id=loan.account_id
        WHERE dest.book_id=b AND dest.id=(args->>'account_id')::uuid AND dest.kind IN ('cash','bank') AND dest.currency=src.currency)
    THEN RAISE EXCEPTION 'same-currency cash or bank destination and positive amount required'; END IF;
    IF requested IS NOT NULL AND (SELECT count(DISTINCT value) FROM jsonb_array_elements_text(requested))<>jsonb_array_length(requested)
    THEN RAISE EXCEPTION 'duplicate claim'; END IF;
    IF requested IS NOT NULL AND EXISTS(SELECT FROM jsonb_array_elements_text(requested) id WHERE NOT EXISTS(
        SELECT FROM finance_claims(b,dt,agreement) c WHERE c.claim_id=id::uuid AND outstanding_minor>0)) THEN RAISE NO_DATA_FOUND; END IF;
    -- Keep earlier as-of reports reproducible without consuming money already allocated later.
    IF EXISTS(SELECT FROM finance_claim_allocations a JOIN finance_current_entries r ON (r.book_id,r.entry_id)=(a.book_id,a.payment_id)
        WHERE a.book_id=b AND a.agreement_id=agreement AND r.financial_date>dt) THEN RAISE EXCEPTION 'payment precedes existing allocations'; END IF;
    FOR rowdata IN SELECT c.* FROM finance_claims(b,dt,agreement) c WHERE outstanding_minor>0
        AND (requested IS NULL OR requested ? c.claim_id::text)
        ORDER BY (SELECT idx FROM jsonb_array_elements_text(requested) WITH ORDINALITY a(v,idx) WHERE v=c.claim_id::text),financial_date,claim_id LOOP
        EXIT WHEN remaining=0;
        allocated:=least(remaining,rowdata.outstanding_minor);
        remaining:=remaining-allocated;
        allocations:=allocations||jsonb_build_array(jsonb_build_object('claim_id',rowdata.claim_id,'amount_minor',allocated));
    END LOOP;
    IF op='reimbursements.settle' THEN
        payment:=(finance_book_action(org,actor,'entries.record',jsonb_build_object('book_id',b,'date',dt,'kind','transfer',
            'account_id',loan.account_id,'counter_account_id',args->>'account_id','amount_minor',args->'amount_minor','memo',args->>'source'))->>'entry_id')::uuid;
    END IF;
    IF payment IS NOT NULL THEN
        INSERT INTO finance_claim_allocations SELECT b,agreement,payment,(v->>'claim_id')::uuid,(v->>'amount_minor')::bigint FROM jsonb_array_elements(allocations) v
        ON CONFLICT(book_id,payment_id,claim_id) DO UPDATE SET amount_minor=finance_claim_allocations.amount_minor+excluded.amount_minor;
    END IF;
    RETURN jsonb_build_object('loan_id',agreement,'payment_id',payment,'allocations',allocations,'unallocated_credit_minor',remaining::text);
END;
$$;
REVOKE ALL ON FUNCTION finance_claims(uuid,date,uuid),finance_reimbursement_action(text,text,text,jsonb) FROM PUBLIC;
