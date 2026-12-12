CREATE TABLE finance_item_wealth_choices (
    book_id uuid NOT NULL,item_id uuid NOT NULL,effective date NOT NULL,sequence bigint GENERATED ALWAYS AS IDENTITY,
    included boolean NOT NULL,source text NOT NULL,
    PRIMARY KEY(book_id,item_id,effective,sequence),
    FOREIGN KEY(book_id,item_id) REFERENCES finance_items(book_id,id)
);
CREATE FUNCTION finance_item_wealth_choice(b uuid,args jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE item finance_items%ROWTYPE; dt date:=(args->>'date')::date;
BEGIN
    SELECT * INTO STRICT item FROM finance_items WHERE book_id=b AND id=(args->>'item_id')::uuid FOR UPDATE;
    IF item.revision<>(args->>'expected_revision')::bigint THEN RAISE EXCEPTION 'item changed' USING ERRCODE='40001'; END IF;
    IF dt<item.acquired_on OR dt>=item.disposed_on THEN RAISE EXCEPTION 'outside ownership dates'; END IF;
    INSERT INTO finance_item_wealth_choices(book_id,item_id,effective,included,source) VALUES(b,item.id,dt,(args->>'enabled')::boolean,args->>'source');
    UPDATE finance_items SET revision=revision+1 WHERE book_id=b AND id=item.id;
    RETURN jsonb_build_object('item_id',item.id,'revision',item.revision+1,'effective',dt,'included',args->'enabled');
END;
$$;
ALTER FUNCTION finance_wealth(uuid,date) RENAME TO finance_account_wealth;
CREATE FUNCTION finance_wealth(b uuid,dt date) RETURNS jsonb LANGUAGE sql STABLE AS $$
    WITH accounts AS (SELECT finance_account_wealth(b,dt) result),
    items AS (
        SELECT i.id item_id,i.name,v.currency,v.amount_minor,v.valued_on,v.source,
            CASE WHEN v.currency=bk.currency THEN 1 ELSE fx.reporting_minor_per_source_minor END rate,
            fx.observed_on
        FROM finance_items i JOIN finance_books bk ON bk.id=i.book_id
        JOIN LATERAL (SELECT c.included FROM finance_item_wealth_choices c WHERE c.book_id=b AND c.item_id=i.id AND c.effective<=dt
            ORDER BY c.effective DESC,c.sequence DESC LIMIT 1) choice ON choice.included
        LEFT JOIN LATERAL (SELECT v.* FROM finance_item_valuations v WHERE v.book_id=b AND v.item_id=i.id AND v.valued_on<=dt
            ORDER BY v.valued_on DESC LIMIT 1) v ON true
        LEFT JOIN LATERAL (SELECT r.* FROM finance_rates r WHERE r.book_id=b AND r.currency=v.currency AND r.observed_on<=dt
            ORDER BY r.observed_on DESC LIMIT 1) fx ON true
        WHERE i.book_id=b AND i.acquired_on<=dt AND (i.disposed_on IS NULL OR i.disposed_on>dt)
    )
    SELECT result||jsonb_build_object('possessions',coalesce((SELECT jsonb_agg(to_jsonb(i) ORDER BY i.item_id) FROM items i),'[]'::jsonb),
        'accounts_minor',result->'total_minor','total_minor',CASE WHEN NOT EXISTS(SELECT FROM items WHERE amount_minor IS NULL OR (amount_minor<>0 AND rate IS NULL))
        THEN ((result->>'total_minor')::numeric+coalesce((SELECT sum(round(amount_minor*rate)) FROM items),0))::text END)
    FROM accounts;
$$;
REVOKE ALL ON FUNCTION finance_wealth(uuid,date),finance_item_wealth_choice(uuid,jsonb) FROM PUBLIC;
ALTER FUNCTION finance_apply(text,text,text,jsonb) RENAME TO finance_book_action;
CREATE FUNCTION finance_apply(org text,actor text,op text,args jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
    IF op='items.include_in_wealth' THEN
        PERFORM id FROM finance_books WHERE id=(args->>'book_id')::uuid AND owner_id=actor AND organization_id=org;
        IF NOT FOUND THEN RAISE NO_DATA_FOUND; END IF;
        RETURN finance_item_wealth_choice((args->>'book_id')::uuid,args);
    END IF;
    RETURN finance_book_action(org,actor,op,args);
END;
$$;
REVOKE ALL ON FUNCTION finance_apply(text,text,text,jsonb) FROM PUBLIC;
