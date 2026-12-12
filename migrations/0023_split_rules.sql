CREATE TABLE finance_split_rules (
    book_id uuid NOT NULL,entry_id uuid NOT NULL,revision bigint NOT NULL,rule jsonb NOT NULL,
    PRIMARY KEY(book_id,entry_id,revision),
    FOREIGN KEY(book_id,entry_id,revision) REFERENCES finance_entry_revisions(book_id,entry_id,revision)
);
-- Fixed portions come first. Weighted shares of the remainder are rounded by
-- largest fractional remainder; input order breaks ties (put the payer first).
CREATE FUNCTION finance_calculate_split(b uuid,args jsonb) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    parts jsonb:=args->'participants';
    total bigint:=(args->>'amount_minor')::bigint;
    fixed numeric; weights numeric; percentages integer; weighted integer; n integer;
    shares jsonb; currency_code text;
BEGIN
    SELECT currency INTO STRICT currency_code FROM finance_accounts WHERE book_id=b AND id=(args->>'account_id')::uuid;
    SELECT sum(coalesce((v->>'fixed_minor')::bigint,0)),sum(coalesce((v->>'weight')::bigint,(v->>'percent_bps')::bigint,0)),
        count(*) FILTER(WHERE v ? 'percent_bps'),count(*) FILTER(WHERE v ? 'weight'),count(DISTINCT v->>'line_key')
    INTO fixed,weights,percentages,weighted,n FROM jsonb_array_elements(parts) v;
    IF total<=0 OR fixed>total OR n<>jsonb_array_length(parts) OR (fixed<total AND weights=0)
        OR (percentages>0 AND (weights<>10000 OR weighted>0)) THEN RAISE EXCEPTION 'invalid fixed amounts, weights, percentages or duplicate participant'; END IF;
    IF EXISTS(SELECT FROM jsonb_array_elements(parts) v WHERE num_nonnulls(v->>'account_id',v->>'category')<>1
        OR v->>'line_key' IN ('primary','offset') OR (v ? 'account_id' AND NOT EXISTS(
            SELECT FROM finance_accounts a WHERE a.book_id=b AND a.id=(v->>'account_id')::uuid AND a.id<>(args->>'account_id')::uuid AND a.currency=currency_code))
        OR (v ? 'category' AND NOT EXISTS(SELECT FROM finance_category_aliases al JOIN finance_categories c ON (c.book_id,c.id)=(al.book_id,al.category_id)
            WHERE al.book_id=b AND al.flow='expense' AND al.alias=lower(trim(v->>'category')) AND NOT c.archived)))
    THEN RAISE EXCEPTION 'each participant needs a valid posting destination'; END IF;
    WITH inputs AS (
        SELECT v,idx,coalesce((v->>'fixed_minor')::bigint,0) f,(total-fixed)*coalesce((v->>'weight')::bigint,(v->>'percent_bps')::bigint,0) numerator
        FROM jsonb_array_elements(parts) WITH ORDINALITY p(v,idx)
    ), rounded AS (
        SELECT *,f+coalesce(div(numerator,nullif(weights,0)),0) allocated,
            row_number() OVER(ORDER BY mod(numerator,nullif(weights,0)) DESC,idx) priority FROM inputs
    ), final AS (
        SELECT *,priority<=total-sum(allocated) OVER() extra FROM rounded
    )
    SELECT jsonb_agg((v-ARRAY['fixed_minor','weight','percent_bps'])||jsonb_build_object(
        'amount_minor',allocated+extra::int,'rounding_minor',extra::int,'source',args->>'source') ORDER BY idx) INTO shares FROM final;
    IF EXISTS(SELECT FROM jsonb_array_elements(shares) v WHERE (v->>'amount_minor')::bigint<=0)
    THEN RAISE EXCEPTION 'each posting must receive at least one minor unit'; END IF;
    RETURN jsonb_build_object('currency',currency_code,'amount_minor',total,'participants',parts,'shares',shares,'source',args->>'source');
END;
$$;
REVOKE ALL ON FUNCTION finance_calculate_split(uuid,jsonb) FROM PUBLIC;
