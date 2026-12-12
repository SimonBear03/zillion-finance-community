CREATE TABLE finance_obligations (
    book_id uuid NOT NULL REFERENCES finance_books,
    id uuid NOT NULL DEFAULT gen_random_uuid(),
    name text NOT NULL,
    account_id uuid NOT NULL,
    currency finance_currency NOT NULL,
    amount_minor bigint NOT NULL CHECK(amount_minor>0),
    first_due date NOT NULL,
    frequency text NOT NULL CHECK(frequency IN ('once','monthly','yearly')),
    occurrences int NOT NULL CHECK(occurrences BETWEEN 1 AND 600),
    PRIMARY KEY(book_id,id),
    FOREIGN KEY(book_id,account_id,currency) REFERENCES finance_accounts(book_id,id,currency),
    CHECK(frequency <> 'once' OR occurrences=1)
);
CREATE TABLE finance_installments (
    book_id uuid NOT NULL, obligation_id uuid NOT NULL, due date NOT NULL,
    payment_id uuid, PRIMARY KEY(book_id,obligation_id,due), UNIQUE(book_id,payment_id),
    FOREIGN KEY(book_id,obligation_id) REFERENCES finance_obligations(book_id,id),
    FOREIGN KEY(book_id,payment_id) REFERENCES finance_entries(book_id,id)
);
CREATE TABLE finance_plans (
    book_id uuid NOT NULL REFERENCES finance_books, id uuid NOT NULL DEFAULT gen_random_uuid(),
    kind text NOT NULL CHECK(kind IN ('budget','goal')), name text NOT NULL,
    account_id uuid, category text, currency finance_currency NOT NULL,
    target_minor bigint NOT NULL CHECK(target_minor>0), starts date NOT NULL, ends date NOT NULL CHECK(ends>=starts),
    PRIMARY KEY(book_id,id), FOREIGN KEY(book_id,account_id,currency) REFERENCES finance_accounts(book_id,id,currency),
    CHECK((kind='goal')=(account_id IS NOT NULL)), CHECK((kind='budget')=(category IS NOT NULL))
);
CREATE TABLE finance_items (
    book_id uuid NOT NULL,id uuid NOT NULL DEFAULT gen_random_uuid(),name text NOT NULL,
    purchase_id uuid NOT NULL, warranty_until date, disposed_on date, refund_id uuid,revision bigint NOT NULL DEFAULT 1,
    PRIMARY KEY(book_id,id), FOREIGN KEY(book_id,purchase_id) REFERENCES finance_entries(book_id,id),
    FOREIGN KEY(book_id,refund_id) REFERENCES finance_entries(book_id,id)
);
CREATE TABLE finance_evidence (
    book_id uuid NOT NULL,id uuid NOT NULL DEFAULT gen_random_uuid(),entry_id uuid NOT NULL,
    name text NOT NULL, media_type text NOT NULL, contents bytea NOT NULL CHECK(octet_length(contents) BETWEEN 1 AND 45000),
    deleted boolean NOT NULL DEFAULT false,revision bigint NOT NULL DEFAULT 1,
    PRIMARY KEY(book_id,id), FOREIGN KEY(book_id,entry_id) REFERENCES finance_entries(book_id,id)
);
CREATE TABLE finance_rates (
    book_id uuid NOT NULL REFERENCES finance_books, currency finance_currency NOT NULL, observed_on date NOT NULL,
    reporting_minor_per_source_minor numeric(36,18) NOT NULL CHECK(reporting_minor_per_source_minor>0),
    PRIMARY KEY(book_id,currency,observed_on)
);
CREATE TABLE finance_rules (
    book_id uuid NOT NULL REFERENCES finance_books, id uuid NOT NULL DEFAULT gen_random_uuid(),
    prefix text NOT NULL,category text NOT NULL,PRIMARY KEY(book_id,id),UNIQUE(book_id,prefix)
);
CREATE TABLE finance_statement_rows (
    book_id uuid NOT NULL,id uuid NOT NULL DEFAULT gen_random_uuid(),account_id uuid NOT NULL,source_ref text NOT NULL,
    financial_date date NOT NULL,signed_minor bigint NOT NULL CHECK(signed_minor<>0),description text NOT NULL,
    category text,entry_id uuid, PRIMARY KEY(book_id,id),UNIQUE(book_id,account_id,source_ref),
    UNIQUE(book_id,account_id,entry_id),FOREIGN KEY(book_id,account_id) REFERENCES finance_accounts(book_id,id),
    FOREIGN KEY(book_id,entry_id) REFERENCES finance_entries(book_id,id)
);
CREATE TABLE finance_reconciliations (
    book_id uuid NOT NULL,id uuid NOT NULL DEFAULT gen_random_uuid(),account_id uuid NOT NULL,closing_date date NOT NULL,
    statement_minor bigint NOT NULL,ledger_minor numeric NOT NULL, PRIMARY KEY(book_id,id),
    FOREIGN KEY(book_id,account_id) REFERENCES finance_accounts(book_id,id)
);
