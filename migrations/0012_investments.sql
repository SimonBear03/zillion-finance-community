-- A statement value covers the entire selected asset account, including its
-- cash if the broker includes cash. Other accounts retain their ledger value.
CREATE TABLE finance_investment_values (
    book_id uuid NOT NULL,account_id uuid NOT NULL,observed_on date NOT NULL,
    amount_minor bigint NOT NULL CHECK(amount_minor>=0),
    source text NOT NULL CHECK(length(trim(source))>0),
    revision bigint NOT NULL CHECK(revision>0),
    PRIMARY KEY(book_id,account_id,observed_on,revision),
    FOREIGN KEY(book_id,account_id) REFERENCES finance_accounts(book_id,id)
);
CREATE FUNCTION finance_investment_value(b uuid,args jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    a uuid:=(args->>'account_id')::uuid;
    dt date:=(args->>'date')::date;
    previous bigint;
BEGIN
    PERFORM id FROM finance_accounts WHERE book_id=b AND id=a AND kind='asset';
    IF NOT FOUND THEN RAISE NO_DATA_FOUND; END IF;
    SELECT coalesce(max(revision),0) INTO previous FROM finance_investment_values WHERE book_id=b AND account_id=a AND observed_on=dt;
    IF previous<>coalesce((args->>'expected_revision')::bigint,0) THEN RAISE EXCEPTION 'valuation changed' USING ERRCODE='40001'; END IF;
    INSERT INTO finance_investment_values VALUES(b,a,dt,(args->>'amount_minor')::bigint,args->>'source',previous+1);
    RETURN jsonb_build_object('account_id',a,'date',dt,'revision',previous+1);
END;
$$;
CREATE FUNCTION finance_wealth(b uuid,dt date) RETURNS jsonb LANGUAGE sql STABLE AS $$
WITH facts AS (
    SELECT a.id account_id,a.currency,bk.currency base,
        coalesce(sum(p.signed_minor),0) ledger_minor,v.amount_minor statement_minor,v.observed_on statement_date,v.source,
        coalesce(sum(p.signed_minor) FILTER(WHERE p.financial_date>v.observed_on),0) subsequent_movement_minor
    FROM finance_accounts a JOIN finance_books bk ON bk.id=a.book_id
    LEFT JOIN finance_postings p ON (p.book_id,p.account_id)=(a.book_id,a.id) AND p.financial_date<=dt
    LEFT JOIN LATERAL (SELECT * FROM finance_investment_values iv WHERE iv.book_id=b AND iv.account_id=a.id
        AND iv.observed_on<=dt ORDER BY iv.observed_on DESC,iv.revision DESC LIMIT 1) v ON true
    WHERE a.book_id=b GROUP BY a.id,a.currency,bk.currency,v.amount_minor,v.observed_on,v.source
), valued AS (
    SELECT f.*,coalesce(statement_minor+subsequent_movement_minor,ledger_minor) amount,
        CASE WHEN f.currency=f.base THEN 1 ELSE r.reporting_minor_per_source_minor END rate,r.observed_on
    FROM facts f LEFT JOIN LATERAL (SELECT * FROM finance_rates WHERE book_id=b AND currency=f.currency AND observed_on<=dt ORDER BY observed_on DESC LIMIT 1) r ON true
)
SELECT jsonb_build_object('as_of',dt,'currency',(SELECT currency FROM finance_books WHERE id=b),
    'total_minor',CASE WHEN count(*) FILTER(WHERE amount<>0 AND rate IS NULL)=0 THEN
        coalesce((SELECT sum(round(t.amount*t.rate)) FROM (SELECT currency,rate,sum(amount) amount FROM valued GROUP BY currency,rate) t),0)::text END,
    'valuations',coalesce(jsonb_agg(to_jsonb(valued) ORDER BY account_id),'[]'::jsonb)) FROM valued;
$$;
REVOKE ALL ON FUNCTION finance_investment_value(uuid,jsonb),finance_wealth(uuid,date) FROM PUBLIC;
