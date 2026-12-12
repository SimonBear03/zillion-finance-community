-- Historical journal classifications remain inspectable. A reporting mapping
-- resolves merged labels to a single active category for current analysis.
CREATE TABLE finance_category_merges (
    book_id uuid NOT NULL,source_id uuid NOT NULL,target_id uuid NOT NULL,
    actor text NOT NULL,merged_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY(book_id,source_id),CHECK(source_id<>target_id),
    FOREIGN KEY(book_id,source_id) REFERENCES finance_categories(book_id,id),
    FOREIGN KEY(book_id,target_id) REFERENCES finance_categories(book_id,id)
);
CREATE VIEW finance_category_reporting AS
WITH RECURSIVE mapping(book_id,original_id,current_id) AS (
    SELECT book_id,id,id FROM finance_categories
    UNION ALL
    SELECT m.book_id,m.original_id,changed.target_id FROM mapping m JOIN finance_category_merges changed
    ON (changed.book_id,changed.source_id)=(m.book_id,m.current_id)
)
SELECT m.book_id,m.original_id,m.current_id FROM mapping m WHERE NOT EXISTS
    (SELECT FROM finance_category_merges changed WHERE (changed.book_id,changed.source_id)=(m.book_id,m.current_id));

CREATE OR REPLACE VIEW finance_current_activity AS
SELECT l.book_id,l.entry_id,r.financial_date,r.kind,coalesce(c.name,l.category) category,l.currency,l.native_minor,l.book_minor,a.role,c.id category_id
FROM finance_posting_lines l JOIN finance_current_entries r USING(book_id,entry_id,revision)
JOIN finance_ledger_accounts a ON (a.book_id,a.id)=(l.book_id,l.ledger_account_id)
LEFT JOIN finance_category_reporting m ON (m.book_id,m.original_id)=(l.book_id,l.category_id)
LEFT JOIN finance_categories c ON (c.book_id,c.id)=(m.book_id,m.current_id)
WHERE a.role IN ('earnings','spending');

CREATE FUNCTION finance_category_merge(b uuid,actor text,op text,args jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    src finance_categories%ROWTYPE;
    dest finance_categories%ROWTYPE;
    result jsonb;
    dependencies boolean;
BEGIN
    SELECT * INTO STRICT src FROM finance_categories WHERE book_id=b AND id=(args->>'category_id')::uuid AND NOT archived;
    SELECT * INTO STRICT dest FROM finance_categories WHERE book_id=b AND id=(args->>'destination_id')::uuid AND NOT archived;
    IF src.id=dest.id OR (SELECT flow FROM finance_category_groups WHERE book_id=b AND id=src.group_id)<>
        (SELECT flow FROM finance_category_groups WHERE book_id=b AND id=dest.group_id)
    THEN RAISE EXCEPTION 'distinct categories of the same flow required'; END IF;
    dependencies:=EXISTS(SELECT FROM finance_budget_envelopes WHERE book_id=b AND (category_id=src.id OR group_id IN(src.group_id,dest.group_id)))
        OR EXISTS(SELECT FROM finance_budget_targets WHERE book_id=b AND (category_id=src.id OR group_id IN(src.group_id,dest.group_id)))
        OR EXISTS(SELECT FROM finance_obligations WHERE book_id=b AND category_id=src.id);
    SELECT jsonb_build_object('category_id',src.id,'destination_id',dest.id,'source_revision',src.revision,
        'destination_revision',dest.revision,'affected_entries',count(DISTINCT entry_id),'budget_or_obligation_review',dependencies)
        INTO result FROM finance_current_activity WHERE book_id=b AND category_id=src.id;
    IF op='categories.merge_preview' THEN RETURN result; END IF;
    IF dependencies OR src.revision<>(args->>'expected_revision')::bigint OR dest.revision<>(args->>'destination_revision')::bigint
        OR (result->>'affected_entries')::bigint<>(args->>'affected_entries')::bigint
    THEN RAISE EXCEPTION 'merge preview changed or planned money needs review' USING ERRCODE='40001'; END IF;
    INSERT INTO finance_category_merges(book_id,source_id,target_id,actor) VALUES(b,src.id,dest.id,actor);
    UPDATE finance_categories SET archived=true,revision=revision+1 WHERE book_id=b AND id=src.id;
    UPDATE finance_categories SET revision=revision+1 WHERE book_id=b AND id=dest.id;
    UPDATE finance_category_aliases SET category_id=dest.id WHERE book_id=b AND category_id=src.id;
    RETURN result||jsonb_build_object('merged',true);
END;
$$;
REVOKE ALL ON FUNCTION finance_category_merge(uuid,text,text,jsonb) FROM PUBLIC;
