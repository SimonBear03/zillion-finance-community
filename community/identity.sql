BEGIN;
CREATE TABLE IF NOT EXISTS finance_community_identity (
    singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
    owner_id uuid NOT NULL UNIQUE DEFAULT gen_random_uuid()
);
INSERT INTO finance_community_identity(singleton) VALUES(true) ON CONFLICT DO NOTHING;
GRANT SELECT ON finance_community_identity TO finance_community;
COMMIT;
