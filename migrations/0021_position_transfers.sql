ALTER TABLE finance_trades DROP CONSTRAINT finance_trades_side_check;
ALTER TABLE finance_trades ADD CHECK(side IN ('buy','sell','transfer_in','transfer_out'));
ALTER TABLE finance_trades DROP CONSTRAINT finance_trades_amount_minor_check;
ALTER TABLE finance_trades ADD CHECK(CASE WHEN side IN ('buy','sell') THEN amount_minor>0 ELSE amount_minor=0 END);
ALTER TABLE finance_trades ADD COLUMN acquired_on date;
ALTER TABLE finance_trades ADD COLUMN original_purchase uuid;
ALTER TABLE finance_trades ADD COLUMN transfer_id uuid;
CREATE OR REPLACE FUNCTION finance_open_lots(b uuid,pos uuid,dt date)
RETURNS TABLE(purchase uuid,trade_date date,sequence bigint,original_quantity numeric,original_basis bigint,quantity numeric,basis_minor numeric)
LANGUAGE sql STABLE AS $$
    SELECT t.id,coalesce(t.acquired_on,t.trade_date),t.sequence,t.quantity,t.basis_minor,available.units,available.basis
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
    ) available WHERE t.book_id=b AND t.position_id=pos AND t.side IN ('buy','transfer_in') AND t.trade_date<=dt AND available.units>0;
$$;
CREATE FUNCTION finance_position_transfer(org text,actor text,args jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    b uuid:=(args->>'book_id')::uuid;
    src uuid:=(args->>'position_id')::uuid;
    dest uuid:=(args->>'destination_id')::uuid;
    dt date:=(args->>'date')::date;
    source_account uuid;
    destination_account uuid;
    qty numeric:=(args->>'quantity')::numeric;
    remaining numeric:=qty;
    used numeric;
    cost bigint;
    total bigint:=0;
    transfer uuid:=gen_random_uuid();
    entry uuid;
    lot record;
BEGIN
    SELECT s.account_id,d.account_id INTO STRICT source_account,destination_account
    FROM finance_positions s JOIN finance_positions d ON d.book_id=s.book_id AND d.symbol=s.symbol
    JOIN finance_accounts a ON (a.book_id,a.id)=(s.book_id,s.account_id)
    JOIN finance_accounts a2 ON (a2.book_id,a2.id)=(d.book_id,d.account_id) AND a.currency=a2.currency
    WHERE s.book_id=b AND s.id=src AND d.id=dest AND src<>dest;
    IF qty<=0 OR EXISTS(SELECT FROM finance_trades WHERE book_id=b AND position_id IN(src,dest) AND trade_date>dt)
        OR EXISTS(SELECT FROM finance_stock_splits WHERE book_id=b AND position_id IN(src,dest) AND effective>dt)
    THEN RAISE EXCEPTION 'invalid transfer quantity or chronology'; END IF;
    FOR lot IN SELECT * FROM finance_open_lots(b,src,dt) ORDER BY trade_date,sequence LOOP
        used:=least(remaining,lot.quantity);
        cost:=lot.basis_minor-round(lot.basis_minor*(lot.quantity-used)/lot.quantity);
        INSERT INTO finance_lot_disposals VALUES(b,src,transfer,lot.purchase,used,cost);
        INSERT INTO finance_trades(book_id,position_id,side,trade_date,quantity,amount_minor,fees_minor,basis_minor,source,cash_account_id,acquired_on,original_purchase,transfer_id)
        SELECT b,dest,'transfer_in',dt,used,0,0,cost,args->>'source',source_account,lot.trade_date,coalesce(t.original_purchase,t.id),transfer
        FROM finance_trades t WHERE t.book_id=b AND t.position_id=src AND t.id=lot.purchase;
        total:=total+cost;
        remaining:=remaining-used;
        EXIT WHEN remaining=0;
    END LOOP;
    IF remaining>0 THEN RAISE EXCEPTION 'insufficient units'; END IF;
    IF total>0 THEN
        entry:=(finance_ledger(org,actor,'entries.record',jsonb_build_object('book_id',b,'date',dt,'kind','transfer',
            'account_id',source_account,'counter_account_id',destination_account,'amount_minor',total,'memo',args->>'source'))->>'entry_id')::uuid;
    END IF;
    INSERT INTO finance_trades(book_id,position_id,id,side,trade_date,quantity,amount_minor,fees_minor,basis_minor,source,cash_account_id,principal_entry,transfer_id)
    VALUES(b,src,transfer,'transfer_out',dt,qty,0,0,total,args->>'source',destination_account,entry,transfer);
    RETURN jsonb_build_object('transfer_id',transfer,'entry_id',entry,'basis_minor',total::text);
END;
$$;
REVOKE ALL ON FUNCTION finance_position_transfer(text,text,jsonb) FROM PUBLIC;
-- Guard the normal write routes as well, including imports and corrections.
-- A position's journal balance must equal the remaining basis of its lots.
CREATE FUNCTION finance_position_basis_check() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,public,pg_temp AS $$
DECLARE pos record; dt date;
BEGIN
    SELECT financial_date INTO dt FROM finance_entry_revisions WHERE (book_id,entry_id,revision)=(NEW.book_id,NEW.entry_id,NEW.revision);
    FOR pos IN SELECT DISTINCT p.id,p.account_id FROM finance_posting_lines l
        JOIN finance_ledger_accounts a ON (a.book_id,a.id)=(l.book_id,l.ledger_account_id)
        JOIN finance_positions p ON (p.book_id,p.account_id)=(a.book_id,a.account_id)
        WHERE l.book_id=NEW.book_id AND l.entry_id=NEW.entry_id LOOP
        IF (SELECT coalesce(sum(signed_minor),0) FROM finance_postings WHERE book_id=NEW.book_id AND account_id=pos.account_id AND financial_date<=dt)
            <>(SELECT coalesce(sum(basis_minor),0) FROM finance_open_lots(NEW.book_id,pos.id,dt))
        THEN RAISE EXCEPTION 'use a position operation to change investment basis' USING ERRCODE='23514'; END IF;
    END LOOP;
    RETURN NULL;
END;
$$;
CREATE CONSTRAINT TRIGGER finance_position_basis_valid AFTER INSERT ON finance_entry_revisions
DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION finance_position_basis_check();
REVOKE ALL ON FUNCTION finance_position_basis_check() FROM PUBLIC;
CREATE OR REPLACE FUNCTION finance_apply(org text,actor text,op text,args jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE b uuid:=(args->>'book_id')::uuid;
BEGIN
    IF op IN ('items.include_in_wealth','items.register','items.dispose','positions.transfer') THEN
        PERFORM id FROM finance_books WHERE id=b AND owner_id=actor AND organization_id=org;
        IF NOT FOUND THEN RAISE NO_DATA_FOUND; END IF;
        IF op='positions.transfer' THEN RETURN finance_position_transfer(org,actor,args); END IF;
        IF op='items.include_in_wealth' THEN RETURN finance_item_wealth_choice(b,args); END IF;
        RETURN finance_simple_item(b,op,args);
    END IF;
    RETURN finance_book_action(org,actor,op,args);
END;
$$;
