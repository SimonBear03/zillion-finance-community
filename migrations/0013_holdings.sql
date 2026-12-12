-- One position owns a fresh cost-basis asset account. Each disposal captures
-- the individual FIFO lot allocations and the actual journal entries it made.
CREATE TABLE finance_positions (
    book_id uuid NOT NULL,id uuid NOT NULL DEFAULT gen_random_uuid(),
    account_id uuid NOT NULL,symbol text NOT NULL,source text NOT NULL,
    PRIMARY KEY(book_id,id),UNIQUE(book_id,account_id),
    FOREIGN KEY(book_id,account_id) REFERENCES finance_accounts(book_id,id)
);
CREATE TABLE finance_trades (
    book_id uuid NOT NULL,position_id uuid NOT NULL,id uuid NOT NULL DEFAULT gen_random_uuid(),
    sequence bigint GENERATED ALWAYS AS IDENTITY,
    side text NOT NULL CHECK(side IN ('buy','sell')),trade_date date NOT NULL,
    quantity numeric(32,12) NOT NULL CHECK(quantity>0),
    amount_minor bigint NOT NULL CHECK(amount_minor>0),
    fees_minor bigint NOT NULL CHECK(fees_minor>=0),basis_minor bigint NOT NULL CHECK(basis_minor>=0),
    source text NOT NULL,cash_account_id uuid NOT NULL,principal_entry uuid,gain_entry uuid,
    PRIMARY KEY(book_id,position_id,id),UNIQUE(book_id,position_id,sequence),
    FOREIGN KEY(book_id,position_id) REFERENCES finance_positions(book_id,id),
    FOREIGN KEY(book_id,cash_account_id) REFERENCES finance_accounts(book_id,id),
    FOREIGN KEY(book_id,principal_entry) REFERENCES finance_entries(book_id,id),
    FOREIGN KEY(book_id,gain_entry) REFERENCES finance_entries(book_id,id)
);
CREATE TABLE finance_lot_disposals (
    book_id uuid NOT NULL,position_id uuid NOT NULL,sale uuid NOT NULL,purchase uuid NOT NULL,
    quantity numeric(32,12) NOT NULL CHECK(quantity>0),basis_minor bigint NOT NULL CHECK(basis_minor>=0),
    PRIMARY KEY(book_id,position_id,sale,purchase),
    FOREIGN KEY(book_id,position_id,sale) REFERENCES finance_trades(book_id,position_id,id) DEFERRABLE INITIALLY DEFERRED,
    FOREIGN KEY(book_id,position_id,purchase) REFERENCES finance_trades(book_id,position_id,id)
);
CREATE FUNCTION finance_open_lots(b uuid,pos uuid,dt date)
RETURNS TABLE(purchase uuid,trade_date date,sequence bigint,original_quantity numeric,original_basis bigint,quantity numeric,basis_minor numeric)
LANGUAGE sql STABLE AS $$
    SELECT t.id,t.trade_date,t.sequence,t.quantity,t.basis_minor,t.quantity-coalesce(sum(d.quantity),0),t.basis_minor-coalesce(sum(d.basis_minor),0)
    FROM finance_trades t LEFT JOIN (
        SELECT d.* FROM finance_lot_disposals d JOIN finance_trades s ON (s.book_id,s.position_id,s.id)=(d.book_id,d.position_id,d.sale)
        WHERE s.book_id=b AND s.position_id=pos AND s.trade_date<=dt
    ) d ON (d.book_id,d.position_id,d.purchase)=(t.book_id,t.position_id,t.id)
    WHERE t.book_id=b AND t.position_id=pos AND t.side='buy' AND t.trade_date<=dt
    GROUP BY t.book_id,t.position_id,t.id HAVING t.quantity>coalesce(sum(d.quantity),0);
$$;
CREATE FUNCTION finance_position_action(org text,actor text,op text,args jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    b uuid:=(args->>'book_id')::uuid;
    pos uuid:=(args->>'position_id')::uuid;
    cash uuid:=(args->>'account_id')::uuid;
    dt date:=(args->>'date')::date;
    qty numeric:=(args->>'quantity')::numeric;
    gross bigint:=(args->>'amount_minor')::bigint;
    fee bigint:=coalesce((args->>'fees_minor')::bigint,0);
    basis bigint:=0;
    proceeds bigint;
    difference bigint;
    remaining numeric:=qty;
    used numeric;
    used_basis bigint;
    tid uuid:=gen_random_uuid();
    holding uuid;
    principal uuid;
    gain uuid;
    lot record;
    common_args jsonb:=jsonb_build_object('book_id',b,'date',dt,'memo',args->>'source');
    result jsonb;
BEGIN
    IF op='positions.create' THEN
        INSERT INTO finance_accounts(book_id,name,kind,currency) VALUES(b,args->>'name','asset',args->>'currency') RETURNING id INTO holding;
        INSERT INTO finance_positions(book_id,account_id,symbol,source) VALUES(b,holding,args->>'symbol',args->>'source') RETURNING id INTO pos;
        RETURN jsonb_build_object('position_id',pos,'account_id',holding);
    END IF;
    SELECT account_id INTO STRICT holding FROM finance_positions WHERE book_id=b AND id=pos;
    IF op='positions.inspect' THEN
        SELECT jsonb_build_object('position_id',pos,'account_id',holding,'as_of',dt,
            'lots',coalesce(jsonb_agg(to_jsonb(l) ORDER BY l.trade_date,l.sequence),'[]'::jsonb),
            'quantity',coalesce(sum(l.quantity),0)::text,'basis_minor',coalesce(sum(l.basis_minor),0)::text)
        INTO result FROM finance_open_lots(b,pos,dt) l;
        RETURN result||jsonb_build_object('trades',coalesce((SELECT jsonb_agg(to_jsonb(t) ORDER BY t.trade_date,t.sequence)
            FROM finance_trades t WHERE t.book_id=b AND t.position_id=pos AND t.trade_date<=dt),'[]'::jsonb));
    END IF;
    IF qty<=0 OR gross<=0 OR fee<0 OR EXISTS(SELECT FROM finance_trades t WHERE t.book_id=b AND t.position_id=pos AND t.trade_date>dt)
    THEN RAISE EXCEPTION 'positive trade amounts and chronological trade dates required'; END IF;
    PERFORM a.id FROM finance_accounts a JOIN finance_accounts h ON h.book_id=b AND h.id=holding AND a.currency=h.currency
    WHERE a.book_id=b AND a.id=cash AND a.kind IN ('bank','cash');
    IF NOT FOUND THEN RAISE EXCEPTION 'same currency settlement cash account required'; END IF;
    IF args->>'side'='buy' THEN
        basis:=gross+fee;
        principal:=(finance_ledger(org,actor,'entries.record',common_args||jsonb_build_object(
            'kind','transfer','account_id',cash,'counter_account_id',holding,'amount_minor',basis))->>'entry_id')::uuid;
    ELSE
        IF fee>gross THEN RAISE EXCEPTION 'sale fees exceed proceeds'; END IF;
        proceeds:=gross-fee;
        FOR lot IN SELECT * FROM finance_open_lots(b,pos,dt) ORDER BY trade_date,sequence LOOP
            used:=least(remaining,lot.quantity);
            -- Cumulative rounding makes splitting a disposal preserve its total basis.
            used_basis:=lot.basis_minor-round(lot.basis_minor*(lot.quantity-used)/lot.quantity);
            INSERT INTO finance_lot_disposals VALUES(b,pos,tid,lot.purchase,used,used_basis);
            basis:=basis+used_basis;
            remaining:=remaining-used;
            EXIT WHEN remaining=0;
        END LOOP;
        IF remaining>0 THEN RAISE EXCEPTION 'insufficient units'; END IF;
        IF basis>0 THEN
            principal:=(finance_ledger(org,actor,'entries.record',common_args||jsonb_build_object(
                'kind','transfer','account_id',holding,'counter_account_id',cash,'amount_minor',basis))->>'entry_id')::uuid;
        END IF;
        difference:=proceeds-basis;
        IF difference<>0 THEN
            gain:=(finance_ledger(org,actor,'entries.record',common_args||jsonb_build_object(
                'kind',CASE WHEN difference>0 THEN 'income' ELSE 'expense' END,'account_id',cash,
                'category',CASE WHEN difference>0 THEN 'Investment gains' ELSE 'Investment losses' END,
                'amount_minor',abs(difference)))->>'entry_id')::uuid;
        END IF;
    END IF;
    INSERT INTO finance_trades(book_id,position_id,id,side,trade_date,quantity,amount_minor,fees_minor,basis_minor,source,cash_account_id,principal_entry,gain_entry)
    VALUES(b,pos,tid,args->>'side',dt,qty,gross,fee,basis,args->>'source',cash,principal,gain);
    RETURN jsonb_build_object('trade_id',tid,'basis_minor',basis::text,'principal_entry_id',principal,'gain_entry_id',gain);
END;
$$;
REVOKE ALL ON FUNCTION finance_position_action(text,text,text,jsonb),finance_open_lots(uuid,uuid,date) FROM PUBLIC;
