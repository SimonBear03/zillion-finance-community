ALTER TABLE finance_books ADD COLUMN is_default boolean NOT NULL DEFAULT false;
CREATE UNIQUE INDEX finance_default_per_owner ON finance_books (organization_id,owner_id) WHERE is_default;

-- Deployment may provision an owner's confirmed first-use settings.
CREATE TABLE finance_book_preferences (
    organization_id text NOT NULL, owner_id text NOT NULL,
    currency finance_currency NOT NULL REFERENCES finance_currencies(code),
    timezone text NOT NULL,
    PRIMARY KEY(organization_id,owner_id)
);
