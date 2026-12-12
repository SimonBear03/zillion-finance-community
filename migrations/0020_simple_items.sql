-- Keep the original simple purchase and disposal operations on the item
-- lifecycle. Ambiguous purchases require an explicit allocation.
CREATE FUNCTION finance_simple_item(b uuid,op text,args jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    purchase uuid:=(args->>'entry_id')::uuid;
    item uuid:=(args->>'item_id')::uuid;
    current_revision bigint:=(args->>'expected_revision')::bigint;
    source_line record;
    result jsonb;
    dt date:=(args->>'date')::date;
    ev uuid;
BEGIN
    IF op='items.register' OR purchase IS NOT NULL THEN
        BEGIN
            SELECT l.logical_id,l.native_minor,r.financial_date INTO STRICT source_line
            FROM finance_posting_lines l JOIN finance_current_entries r USING(book_id,entry_id,revision)
            JOIN finance_ledger_accounts a ON (a.book_id,a.id)=(l.book_id,l.ledger_account_id)
            WHERE l.book_id=b AND l.entry_id=purchase AND a.role='spending'
            AND r.kind=CASE WHEN op='items.register' THEN 'expense' ELSE 'refund' END;
        EXCEPTION WHEN TOO_MANY_ROWS THEN RAISE EXCEPTION 'select and allocate the purchase or refund line';
        END;
        IF EXISTS(SELECT FROM finance_item_allocations WHERE book_id=b AND entry_id=purchase AND line_id=source_line.logical_id)
        THEN RAISE EXCEPTION 'select a line and an available amount'; END IF;
    END IF;
    IF op='items.register' THEN
        RETURN finance_item_action(b,'items.acquire',args||jsonb_build_object('date',source_line.financial_date,
            'acquisition_kind','purchase','line_id',source_line.logical_id,'amount_minor',source_line.native_minor,'source','Linked purchase'));
    END IF;
    IF purchase IS NOT NULL THEN
        IF source_line.financial_date>dt THEN RAISE EXCEPTION 'refund follows disposal date'; END IF;
        -- Register refund and disposal in one transaction and one public revision.
        PERFORM id FROM finance_items WHERE book_id=b AND id=item AND acquired_on<=source_line.financial_date AND revision=current_revision FOR UPDATE;
        IF NOT FOUND THEN RAISE EXCEPTION 'item conflict' USING ERRCODE='40001'; END IF;
        INSERT INTO finance_item_events(book_id,item_id,event_date,event_kind,description)
        VALUES(b,item,source_line.financial_date,'refund','Linked refund') RETURNING id INTO ev;
        PERFORM finance_link_item_amount(b,item,ev,'refund',source_line.financial_date,
            args||jsonb_build_object('line_id',source_line.logical_id,'amount_minor',source_line.native_minor));
        UPDATE finance_items SET refund_id=purchase WHERE book_id=b AND id=item;
    END IF;
    RETURN finance_item_action(b,'items.event',(args-'entry_id')||jsonb_build_object('event_kind','disposal','source','Recorded disposal'));
END;
$$;
REVOKE ALL ON FUNCTION finance_simple_item(uuid,text,jsonb) FROM PUBLIC;
CREATE OR REPLACE FUNCTION finance_apply(org text,actor text,op text,args jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE b uuid:=(args->>'book_id')::uuid;
BEGIN
    IF op IN ('items.include_in_wealth','items.register','items.dispose') THEN
        PERFORM id FROM finance_books WHERE id=b AND owner_id=actor AND organization_id=org;
        IF NOT FOUND THEN RAISE NO_DATA_FOUND; END IF;
        IF op='items.include_in_wealth' THEN RETURN finance_item_wealth_choice(b,args); END IF;
        RETURN finance_simple_item(b,op,args);
    END IF;
    RETURN finance_book_action(org,actor,op,args);
END;
$$;
