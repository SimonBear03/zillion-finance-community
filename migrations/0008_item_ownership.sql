ALTER TABLE finance_items ALTER COLUMN purchase_id DROP NOT NULL;
ALTER TABLE finance_items ADD COLUMN acquired_on date;
ALTER TABLE finance_items ADD COLUMN acquisition_source text;
ALTER TABLE finance_items ADD COLUMN acquisition_kind text NOT NULL DEFAULT 'purchase'
    CHECK(acquisition_kind IN ('purchase','gift','existing'));
UPDATE finance_items i SET acquired_on=r.financial_date FROM finance_current_entries r
WHERE (r.book_id,r.entry_id)=(i.book_id,i.purchase_id);

CREATE TABLE finance_item_events (
    book_id uuid NOT NULL, item_id uuid NOT NULL, id uuid NOT NULL DEFAULT gen_random_uuid(),
    event_kind text NOT NULL CHECK(event_kind IN ('purchase','repair','upkeep','refund','sale','usage','loan','return','disposal','gift','warranty')),
    event_date date NOT NULL, description text NOT NULL, uses integer CHECK(uses>0),
    PRIMARY KEY(book_id,item_id,id), FOREIGN KEY(book_id,item_id) REFERENCES finance_items(book_id,id),
    CHECK((event_kind='usage')=(uses IS NOT NULL))
);
CREATE UNIQUE INDEX finance_item_one_exit ON finance_item_events(book_id,item_id)
WHERE event_kind IN ('sale','disposal','gift');
CREATE TABLE finance_item_allocations (
    book_id uuid NOT NULL, item_id uuid NOT NULL, event_id uuid NOT NULL, entry_id uuid NOT NULL,line_id uuid NOT NULL,
    native_minor bigint NOT NULL CHECK(native_minor>0),
    PRIMARY KEY(book_id,item_id,event_id,entry_id,line_id),
    FOREIGN KEY(book_id,item_id,event_id) REFERENCES finance_item_events(book_id,item_id,id),
    FOREIGN KEY(book_id,entry_id,line_id) REFERENCES finance_line_identities(book_id,entry_id,id)
);
CREATE INDEX finance_allocated_line ON finance_item_allocations(book_id,entry_id,line_id);
CREATE TABLE finance_item_valuations (
    book_id uuid NOT NULL,item_id uuid NOT NULL,valued_on date NOT NULL,currency finance_currency NOT NULL REFERENCES finance_currencies(code),
    amount_minor bigint NOT NULL CHECK(amount_minor>=0),source text NOT NULL,
    PRIMARY KEY(book_id,item_id,valued_on),FOREIGN KEY(book_id,item_id) REFERENCES finance_items(book_id,id)
);
-- Old multi-item receipts have no trustworthy allocation. A sole item with
-- one classified purchase line can inherit the exact original expense.
INSERT INTO finance_item_events(book_id,item_id,event_kind,event_date,description)
SELECT book_id,id,'purchase',acquired_on,'Migrated purchase link' FROM finance_items WHERE purchase_id IS NOT NULL;
INSERT INTO finance_item_allocations
SELECT i.book_id,i.id,e.id,i.purchase_id,l.logical_id,l.native_minor
FROM finance_items i JOIN finance_item_events e ON (e.book_id,e.item_id)=(i.book_id,i.id)
JOIN finance_current_entries r ON (r.book_id,r.entry_id)=(i.book_id,i.purchase_id)
JOIN finance_posting_lines l ON (l.book_id,l.entry_id,l.revision)=(r.book_id,r.entry_id,r.revision)
JOIN finance_ledger_accounts a ON (a.book_id,a.id)=(l.book_id,l.ledger_account_id)
WHERE a.role='spending' AND l.native_minor>0 AND 1=(SELECT count(*) FROM finance_items i2
    WHERE (i2.book_id,i2.purchase_id)=(i.book_id,i.purchase_id));
CREATE FUNCTION finance_link_item_amount(b uuid,i uuid,ev uuid,event_type text,dt date,args jsonb) RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    eid uuid:=(args->>'entry_id')::uuid;
    lid uuid:=(args->>'line_id')::uuid;
    amt bigint:=(args->>'amount_minor')::bigint;
    available bigint;
BEGIN
    IF eid IS NULL AND lid IS NULL AND amt IS NULL THEN RETURN; END IF;
    IF eid IS NULL OR lid IS NULL OR amt IS NULL OR amt<=0 THEN RAISE EXCEPTION 'entry, line and positive allocation required'; END IF;
    PERFORM id FROM finance_entries WHERE book_id=b AND id=eid FOR UPDATE;
    IF NOT FOUND THEN RAISE NO_DATA_FOUND; END IF;
    SELECT l.native_minor INTO STRICT available
    FROM finance_current_entries r JOIN finance_posting_lines l USING(book_id,entry_id,revision)
    JOIN finance_ledger_accounts a ON (a.book_id,a.id)=(l.book_id,l.ledger_account_id)
    WHERE r.book_id=b AND r.entry_id=eid AND l.logical_id=lid AND r.financial_date=dt
    AND ((event_type IN ('purchase','repair','upkeep') AND a.role='spending' AND l.side='debit') OR
         (event_type IN ('refund','sale') AND a.role IN ('earnings','spending') AND l.side='credit'));
    IF amt>available-(SELECT coalesce(sum(native_minor),0) FROM finance_item_allocations WHERE book_id=b AND entry_id=eid AND line_id=lid)
    THEN RAISE EXCEPTION 'item allocations exceed line'; END IF;
    INSERT INTO finance_item_allocations VALUES(b,i,ev,eid,lid,amt);
END;
$$;

CREATE FUNCTION finance_item_action(b uuid,op text,args jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    i uuid:=(args->>'item_id')::uuid;
    ev uuid;
    dt date:=(args->>'date')::date;
    kind text:=args->>'event_kind';
    rowdata finance_items%ROWTYPE;
    uses integer;
    net numeric;
    days integer;
    unknown_cost boolean;
    currency_code text;
BEGIN
    IF op='items.acquire' THEN
        INSERT INTO finance_items(book_id,name,purchase_id,acquired_on,acquisition_kind,warranty_until,acquisition_source)
        VALUES(b,args->>'name',(args->>'entry_id')::uuid,dt,args->>'acquisition_kind',(args->>'warranty_until')::date,args->>'source')
        RETURNING id INTO i;
        IF args->>'acquisition_kind'='purchase' THEN
            INSERT INTO finance_item_events(book_id,item_id,event_kind,event_date,description)
            VALUES(b,i,'purchase',dt,args->>'source') RETURNING id INTO ev;
            PERFORM finance_link_item_amount(b,i,ev,'purchase',dt,args);
        ELSIF args ?| ARRAY['line_id','entry_id','amount_minor'] THEN RAISE EXCEPTION 'purchase allocation requires purchase';
        END IF;
        RETURN jsonb_build_object('item_id',i,'revision',1);
    END IF;
    IF op='items.inspect' THEN
        SELECT * INTO STRICT rowdata FROM finance_items WHERE book_id=b AND id=i;
        SELECT currency INTO STRICT currency_code FROM finance_books WHERE id=b;
        IF rowdata.acquired_on>dt THEN RAISE EXCEPTION 'date precedes acquisition'; END IF;
        days:=least(dt,coalesce(rowdata.disposed_on,dt))-rowdata.acquired_on+1;
        SELECT coalesce(sum(e.uses),0) INTO uses FROM finance_item_events e WHERE book_id=b AND item_id=i AND event_date<=dt;
        SELECT sum(CASE WHEN e.event_kind IN ('refund','sale') THEN -1 ELSE 1 END *
                    round(l.book_minor::numeric*x.native_minor/nullif(l.native_minor,0))),
               bool_or(x.line_id IS NULL)
        INTO net,unknown_cost FROM finance_item_events e
        LEFT JOIN finance_item_allocations x ON (x.book_id,x.item_id,x.event_id)=(e.book_id,e.item_id,e.id)
        LEFT JOIN finance_current_entries r ON (r.book_id,r.entry_id)=(x.book_id,x.entry_id)
        LEFT JOIN finance_posting_lines l ON (l.book_id,l.entry_id,l.revision,l.logical_id)=(r.book_id,r.entry_id,r.revision,x.line_id)
        WHERE e.book_id=b AND e.item_id=i AND e.event_date<=dt AND e.event_kind IN ('purchase','repair','upkeep','refund','sale');
        IF unknown_cost OR rowdata.acquisition_kind='existing' THEN net:=NULL; END IF;
        IF rowdata.acquisition_kind='gift' AND NOT coalesce(unknown_cost,false) THEN net:=coalesce(net,0); END IF;
        RETURN jsonb_build_object('item',to_jsonb(rowdata),'as_of',dt,'currency',currency_code,'days_owned',days,'uses',uses,
            'net_cost_minor',net::text,'daily_cost_minor',round(net/nullif(days,0),4)::text,
            'cost_per_use_minor',round(net/nullif(uses,0),4)::text,
            'events',coalesce((SELECT jsonb_agg(to_jsonb(e) ORDER BY event_date,id) FROM finance_item_events e
            WHERE e.book_id=b AND e.item_id=i AND e.event_date<=dt),'[]'::jsonb),
            'allocations',coalesce((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.event_id,x.line_id) FROM finance_item_allocations x
            JOIN finance_item_events e ON (x.book_id,x.item_id,x.event_id)=(e.book_id,e.item_id,e.id)
            WHERE e.book_id=b AND e.item_id=i AND e.event_date<=dt),'[]'::jsonb),
            'valuation',(SELECT to_jsonb(v) FROM finance_item_valuations v WHERE v.book_id=b AND v.item_id=i AND valued_on<=dt ORDER BY valued_on DESC LIMIT 1));
    END IF;
    SELECT * INTO STRICT rowdata FROM finance_items WHERE book_id=b AND id=i FOR UPDATE;
    IF rowdata.revision<>(args->>'expected_revision')::bigint THEN RAISE EXCEPTION 'item changed' USING ERRCODE='40001'; END IF;
    IF dt<rowdata.acquired_on OR dt>rowdata.disposed_on THEN RAISE EXCEPTION 'outside ownership dates'; END IF;
    IF op='items.value' THEN
        INSERT INTO finance_item_valuations VALUES(b,i,dt,args->>'currency',(args->>'amount_minor')::bigint,args->>'source');
    ELSE
        IF kind IN ('sale','gift','disposal') AND (rowdata.disposed_on IS NOT NULL OR
            EXISTS(SELECT FROM finance_item_events WHERE book_id=b AND item_id=i AND event_date>dt))
        THEN RAISE EXCEPTION 'invalid disposal date'; END IF;
        INSERT INTO finance_item_events(book_id,item_id,event_kind,event_date,description,uses)
        VALUES(b,i,kind,dt,args->>'source',(args->>'uses')::integer) RETURNING id INTO ev;
        PERFORM finance_link_item_amount(b,i,ev,kind,dt,args);
    END IF;
    UPDATE finance_items SET revision=revision+1,disposed_on=CASE WHEN kind IN ('sale','gift','disposal') THEN dt ELSE disposed_on END
    WHERE book_id=b AND id=i RETURNING revision INTO rowdata.revision;
    RETURN jsonb_build_object('item_id',i,'revision',rowdata.revision,'event_id',ev);
END;
$$;
REVOKE ALL ON FUNCTION finance_link_item_amount(uuid,uuid,uuid,text,date,jsonb),finance_item_action(uuid,text,jsonb) FROM PUBLIC;
-- Keep linked amounts and source classifications valid after corrections.
CREATE FUNCTION finance_validate_allocated_revision() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,public,pg_temp AS $$
BEGIN
    IF EXISTS(SELECT FROM finance_item_allocations x
        JOIN finance_item_events e ON (e.book_id,e.item_id,e.id)=(x.book_id,x.item_id,x.event_id)
        LEFT JOIN finance_posting_lines l ON (l.book_id,l.entry_id,l.revision,l.logical_id)=(x.book_id,x.entry_id,NEW.revision,x.line_id)
        LEFT JOIN finance_ledger_accounts a ON (a.book_id,a.id)=(l.book_id,l.ledger_account_id)
        WHERE (x.book_id,x.entry_id)=(NEW.book_id,NEW.entry_id)
        GROUP BY x.line_id,l.logical_id,l.native_minor,l.currency,e.event_date,l.side,a.role,e.event_kind
        HAVING l.logical_id IS NULL OR NEW.financial_date<>e.event_date
        OR EXISTS(SELECT FROM finance_posting_lines previous WHERE (previous.book_id,previous.entry_id,previous.logical_id)=(NEW.book_id,NEW.entry_id,x.line_id)
            AND previous.revision=NEW.revision-1 AND previous.currency<>l.currency)
        OR (SELECT sum(x2.native_minor) FROM finance_item_allocations x2 WHERE
            (x2.book_id,x2.entry_id,x2.line_id)=(NEW.book_id,NEW.entry_id,x.line_id))>l.native_minor
        OR (e.event_kind IN ('purchase','upkeep','repair') AND (a.role IS DISTINCT FROM 'spending' OR l.side<>'debit'))
        OR (e.event_kind IN ('refund','sale') AND (a.role IS NULL OR a.role NOT IN ('earnings','spending') OR l.side<>'credit')))
    THEN RAISE EXCEPTION 'correction conflicts with item allocation' USING ERRCODE='40001'; END IF;
    RETURN NULL;
END;
$$;
CREATE CONSTRAINT TRIGGER finance_allocations_valid AFTER INSERT ON finance_entry_revisions
DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION finance_validate_allocated_revision();
REVOKE ALL ON FUNCTION finance_validate_allocated_revision() FROM PUBLIC;
