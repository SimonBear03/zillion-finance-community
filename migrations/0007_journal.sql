-- Ledger accounts map each user account to its accounting identity. Nominal
-- accounts exist only in the ledger, and do not appear in wallet balances.
CREATE TABLE finance_ledger_accounts (
    book_id uuid NOT NULL REFERENCES finance_books, id uuid NOT NULL DEFAULT gen_random_uuid(),
    account_id uuid, role text, class text NOT NULL CHECK(class IN ('asset','liability','equity','income','expense')),
    PRIMARY KEY(book_id,id), UNIQUE(book_id,account_id), UNIQUE(book_id,role),
    FOREIGN KEY(book_id,account_id) REFERENCES finance_accounts(book_id,id),
    CHECK ((account_id IS NULL) <> (role IS NULL))
);

CREATE FUNCTION finance_seed_journal(b uuid) RETURNS void LANGUAGE sql AS $$
    INSERT INTO finance_ledger_accounts(book_id,role,class)
    VALUES(b,'opening_equity','equity'),(b,'earnings','income'),(b,'spending','expense')
    ON CONFLICT (book_id,role) DO NOTHING;
$$;
CREATE FUNCTION finance_seed_book_trigger() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public,pg_temp AS $$
BEGIN
    PERFORM finance_seed_journal(NEW.id);
    RETURN NEW;
END;
$$;
CREATE TRIGGER finance_seed_book AFTER INSERT ON finance_books
FOR EACH ROW EXECUTE FUNCTION finance_seed_book_trigger();

CREATE FUNCTION finance_map_account_trigger() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public,pg_temp AS $$
BEGIN
    INSERT INTO finance_ledger_accounts(book_id,account_id,class)
    VALUES(NEW.book_id,NEW.id,CASE WHEN NEW.kind IN ('credit','liability') THEN 'liability' ELSE 'asset' END);
    RETURN NEW;
END;
$$;
CREATE TRIGGER finance_map_account AFTER INSERT ON finance_accounts
FOR EACH ROW EXECUTE FUNCTION finance_map_account_trigger();

SELECT finance_seed_journal(id) FROM finance_books;
INSERT INTO finance_ledger_accounts(book_id,account_id,class)
SELECT book_id,id,CASE WHEN kind IN ('credit','liability') THEN 'liability' ELSE 'asset' END FROM finance_accounts;

-- Candidate revisions predate actor capture. Leave those facts unknown.
ALTER TABLE finance_entry_revisions ADD COLUMN recorded_by text;
ALTER TABLE finance_entry_revisions ALTER COLUMN recorded_by SET DEFAULT nullif(current_setting('finance.actor',true),'');
CREATE TABLE finance_line_identities (
    book_id uuid NOT NULL, entry_id uuid NOT NULL, slot text NOT NULL, id uuid NOT NULL DEFAULT gen_random_uuid(),
    PRIMARY KEY(book_id,entry_id,slot), UNIQUE(book_id,entry_id,id),
    FOREIGN KEY(book_id,entry_id) REFERENCES finance_entries(book_id,id)
);
CREATE TABLE finance_posting_lines (
    book_id uuid NOT NULL, entry_id uuid NOT NULL, revision bigint NOT NULL, line_no integer NOT NULL CHECK(line_no>0),
    logical_id uuid NOT NULL, ledger_account_id uuid NOT NULL,
    category text, fact_source text, tags text[] NOT NULL DEFAULT ARRAY[]::text[],
    side text NOT NULL CHECK(side IN ('debit','credit')), currency finance_currency NOT NULL REFERENCES finance_currencies(code),
    native_minor bigint NOT NULL CHECK(native_minor>=0),
    book_minor bigint NOT NULL CHECK(book_minor>=0), conversion_basis text NOT NULL,
    PRIMARY KEY(book_id,entry_id,revision,line_no), UNIQUE(book_id,entry_id,revision,logical_id),
    FOREIGN KEY(book_id,ledger_account_id) REFERENCES finance_ledger_accounts(book_id,id),
    FOREIGN KEY(book_id,entry_id,logical_id) REFERENCES finance_line_identities(book_id,entry_id,id),
    FOREIGN KEY(book_id,entry_id,revision) REFERENCES finance_entry_revisions(book_id,entry_id,revision)
);
CREATE INDEX finance_lines_by_account ON finance_posting_lines(book_id,ledger_account_id,entry_id,revision);

CREATE FUNCTION finance_balance_revision() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public,pg_temp AS $$
DECLARE
    distinct_accounts int;
    imbalance numeric;
BEGIN
    SELECT count(DISTINCT ledger_account_id),sum(CASE side WHEN 'debit' THEN book_minor ELSE -book_minor END)
    INTO distinct_accounts,imbalance FROM finance_posting_lines
    WHERE (book_id,entry_id,revision)=(NEW.book_id,NEW.entry_id,NEW.revision);
    IF distinct_accounts<2 OR imbalance IS DISTINCT FROM 0::numeric THEN
        RAISE EXCEPTION 'unbalanced revision' USING ERRCODE='23514';
    END IF;
    RETURN NULL;
END;
$$;
CREATE CONSTRAINT TRIGGER finance_header_balanced AFTER INSERT ON finance_entry_revisions
DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION finance_balance_revision();
CREATE CONSTRAINT TRIGGER finance_lines_balanced AFTER INSERT ON finance_posting_lines
DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION finance_balance_revision();

CREATE FUNCTION finance_build_lines(r finance_entry_revisions, explicit_value bigint) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    base finance_currency;
    source_account uuid;
    other_account uuid;
    value_minor bigint;
    basis text;
    first_debit boolean := r.kind IN ('income','refund','opening') AND r.amount_minor>=0;
    rate finance_rates%ROWTYPE;
    splits jsonb := nullif(current_setting('finance.splits',true),'')::jsonb;
    split jsonb;
    split_value bigint;
    prior_native bigint := 0;
    prior_value bigint := 0;
    next_value bigint;
    line integer := 1;
    logical uuid;
    target uuid;
BEGIN
    SELECT currency INTO STRICT base FROM finance_books WHERE id=r.book_id;
    SELECT id INTO STRICT source_account FROM finance_ledger_accounts WHERE book_id=r.book_id AND account_id=r.account_id;
    IF r.counter_account_id IS NOT NULL THEN
        SELECT id INTO STRICT other_account FROM finance_ledger_accounts WHERE book_id=r.book_id AND account_id=r.counter_account_id;
    ELSE
        SELECT id INTO STRICT other_account FROM finance_ledger_accounts WHERE book_id=r.book_id AND
            role=CASE r.kind WHEN 'income' THEN 'earnings' WHEN 'opening' THEN 'opening_equity' ELSE 'spending' END;
    END IF;
    IF r.currency=base THEN value_minor:=abs(r.amount_minor); basis:='native';
    ELSIF r.counter_currency=base THEN value_minor:=r.counter_amount_minor; basis:='settlement';
    ELSIF explicit_value IS NOT NULL THEN value_minor:=explicit_value; basis:='supplied';
    ELSE
        SELECT * INTO rate FROM finance_rates WHERE book_id=r.book_id AND currency=r.currency
        AND observed_on<=r.financial_date ORDER BY observed_on DESC LIMIT 1;
        IF NOT FOUND THEN RAISE EXCEPTION 'book_amount_minor or dated exchange rate required' USING ERRCODE='22023'; END IF;
        value_minor:=round(abs(r.amount_minor)*rate.reporting_minor_per_source_minor);
        basis:=format('rate:%s:%s:%s',rate.currency,rate.observed_on,rate.reporting_minor_per_source_minor);
    END IF;
    IF explicit_value IS NOT NULL AND explicit_value<>value_minor THEN RAISE EXCEPTION 'conflicting reporting amount'; END IF;
    INSERT INTO finance_line_identities(book_id,entry_id,slot) VALUES(r.book_id,r.entry_id,'primary'),(r.book_id,r.entry_id,'offset')
    ON CONFLICT DO NOTHING;
    INSERT INTO finance_posting_lines(book_id,entry_id,revision,line_no,logical_id,ledger_account_id,side,currency,native_minor,book_minor,conversion_basis)
    SELECT r.book_id,r.entry_id,r.revision,
        CASE slot WHEN 'primary' THEN 1 ELSE 2 END,id,CASE slot WHEN 'primary' THEN source_account ELSE other_account END,
        CASE WHEN ((slot='primary')=first_debit) THEN 'debit' ELSE 'credit' END,
        CASE slot WHEN 'primary' THEN r.currency ELSE coalesce(r.counter_currency,r.currency) END,
        CASE slot WHEN 'primary' THEN abs(r.amount_minor) ELSE coalesce(r.counter_amount_minor,abs(r.amount_minor)) END,
        value_minor,basis
    FROM finance_line_identities WHERE book_id=r.book_id AND entry_id=r.entry_id AND
        (slot='primary' OR (slot='offset' AND splits IS NULL));
    IF splits IS NULL THEN
        UPDATE finance_posting_lines SET category=r.category,tags=ARRAY(SELECT DISTINCT jsonb_array_elements_text(
            coalesce(nullif(current_setting('finance.tags',true),'')::jsonb,'[]')) ORDER BY 1)
        WHERE (book_id,entry_id,revision,line_no)=(r.book_id,r.entry_id,r.revision,2)
        AND r.kind IN ('expense','income','refund');
        RETURN;
    END IF;
    IF r.kind NOT IN ('expense','income','refund') OR r.category IS NOT NULL OR jsonb_array_length(splits) NOT BETWEEN 2 AND 100 THEN
        RAISE EXCEPTION 'invalid split entry';
    END IF;
    FOR split IN SELECT value FROM jsonb_array_elements(splits) LOOP
        split_value:=(split->>'amount_minor')::bigint;
        IF split_value<=0 OR split->>'line_key' IN ('primary','offset') THEN RAISE EXCEPTION 'invalid split'; END IF;
        target:=other_account;
        IF split ? 'account_id' THEN
            SELECT la.id INTO STRICT target FROM finance_ledger_accounts la
            JOIN finance_accounts a ON (a.book_id,a.id)=(la.book_id,la.account_id)
            WHERE la.book_id=r.book_id AND la.account_id=(split->>'account_id')::uuid AND a.currency=r.currency;
            IF target=source_account OR split ? 'category' THEN RAISE EXCEPTION 'invalid balance sheet split'; END IF;
        END IF;
        INSERT INTO finance_line_identities(book_id,entry_id,slot) VALUES(r.book_id,r.entry_id,split->>'line_key') ON CONFLICT DO NOTHING;
        SELECT id INTO STRICT logical FROM finance_line_identities WHERE book_id=r.book_id AND entry_id=r.entry_id AND slot=split->>'line_key';
        prior_native:=prior_native+split_value;
        next_value:=round(value_minor::numeric*prior_native/r.amount_minor);
        line:=line+1;
        INSERT INTO finance_posting_lines(book_id,entry_id,revision,line_no,logical_id,ledger_account_id,side,currency,native_minor,book_minor,conversion_basis,category,fact_source,tags)
        VALUES(r.book_id,r.entry_id,r.revision,line,logical,target,CASE WHEN first_debit THEN 'credit' ELSE 'debit' END,
               r.currency,split_value,next_value-prior_value,basis,split->>'category',split->>'source',ARRAY(SELECT DISTINCT jsonb_array_elements_text(coalesce(split->'tags','[]')) ORDER BY 1));
        prior_value:=next_value;
    END LOOP;
    IF prior_native<>r.amount_minor THEN RAISE EXCEPTION 'split amounts do not match payment'; END IF;
END;
$$;
-- Capture the supplied conversion at posting time and preserve previous revisions.

CREATE FUNCTION finance_journal_trigger() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public,pg_temp AS $$
BEGIN
    PERFORM finance_build_lines(NEW,nullif(current_setting('finance.book_minor',true),'')::bigint);
    RETURN NEW;
END;
$$;
CREATE TRIGGER finance_build_journal AFTER INSERT ON finance_entry_revisions
FOR EACH ROW EXECUTE FUNCTION finance_journal_trigger();
SELECT finance_build_lines(r,NULL) FROM finance_entry_revisions r ORDER BY book_id,entry_id,revision;

CREATE OR REPLACE VIEW finance_postings AS
SELECT l.book_id,l.entry_id,r.financial_date,a.account_id,l.currency,
    CASE l.side WHEN 'debit' THEN l.native_minor ELSE -l.native_minor END AS signed_minor
FROM finance_posting_lines l
JOIN finance_current_entries r USING(book_id,entry_id,revision)
JOIN finance_ledger_accounts a ON (a.book_id,a.id)=(l.book_id,l.ledger_account_id)
WHERE a.account_id IS NOT NULL;

REVOKE ALL ON FUNCTION finance_seed_journal(uuid),finance_seed_book_trigger(),finance_map_account_trigger(),
    finance_journal_trigger(),finance_balance_revision(),finance_build_lines(finance_entry_revisions,bigint) FROM PUBLIC;

CREATE FUNCTION finance_inspect_journal(args jsonb) RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT jsonb_build_object('entry_id',e.id,'book_currency',b.currency,'revisions',
        (SELECT jsonb_agg(jsonb_build_object('revision',r.revision,'financial_date',r.financial_date,'recorded_at',r.recorded_at,
            'kind',r.kind,'memo',r.memo,'recorded_by',r.recorded_by,'lines',(SELECT jsonb_agg(jsonb_build_object('line_id',l.logical_id,
                'account_id',a.account_id,'role',a.role,'class',a.class,'side',l.side,'currency',l.currency,
                'native_minor',l.native_minor::text,'book_minor',l.book_minor::text,'basis',l.conversion_basis,'category',l.category,'source',l.fact_source,'tags',l.tags) ORDER BY l.line_no)
                FROM finance_posting_lines l JOIN finance_ledger_accounts a ON (a.book_id,a.id)=(l.book_id,l.ledger_account_id)
                WHERE (l.book_id,l.entry_id,l.revision)=(r.book_id,r.entry_id,r.revision))) ORDER BY r.revision)
         FROM finance_entry_revisions r WHERE r.book_id=e.book_id AND r.entry_id=e.id))
    FROM finance_entries e JOIN finance_books b ON e.book_id=b.id WHERE e.book_id=(args->>'book_id')::uuid AND e.id=(args->>'entry_id')::uuid;
$$;
REVOKE ALL ON FUNCTION finance_inspect_journal(jsonb) FROM PUBLIC;

CREATE VIEW finance_current_activity AS
SELECT l.book_id,l.entry_id,r.financial_date,r.kind,l.category,l.currency,l.native_minor,l.book_minor,a.role
FROM finance_posting_lines l JOIN finance_current_entries r USING(book_id,entry_id,revision)
JOIN finance_ledger_accounts a ON (a.book_id,a.id)=(l.book_id,l.ledger_account_id)
WHERE a.role IN ('earnings','spending');

CREATE FUNCTION finance_cashflow(args jsonb) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
BEGIN
    IF (args->>'from')::date>(args->>'to')::date THEN RAISE EXCEPTION 'reversed date range'; END IF;
    RETURN jsonb_build_object('groups',coalesce((SELECT jsonb_agg(to_jsonb(x) ORDER BY currency,category,kind)
    FROM (SELECT currency,category,kind,sum(native_minor)::text total_minor,count(DISTINCT entry_id) entry_count
    FROM finance_current_activity WHERE book_id=(args->>'book_id')::uuid AND financial_date BETWEEN (args->>'from')::date AND (args->>'to')::date
    GROUP BY currency,category,kind) x),'[]'::jsonb));
END;
$$;
CREATE FUNCTION finance_plan_progress(args jsonb) RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT jsonb_build_object('plans',coalesce(jsonb_agg(to_jsonb(x) ORDER BY id),'[]'::jsonb)) FROM
    (SELECT p.*, CASE WHEN kind='budget' THEN (SELECT coalesce(sum(
        (CASE WHEN a.kind='refund' THEN -1 ELSE 1 END) *
        CASE WHEN p.currency=b.currency THEN a.book_minor ELSE a.native_minor END),0)
        FROM finance_current_activity a WHERE a.book_id=p.book_id AND a.role='spending' AND a.category=p.category
        AND (p.currency=b.currency OR a.currency=p.currency) AND a.financial_date BETWEEN p.starts AND least(p.ends,(args->>'date')::date))
        ELSE (SELECT coalesce(sum(signed_minor),0) FROM finance_postings s WHERE s.book_id=p.book_id AND
              s.account_id=p.account_id AND s.financial_date<=least(p.ends,(args->>'date')::date)) END actual_minor
    FROM finance_plans p JOIN finance_books b ON b.id=p.book_id WHERE p.book_id=(args->>'book_id')::uuid
    AND p.starts<=(args->>'date')::date ORDER BY p.id LIMIT 100) x;
$$;
REVOKE ALL ON FUNCTION finance_cashflow(jsonb),finance_plan_progress(jsonb) FROM PUBLIC;
