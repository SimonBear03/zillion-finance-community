CREATE TABLE finance_stock_splits (
    book_id uuid NOT NULL,position_id uuid NOT NULL,id uuid NOT NULL DEFAULT gen_random_uuid(),
    effective date NOT NULL,numerator integer NOT NULL CHECK(numerator>0),denominator integer NOT NULL CHECK(denominator>0),
    source text NOT NULL,PRIMARY KEY(book_id,position_id,id),FOREIGN KEY(book_id,position_id) REFERENCES finance_positions(book_id,id)
);
CREATE TABLE finance_split_lots (
    book_id uuid NOT NULL,position_id uuid NOT NULL,split_id uuid NOT NULL,purchase uuid NOT NULL,
    unit_change numeric(32,12) NOT NULL,
    PRIMARY KEY(book_id,position_id,split_id,purchase),
    FOREIGN KEY(book_id,position_id,split_id) REFERENCES finance_stock_splits(book_id,position_id,id),
    FOREIGN KEY(book_id,position_id,purchase) REFERENCES finance_trades(book_id,position_id,id)
);
CREATE OR REPLACE FUNCTION finance_open_lots(b uuid,pos uuid,dt date)
RETURNS TABLE(purchase uuid,trade_date date,sequence bigint,original_quantity numeric,original_basis bigint,quantity numeric,basis_minor numeric)
LANGUAGE sql STABLE AS $$
    SELECT t.id,t.trade_date,t.sequence,
        t.quantity,t.basis_minor,available.units,available.basis
    FROM finance_trades t LEFT JOIN LATERAL (
        SELECT sum(d.quantity) qty,sum(d.basis_minor) cost FROM finance_lot_disposals d JOIN finance_trades s
        ON (s.book_id,s.position_id,s.id)=(d.book_id,d.position_id,d.sale)
        WHERE (d.book_id,d.position_id,d.purchase)=(t.book_id,t.position_id,t.id) AND s.trade_date<=dt
    ) used ON true LEFT JOIN LATERAL (
        SELECT sum(l.unit_change) qty FROM finance_split_lots l JOIN finance_stock_splits s ON
        (s.book_id,s.position_id,s.id)=(l.book_id,l.position_id,l.split_id)
        WHERE (l.book_id,l.position_id,l.purchase)=(t.book_id,t.position_id,t.id) AND s.effective<=dt
    ) changes ON true CROSS JOIN LATERAL (
        SELECT t.quantity+coalesce(changes.qty,0)-coalesce(used.qty,0) units,t.basis_minor-coalesce(used.cost,0) basis
    ) available WHERE t.book_id=b AND t.position_id=pos AND t.side='buy' AND t.trade_date<=dt AND available.units>0;
$$;
CREATE FUNCTION finance_position_split(b uuid,args jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    pos uuid:=(args->>'position_id')::uuid;
    dt date:=(args->>'date')::date;
    numerator integer:=(args->>'numerator')::integer;
    denominator integer:=(args->>'denominator')::integer;
    split uuid;
    lot record;
    units numeric;
BEGIN
    PERFORM id FROM finance_positions WHERE book_id=b AND id=pos;
    IF NOT FOUND THEN RAISE NO_DATA_FOUND; END IF;
    IF numerator=denominator OR EXISTS(SELECT FROM finance_trades WHERE book_id=b AND position_id=pos AND trade_date>dt)
        OR EXISTS(SELECT FROM finance_stock_splits WHERE book_id=b AND position_id=pos AND effective>dt)
    THEN RAISE EXCEPTION 'invalid or out of sequence split'; END IF;
    INSERT INTO finance_stock_splits(book_id,position_id,effective,numerator,denominator,source)
    VALUES(b,pos,dt,numerator,denominator,args->>'source') RETURNING id INTO split;
    FOR lot IN SELECT * FROM finance_open_lots(b,pos,dt) LOOP
        units:=round(lot.quantity*numerator/denominator,12);
        IF units*denominator<>lot.quantity*numerator THEN RAISE EXCEPTION 'fractional settlement terms required'; END IF;
        INSERT INTO finance_split_lots VALUES(b,pos,split,lot.purchase,units-lot.quantity);
    END LOOP;
    IF NOT FOUND THEN RAISE EXCEPTION 'no units held on split date'; END IF;
    RETURN jsonb_build_object('split_id',split,'position_id',pos);
END;
$$;
REVOKE ALL ON FUNCTION finance_position_split(uuid,jsonb) FROM PUBLIC;
