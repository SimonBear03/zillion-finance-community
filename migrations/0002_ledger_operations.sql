CREATE FUNCTION finance_apply(org text, actor text, op text, args jsonb) RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE
    book uuid := (args->>'book_id')::uuid;
    entry uuid := (args->>'entry_id')::uuid;
    account uuid := (args->>'account_id')::uuid;
    counterparty uuid := (args->>'counter_account_id')::uuid;
    rev bigint;
    result jsonb;
    source_currency finance_currency;
    target_currency finance_currency;
    amount bigint := (args->>'amount_minor')::bigint;
    counter_amount bigint := (args->>'counter_amount_minor')::bigint;
BEGIN
    IF book IS NOT NULL AND NOT EXISTS(SELECT FROM finance_books WHERE id=book AND organization_id=org AND owner_id=actor) THEN
        RAISE NO_DATA_FOUND;
    END IF;
    CASE op
    WHEN 'guide.get' THEN RETURN jsonb_build_object('guide','Select a private Book before accessing accounts and entries. Amounts are integer minor units. Record both sides of a transfer in one operation. Use the original idempotency key to recover an uncertain write.');
    WHEN 'books.create' THEN
        IF NOT EXISTS(SELECT FROM pg_timezone_names WHERE name=args->>'timezone') THEN RAISE EXCEPTION 'invalid timezone'; END IF;
        INSERT INTO finance_books(organization_id,owner_id,name,currency,timezone)
        VALUES(org,actor,args->>'name',args->>'currency',args->>'timezone') RETURNING id INTO book;
        RETURN jsonb_build_object('book_id',book);
    WHEN 'books.list' THEN
        SELECT jsonb_agg(to_jsonb(b) ORDER BY b.id) INTO result FROM
          (SELECT id,name,currency,timezone FROM finance_books WHERE organization_id=org AND owner_id=actor AND (args->>'after_id' IS NULL OR id>(args->>'after_id')::uuid) ORDER BY id LIMIT 100) b;
        RETURN jsonb_build_object('books',coalesce(result,'[]'));
    WHEN 'accounts.create' THEN
        INSERT INTO finance_accounts(book_id,name,kind,currency) VALUES(book,args->>'name',args->>'account_kind',args->>'currency') RETURNING id INTO account;
        RETURN jsonb_build_object('account_id',account);
    WHEN 'accounts.list' THEN
        SELECT jsonb_agg(to_jsonb(a) ORDER BY a.id) INTO result FROM
          (SELECT id,name,kind,currency FROM finance_accounts WHERE book_id=book AND (args->>'after_id' IS NULL OR id>(args->>'after_id')::uuid) ORDER BY id LIMIT 100) a;
        RETURN jsonb_build_object('accounts',coalesce(result,'[]'));
    WHEN 'entries.record','entries.correct' THEN
        SELECT currency INTO STRICT source_currency FROM finance_accounts WHERE book_id=book AND id=account;
        IF counterparty IS NOT NULL THEN
            SELECT currency INTO STRICT target_currency FROM finance_accounts WHERE book_id=book AND id=counterparty;
            IF source_currency=target_currency THEN counter_amount:=coalesce(counter_amount,amount); END IF;
        END IF;
        IF op='entries.record' THEN
            INSERT INTO finance_entries(book_id) VALUES(book) RETURNING id INTO entry;
            rev:=1;
        ELSE
            PERFORM id FROM finance_entries WHERE book_id=book AND id=entry FOR UPDATE;
            IF NOT FOUND THEN RAISE NO_DATA_FOUND; END IF;
            SELECT max(revision) INTO rev FROM finance_entry_revisions WHERE book_id=book AND entry_id=entry;
            IF rev<>(args->>'expected_revision')::bigint THEN RAISE EXCEPTION 'revision conflict' USING ERRCODE='40001'; END IF;
            rev:=rev+1;
        END IF;
        INSERT INTO finance_entry_revisions(book_id,entry_id,revision,kind,financial_date,account_id,currency,amount_minor,counter_account_id,counter_currency,counter_amount_minor,category,memo)
        VALUES(book,entry,rev,args->>'kind',(args->>'date')::date,account,source_currency,amount,counterparty,target_currency,counter_amount,args->>'category',coalesce(args->>'memo',''));
        RETURN jsonb_build_object('entry_id',entry,'revision',rev);
    WHEN 'entries.list' THEN
        SELECT jsonb_agg(to_jsonb(e) ORDER BY e.entry_id) INTO result FROM
          (SELECT * FROM finance_current_entries WHERE book_id=book
            AND (args->>'account_id' IS NULL OR account IN (account_id,counter_account_id))
            AND (args->>'category' IS NULL OR category=args->>'category')
            AND (args->>'kind' IS NULL OR kind=args->>'kind')
            AND (args->>'from' IS NULL OR financial_date>=(args->>'from')::date)
            AND (args->>'to' IS NULL OR financial_date<=(args->>'to')::date)
            AND (args->>'after_id' IS NULL OR entry_id>(args->>'after_id')::uuid) ORDER BY entry_id LIMIT 100) e;
        RETURN jsonb_build_object('entries',coalesce(result,'[]'));
    WHEN 'entries.history' THEN
        SELECT jsonb_agg(to_jsonb(e) ORDER BY revision) INTO result FROM finance_entry_revisions e WHERE book_id=book AND entry_id=entry;
        IF result IS NULL THEN RAISE NO_DATA_FOUND; END IF;
        RETURN jsonb_build_object('revisions',result);
    WHEN 'reports.balances' THEN
        SELECT jsonb_agg(to_jsonb(b) ORDER BY b.id) INTO result FROM
          (SELECT a.id,a.name,a.currency,coalesce(sum(p.signed_minor),0)::text AS balance_minor
           FROM finance_accounts a LEFT JOIN finance_postings p ON (p.book_id,p.account_id)=(a.book_id,a.id) AND p.financial_date<=(args->>'date')::date
           WHERE a.book_id=book GROUP BY a.book_id,a.id) b;
        RETURN jsonb_build_object('as_of',args->>'date','balances',coalesce(result,'[]'));
    ELSE RAISE EXCEPTION 'unknown operation';
    END CASE;
END;
$$;
