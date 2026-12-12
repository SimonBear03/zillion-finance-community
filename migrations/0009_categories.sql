CREATE TABLE finance_category_groups (
    book_id uuid NOT NULL REFERENCES finance_books,id uuid NOT NULL DEFAULT gen_random_uuid(),
    name text NOT NULL,name_zh text NOT NULL, flow text NOT NULL CHECK(flow IN ('income','expense')),
    PRIMARY KEY(book_id,id),UNIQUE(book_id,name,flow)
);
CREATE TABLE finance_categories (
    book_id uuid NOT NULL,id uuid NOT NULL DEFAULT gen_random_uuid(),group_id uuid NOT NULL,
    name text NOT NULL CHECK(length(trim(name)) BETWEEN 1 AND 160),name_zh text NOT NULL,
    archived boolean NOT NULL DEFAULT false,revision bigint NOT NULL DEFAULT 1,
    PRIMARY KEY(book_id,id),FOREIGN KEY(book_id,group_id) REFERENCES finance_category_groups(book_id,id),
    UNIQUE(book_id,group_id,name)
);
CREATE TABLE finance_category_aliases (
    book_id uuid NOT NULL,flow text NOT NULL,alias text NOT NULL,category_id uuid NOT NULL,
    PRIMARY KEY(book_id,flow,alias),FOREIGN KEY(book_id,category_id) REFERENCES finance_categories(book_id,id)
);
CREATE FUNCTION finance_create_category(b uuid,flow_kind text,g text,gzh text,n text,nzh text) RETURNS uuid
LANGUAGE plpgsql AS $$
DECLARE gid uuid; cid uuid;
BEGIN
    INSERT INTO finance_category_groups(book_id,name,name_zh,flow) VALUES(b,g,gzh,flow_kind) ON CONFLICT DO NOTHING;
    SELECT id INTO STRICT gid FROM finance_category_groups WHERE book_id=b AND name=g AND flow=flow_kind;
    INSERT INTO finance_categories(book_id,group_id,name,name_zh) VALUES(b,gid,n,nzh) RETURNING id INTO cid;
    INSERT INTO finance_category_aliases SELECT DISTINCT b,flow_kind,lower(trim(label)),cid FROM unnest(ARRAY[n,nzh]) label;
    RETURN cid;
END;
$$;
CREATE FUNCTION finance_seed_categories(b uuid) RETURNS void LANGUAGE plpgsql AS $$
DECLARE rowdata record;
BEGIN
    FOR rowdata IN SELECT * FROM (VALUES
        ('expense','Food and drink','餐饮','Groceries','食材杂货'),('expense','Food and drink','餐饮','Dining','外出就餐'),
        ('expense','Food and drink','餐饮','Delivery','餐饮外卖'),('expense','Home','居家','Rent','房租'),
        ('expense','Home','居家','Utilities','水电燃气'),('expense','Home','居家','Household supplies','家居日用'),
        ('expense','Transport','交通','Public transit','公共交通'),('expense','Health','健康','Medical care','医疗'),
        ('expense','Shopping','购物','Electronics','数码'),('expense','Leisure','休闲','Entertainment','娱乐'),
        ('expense','Finance','财务','Loan interest','贷款利息'),('expense','Finance','财务','Fees','手续费'),
        ('income','Income','收入','Salary','工资'),('income','Income','收入','Interest','利息收入'),
        ('income','Income','收入','Dividends','股息'),('income','Income','收入','Investment gains','投资收益'),('expense','Finance','财务','Investment losses','投资损失')) s(flow,g,gzh,n,nzh)
    LOOP PERFORM finance_create_category(b,rowdata.flow,rowdata.g,rowdata.gzh,rowdata.n,rowdata.nzh); END LOOP;
END;
$$;
CREATE FUNCTION finance_book_categories_trigger() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public,pg_temp AS $$
BEGIN PERFORM finance_seed_categories(NEW.id); RETURN NEW; END;
$$;
CREATE TRIGGER finance_book_categories AFTER INSERT ON finance_books FOR EACH ROW EXECUTE FUNCTION finance_book_categories_trigger();
SELECT finance_seed_categories(id) FROM finance_books;

-- Keep every distinct legacy label used by entries, plans, imports, or rules.
DO $$
DECLARE c record;
BEGIN
    FOR c IN SELECT DISTINCT book_id,flow,label FROM (
        SELECT book_id,CASE WHEN kind='income' THEN 'income' ELSE 'expense' END flow,category label FROM finance_entry_revisions
        UNION ALL SELECT book_id,'expense',category FROM finance_plans
        UNION ALL SELECT book_id,'expense',category FROM finance_rules
        UNION ALL SELECT book_id,'expense',category FROM finance_statement_rows) names
    WHERE nullif(trim(label),'') IS NOT NULL ORDER BY book_id,flow,label LOOP
        IF NOT EXISTS(SELECT FROM finance_category_aliases WHERE book_id=c.book_id AND flow=c.flow AND alias=lower(trim(c.label))) THEN
            PERFORM finance_create_category(c.book_id,c.flow,'Imported','已导入',c.label,c.label);
        END IF;
    END LOOP;
END;
$$;
ALTER TABLE finance_posting_lines ADD COLUMN category_id uuid;
ALTER TABLE finance_posting_lines ADD FOREIGN KEY(book_id,category_id) REFERENCES finance_categories(book_id,id);
UPDATE finance_posting_lines l SET category_id=c.category_id FROM finance_category_aliases c,finance_ledger_accounts a
WHERE (a.book_id,a.id)=(l.book_id,l.ledger_account_id) AND c.book_id=l.book_id AND c.alias=lower(trim(l.category))
AND c.flow=a.class;
CREATE FUNCTION finance_resolve_category_trigger() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,public,pg_temp AS $$
BEGIN
    IF NEW.category IS NOT NULL THEN
        SELECT c.category_id INTO NEW.category_id FROM finance_category_aliases c
        JOIN finance_ledger_accounts a ON a.book_id=c.book_id AND a.class=c.flow
        JOIN finance_categories active ON (active.book_id,active.id)=(c.book_id,c.category_id)
        WHERE c.book_id=NEW.book_id AND c.alias=lower(trim(NEW.category)) AND a.id=NEW.ledger_account_id AND NOT active.archived;
        IF NOT FOUND THEN RAISE EXCEPTION 'unknown or archived category'; END IF;
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER finance_resolve_category BEFORE INSERT OR UPDATE OF category ON finance_posting_lines
FOR EACH ROW EXECUTE FUNCTION finance_resolve_category_trigger();

CREATE FUNCTION finance_category_action(b uuid,op text,args jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE c finance_categories%ROWTYPE; result jsonb; flow_kind text;
BEGIN
    IF op='categories.list' THEN
        SELECT jsonb_agg(to_jsonb(x) ORDER BY id) INTO result FROM (
            SELECT c0.*,g.name group_name,g.name_zh group_name_zh,g.flow FROM finance_categories c0
            JOIN finance_category_groups g ON (g.book_id,g.id)=(c0.book_id,c0.group_id)
            WHERE c0.book_id=b AND (args->>'after_id' IS NULL OR c0.id>(args->>'after_id')::uuid)
            ORDER BY c0.id LIMIT 100) x;
        RETURN jsonb_build_object('categories',coalesce(result,'[]'));
    ELSIF op='categories.create' THEN
        RETURN jsonb_build_object('category_id',finance_create_category(b,args->>'flow',args->>'group_name',
            coalesce(args->>'group_zh',args->>'group_name'),args->>'name',coalesce(args->>'name_zh',args->>'name')),'revision',1);
    END IF;
    SELECT * INTO STRICT c FROM finance_categories WHERE book_id=b AND id=(args->>'category_id')::uuid FOR UPDATE;
    IF c.revision<>(args->>'expected_revision')::bigint THEN RAISE EXCEPTION 'category changed' USING ERRCODE='40001'; END IF;
    IF op='categories.rename' THEN
        SELECT flow INTO STRICT flow_kind FROM finance_category_groups WHERE book_id=b AND id=c.group_id;
        UPDATE finance_categories SET name=args->>'name',name_zh=coalesce(args->>'name_zh',name_zh),revision=revision+1
        WHERE book_id=b AND id=c.id;
        INSERT INTO finance_category_aliases(book_id,flow,alias,category_id)
        SELECT DISTINCT b,flow_kind,lower(trim(n)),c.id FROM unnest(ARRAY[args->>'name',args->>'name_zh']) n
        WHERE n IS NOT NULL AND NOT EXISTS(SELECT FROM finance_category_aliases a WHERE a.book_id=b AND a.flow=flow_kind
        AND a.alias=lower(trim(n)) AND a.category_id=c.id);
    ELSE
        UPDATE finance_categories SET archived=true,revision=revision+1 WHERE book_id=b AND id=c.id;
    END IF;
    RETURN jsonb_build_object('category_id',c.id,'revision',c.revision+1);
END;
$$;
REVOKE ALL ON FUNCTION finance_create_category(uuid,text,text,text,text,text),finance_seed_categories(uuid),
    finance_book_categories_trigger(),finance_category_action(uuid,text,jsonb) FROM PUBLIC;
CREATE OR REPLACE VIEW finance_current_activity AS
SELECT l.book_id,l.entry_id,r.financial_date,r.kind,coalesce(c.name,l.category) category,l.currency,l.native_minor,l.book_minor,a.role,l.category_id
FROM finance_posting_lines l JOIN finance_current_entries r USING(book_id,entry_id,revision)
JOIN finance_ledger_accounts a ON (a.book_id,a.id)=(l.book_id,l.ledger_account_id)
LEFT JOIN finance_categories c ON (c.book_id,c.id)=(l.book_id,l.category_id)
WHERE a.role IN ('earnings','spending');

CREATE OR REPLACE FUNCTION finance_plan_progress(args jsonb) RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT jsonb_build_object('plans',coalesce(jsonb_agg(to_jsonb(x) ORDER BY id),'[]'::jsonb)) FROM
    (SELECT p.*, CASE WHEN kind='budget' THEN (SELECT coalesce(sum(
        (CASE WHEN a.kind='refund' THEN -1 ELSE 1 END) *
        CASE WHEN p.currency=b.currency THEN a.book_minor ELSE a.native_minor END),0)
        FROM finance_current_activity a WHERE a.book_id=p.book_id AND a.role='spending' AND a.category_id=(SELECT ca.category_id FROM finance_category_aliases ca WHERE ca.book_id=p.book_id
            AND ca.flow='expense' AND ca.alias=lower(trim(p.category)))
        AND (p.currency=b.currency OR a.currency=p.currency) AND a.financial_date BETWEEN p.starts AND least(p.ends,(args->>'date')::date))
        ELSE (SELECT coalesce(sum(signed_minor),0) FROM finance_postings s WHERE s.book_id=p.book_id AND
              s.account_id=p.account_id AND s.financial_date<=least(p.ends,(args->>'date')::date)) END actual_minor
    FROM finance_plans p JOIN finance_books b ON b.id=p.book_id WHERE p.book_id=(args->>'book_id')::uuid
    AND p.starts<=(args->>'date')::date ORDER BY p.id LIMIT 100) x;
$$;
