-- Each agreement has its own balance-sheet account. Drawdowns, interest,
-- repayments and reimbursements use the same journal as every other event.
CREATE TABLE finance_loans (
    book_id uuid NOT NULL,
    id uuid NOT NULL DEFAULT gen_random_uuid(),
    account_id uuid NOT NULL,
    direction text NOT NULL CHECK(direction IN ('borrowed','lent','reimbursable')),
    counterparty text NOT NULL CHECK(length(trim(counterparty)) BETWEEN 1 AND 160),
    source text NOT NULL CHECK(length(trim(source))>0),
    due date,
    PRIMARY KEY(book_id,id),
    UNIQUE(book_id,account_id),
    FOREIGN KEY(book_id,account_id) REFERENCES finance_accounts(book_id,id)
);
CREATE FUNCTION finance_loan_action(b uuid,op text,args jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    loan finance_loans%ROWTYPE;
    acct finance_accounts%ROWTYPE;
    result jsonb;
BEGIN
    IF op='loans.register' THEN
        SELECT * INTO STRICT acct FROM finance_accounts WHERE book_id=b AND id=(args->>'account_id')::uuid;
        IF acct.kind<>(CASE WHEN args->>'direction'='borrowed' THEN 'liability' ELSE 'asset' END) THEN
            RAISE EXCEPTION 'select a dedicated liability or asset account for this agreement';
        END IF;
        INSERT INTO finance_loans(book_id,account_id,direction,counterparty,source,due)
        VALUES(b,acct.id,args->>'direction',args->>'counterparty',args->>'source',(args->>'date')::date)
        RETURNING * INTO loan;
        RETURN jsonb_build_object('loan_id',loan.id,'account_id',acct.id);
    END IF;
    SELECT * INTO STRICT loan FROM finance_loans WHERE book_id=b AND id=(args->>'loan_id')::uuid;
    SELECT * INTO STRICT acct FROM finance_accounts WHERE book_id=b AND id=loan.account_id;
    WITH movements AS (
        SELECT p.entry_id,p.financial_date,sum(p.signed_minor) AS movement
        FROM finance_postings p WHERE p.book_id=b AND p.account_id=acct.id AND p.financial_date<=(args->>'date')::date
        GROUP BY p.entry_id,p.financial_date
    )
    SELECT jsonb_build_object('loan_id',loan.id,'account_id',acct.id,'counterparty',loan.counterparty,
        'source',loan.source,'direction',loan.direction,'due',loan.due,'currency',acct.currency,
        'outstanding_minor',(coalesce(sum(movement),0)*CASE loan.direction WHEN 'borrowed' THEN -1 ELSE 1 END)::text,
        'entries',coalesce(jsonb_agg(jsonb_build_object('entry_id',entry_id,'date',financial_date,'movement_minor',movement::text)
        ORDER BY financial_date,entry_id),'[]'::jsonb)) INTO result FROM movements;
    RETURN result;
END;
$$;
REVOKE ALL ON FUNCTION finance_loan_action(uuid,text,jsonb) FROM PUBLIC;
