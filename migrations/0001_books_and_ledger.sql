CREATE DOMAIN finance_currency AS text CHECK (VALUE ~ '^[A-Z]{3}$');
CREATE TABLE finance_books (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id text NOT NULL,
    owner_id text NOT NULL,
    name text NOT NULL CHECK (length(trim(name)) BETWEEN 1 AND 160),
    currency finance_currency NOT NULL,
    timezone text NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX finance_books_by_owner ON finance_books(organization_id,owner_id,id);

CREATE TABLE finance_accounts (
    book_id uuid NOT NULL REFERENCES finance_books,
    id uuid NOT NULL DEFAULT gen_random_uuid(),
    name text NOT NULL CHECK (length(trim(name)) BETWEEN 1 AND 160),
    kind text NOT NULL CHECK(kind IN ('cash','bank','credit','asset','liability')),
    currency finance_currency NOT NULL,
    PRIMARY KEY(book_id,id),
    UNIQUE(book_id,id,currency)
);

-- A correction appends a complete replacement revision. Reports use the latest
-- revision of each entry before applying the requested financial date bounds.
CREATE TABLE finance_entries (
    book_id uuid NOT NULL REFERENCES finance_books,
    id uuid NOT NULL DEFAULT gen_random_uuid(),
    PRIMARY KEY(book_id,id)
);
CREATE TABLE finance_entry_revisions (
    book_id uuid NOT NULL,
    entry_id uuid NOT NULL,
    revision bigint NOT NULL CHECK(revision > 0),
    kind text NOT NULL CHECK(kind IN ('opening','income','expense','transfer','repayment','refund')),
    financial_date date NOT NULL,
    account_id uuid NOT NULL,
    currency finance_currency NOT NULL,
    amount_minor bigint NOT NULL CHECK(amount_minor BETWEEN -9007199254740991 AND 9007199254740991),
    counter_account_id uuid,
    counter_currency finance_currency,
    counter_amount_minor bigint,
    category text,
    memo text NOT NULL DEFAULT '',
    recorded_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY(book_id,entry_id,revision),
    FOREIGN KEY(book_id,entry_id) REFERENCES finance_entries,
    FOREIGN KEY(book_id,account_id,currency) REFERENCES finance_accounts(book_id,id,currency),
    FOREIGN KEY(book_id,counter_account_id,counter_currency) REFERENCES finance_accounts(book_id,id,currency),
    CHECK(kind = 'opening' OR amount_minor > 0),
    CHECK((kind IN ('transfer','repayment')) = (counter_account_id IS NOT NULL)),
    CHECK((counter_account_id IS NULL) = (counter_currency IS NULL)),
    CHECK((counter_account_id IS NULL) = (counter_amount_minor IS NULL)),
    CHECK(counter_account_id <> account_id AND counter_amount_minor BETWEEN 1 AND 9007199254740991),
    CHECK(currency <> counter_currency OR amount_minor = counter_amount_minor)
);
CREATE VIEW finance_current_entries AS
SELECT DISTINCT ON (book_id,entry_id) * FROM finance_entry_revisions ORDER BY book_id,entry_id,revision DESC;
CREATE VIEW finance_postings AS
SELECT book_id,entry_id,financial_date,account_id,currency,
       CASE WHEN kind IN ('expense','transfer','repayment') THEN -amount_minor ELSE amount_minor END AS signed_minor
FROM finance_current_entries
UNION ALL
SELECT book_id,entry_id,financial_date,counter_account_id,counter_currency,counter_amount_minor
FROM finance_current_entries WHERE counter_account_id IS NOT NULL;

CREATE TABLE finance_receipts (
    organization_id text NOT NULL, owner_id text NOT NULL, request_key text NOT NULL,
    operation text NOT NULL, arguments_digest text NOT NULL CHECK(length(arguments_digest)=64), book_id uuid NOT NULL REFERENCES finance_books,
    receipt_id uuid NOT NULL UNIQUE DEFAULT gen_random_uuid(), result jsonb NOT NULL,
    PRIMARY KEY(organization_id,owner_id,request_key)
);
