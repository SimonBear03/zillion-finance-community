ALTER TABLE finance_accounts ADD archived boolean NOT NULL DEFAULT false, ADD revision bigint NOT NULL DEFAULT 1;
ALTER TABLE finance_category_groups ADD archived boolean NOT NULL DEFAULT false, ADD revision bigint NOT NULL DEFAULT 1;
CREATE TABLE finance_organization_events (
    book_id uuid NOT NULL REFERENCES finance_books, id bigint GENERATED ALWAYS AS IDENTITY,
    object_id uuid NOT NULL, operation text NOT NULL, actor text NOT NULL, recorded_at timestamptz NOT NULL DEFAULT now(),
    details jsonb NOT NULL, PRIMARY KEY(book_id,id)
);
CREATE INDEX finance_org_object ON finance_organization_events(book_id,object_id);
CREATE FUNCTION finance_review_token(payload jsonb) RETURNS text LANGUAGE sql IMMUTABLE AS $$
    SELECT encode(sha256(convert_to(payload::text,'UTF8')),'hex')
$$;

-- Inspect every declared reference to a financial account, including composite currency keys.
CREATE FUNCTION finance_account_dependencies(b uuid, a uuid) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE ref record; hits jsonb; result jsonb:='{}'; identity_id uuid;
BEGIN
    FOR ref IN SELECT c.conrelid::regclass relation, local_col.attname col
        FROM pg_constraint c CROSS JOIN LATERAL unnest(c.conkey,c.confkey) k(local_key,foreign_key)
        JOIN pg_attribute local_col ON (local_col.attrelid,local_col.attnum)=(c.conrelid,k.local_key)
        JOIN pg_attribute foreign_col ON (foreign_col.attrelid,foreign_col.attnum)=(c.confrelid,k.foreign_key)
        WHERE c.contype='f' AND c.confrelid='finance_accounts'::regclass AND foreign_col.attname='id'
        AND c.conrelid<>'finance_ledger_accounts'::regclass LOOP
        EXECUTE format('SELECT jsonb_build_object(''count'',count(*),''example'',min(coalesce(to_jsonb(t)->>''entry_id'',to_jsonb(t)->>''id'',to_jsonb(t)->>''sequence''))) FROM %s t WHERE book_id=$1 AND %I=$2',ref.relation,ref.col)
            INTO hits USING b,a;
        IF (hits->>'count')::bigint>0 THEN result:=result||jsonb_build_object(ref.relation::text||'.'||ref.col,hits); END IF;
    END LOOP;
    SELECT id INTO identity_id FROM finance_ledger_accounts WHERE book_id=b AND account_id=a;
    SELECT jsonb_build_object('count',count(*),'example',min(entry_id::text)) INTO hits FROM finance_posting_lines
        WHERE book_id=b AND ledger_account_id=identity_id;
    IF (hits->>'count')::bigint>0 THEN result:=result||jsonb_build_object('posting_lines',hits); END IF;
    SELECT jsonb_build_object('count',count(*),'example',min(entry_id::text)) INTO hits FROM finance_split_rules
        WHERE book_id=b AND (rule->'participants') @> jsonb_build_array(jsonb_build_object('account_id',a));
    IF (hits->>'count')::bigint>0 THEN result:=result||jsonb_build_object('split_rules',hits); END IF;
    RETURN result;
END $$;

CREATE FUNCTION finance_manage_account(b uuid,actor text,op text,args jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE a finance_accounts%ROWTYPE; impact jsonb; deps jsonb; token text; action text:=args->>'account_action';
BEGIN
    IF op='accounts.list' THEN
        RETURN jsonb_build_object('accounts',coalesce((SELECT jsonb_agg(to_jsonb(x) ORDER BY id) FROM (
            SELECT a0.*,c.minor_digits FROM finance_accounts a0 JOIN finance_currencies c ON c.code=a0.currency
            WHERE a0.book_id=b AND (NOT a0.archived OR coalesce((args->>'include_archived')::boolean,false))
            AND (args->>'after_id' IS NULL OR a0.id>(args->>'after_id')::uuid) ORDER BY id LIMIT 100) x),'[]'));
    END IF;
    SELECT * INTO STRICT a FROM finance_accounts WHERE book_id=b AND id=(args->>'account_id')::uuid;
    deps:=finance_account_dependencies(b,a.id);
    impact:=jsonb_build_object('account',to_jsonb(a),'dependencies',deps,'delete_eligible',deps='{}');
    token:=finance_review_token(impact);
    IF op='accounts.inspect' THEN RETURN impact||jsonb_build_object('review_token',token); END IF;
    IF a.revision IS DISTINCT FROM (args->>'expected_revision')::bigint THEN RAISE EXCEPTION 'account changed' USING ERRCODE='40001'; END IF;
    IF action='delete' THEN
        IF deps<>'{}' OR token IS DISTINCT FROM args->>'review_token' THEN RAISE EXCEPTION 'deletion blocked or review expired' USING ERRCODE='40001'; END IF;
        DELETE FROM finance_ledger_accounts WHERE book_id=b AND account_id=a.id;
        DELETE FROM finance_accounts WHERE book_id=b AND id=a.id;
    ELSIF action IN ('archive','restore','rename') THEN
        IF action='rename' AND nullif(trim(args->>'name'),'') IS NULL THEN RAISE EXCEPTION 'name required'; END IF;
        UPDATE finance_accounts SET name=CASE WHEN action='rename' THEN args->>'name' ELSE name END,
            archived=CASE action WHEN 'archive' THEN true WHEN 'restore' THEN false ELSE archived END,revision=revision+1
            WHERE book_id=b AND id=a.id;
    ELSE RAISE EXCEPTION 'unknown action'; END IF;
    INSERT INTO finance_organization_events(book_id,object_id,operation,actor,details)
        VALUES(b,a.id,'accounts.'||action,actor,jsonb_build_object('before',a,'after',(SELECT to_jsonb(x) FROM finance_accounts x WHERE book_id=b AND id=a.id)));
    RETURN jsonb_build_object('account_id',a.id,'revision',a.revision+1,'action',action);
END $$;

CREATE FUNCTION finance_check_group() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF EXISTS(SELECT FROM finance_category_groups WHERE book_id=NEW.book_id AND id=NEW.group_id AND archived)
        THEN RAISE EXCEPTION 'destination group archived'; END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER finance_active_group BEFORE INSERT OR UPDATE OF group_id ON finance_categories FOR EACH ROW EXECUTE FUNCTION finance_check_group();

CREATE FUNCTION finance_manage_group(b uuid,actor text,op text,args jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE g finance_category_groups%ROWTYPE; dest finance_category_groups%ROWTYPE; c finance_categories%ROWTYPE;
    action text:=args->>'group_action'; impact jsonb; members jsonb; ids uuid[]; token text; blocked boolean:=false;
    before_state jsonb; result jsonb; budget_before jsonb; budget_after jsonb; id0 uuid; src uuid; targets jsonb; envelopes jsonb;
BEGIN
    IF op='groups.list' THEN
        RETURN jsonb_build_object('groups',coalesce((SELECT jsonb_agg(to_jsonb(x) ORDER BY id) FROM
            (SELECT * FROM finance_category_groups WHERE book_id=b AND (args->>'after_id' IS NULL OR id>(args->>'after_id')::uuid)
            ORDER BY id LIMIT 100)x),'[]'));
    END IF;
    IF op='groups.create' THEN
        INSERT INTO finance_category_groups(book_id,name,name_zh,flow) VALUES(b,args->>'name',coalesce(args->>'name_zh',args->>'name'),args->>'flow')
        RETURNING * INTO g;
        id0:=g.id; result:=to_jsonb(g);
    ELSE
        IF op LIKE 'categories.%' THEN
            SELECT * INTO STRICT c FROM finance_categories WHERE book_id=b AND id=(args->>'category_id')::uuid;
            src:=c.group_id; id0:=c.id; before_state:=to_jsonb(c); action:=CASE WHEN op='categories.restore' THEN 'restore_category' ELSE 'move' END;
        ELSE src:=(args->>'group_id')::uuid; id0:=src; END IF;
        SELECT * INTO STRICT g FROM finance_category_groups WHERE book_id=b AND id=src;
        before_state:=coalesce(before_state,to_jsonb(g));
        SELECT coalesce(array_agg(id ORDER BY id),'{}'),coalesce(jsonb_agg(jsonb_build_object('category_id',id,'revision',revision) ORDER BY id),'[]')
            INTO ids,members FROM finance_categories WHERE book_id=b AND group_id=src AND (c.id IS NULL OR id=c.id);
        IF args ? 'destination_id' THEN SELECT * INTO STRICT dest FROM finance_category_groups WHERE book_id=b AND id=(args->>'destination_id')::uuid; END IF;
        SELECT coalesce(jsonb_agg(to_jsonb(t) ORDER BY id),'[]') INTO targets FROM finance_budget_targets t WHERE book_id=b AND (category_id=ANY(ids) OR group_id IN (src,dest.id));
        SELECT coalesce(jsonb_agg(to_jsonb(t) ORDER BY id),'[]') INTO envelopes FROM finance_budget_envelopes t WHERE book_id=b AND (category_id=ANY(ids) OR group_id IN (src,dest.id));
        IF action IN ('move','merge') THEN
            blocked:=dest.id IS NULL OR dest.id=src OR dest.archived OR (action='merge' AND g.archived) OR g.flow<>dest.flow
                OR (action='merge' AND EXISTS(SELECT FROM finance_budget_envelopes WHERE book_id=b AND group_id=src))
                OR (EXISTS(SELECT FROM finance_budget_envelopes WHERE book_id=b AND group_id=dest.id) AND EXISTS(
                    SELECT FROM finance_budget_envelopes WHERE book_id=b AND category_id=ANY(ids)))
                OR (action='merge' AND EXISTS(SELECT FROM finance_budget_targets WHERE book_id=b AND group_id=src));
        ELSIF action='delete' THEN
            blocked:=cardinality(ids)>0 OR targets<>'[]' OR envelopes<>'[]' OR EXISTS(SELECT FROM finance_organization_events
                WHERE book_id=b AND details->>'action' IN ('move','merge') AND details->>'from_group'=src::text);
        ELSIF action='restore' THEN blocked:=EXISTS(SELECT FROM finance_organization_events WHERE book_id=b AND object_id=src AND details->>'action'='merge');
        ELSIF action='archive' THEN blocked:=EXISTS(SELECT FROM finance_categories WHERE book_id=b AND group_id=src AND NOT archived);
        END IF;
        IF action IN ('move','merge') AND NOT blocked AND (targets<>'[]' OR envelopes<>'[]') THEN
            budget_before:=finance_budget_action(b,actor,'budgets.inspect','{}');
            BEGIN
                UPDATE finance_categories SET group_id=dest.id WHERE book_id=b AND id=ANY(ids);
                budget_after:=finance_budget_action(b,actor,'budgets.inspect',jsonb_build_object('date',budget_before->>'as_of'));
                RAISE EXCEPTION USING ERRCODE='F3002';
            EXCEPTION WHEN SQLSTATE 'F3002' THEN NULL; END;
            blocked:=EXISTS(SELECT FROM jsonb_array_elements(budget_after->'envelopes') x
                JOIN jsonb_array_elements(budget_before->'envelopes') y ON x->>'envelope_id'=y->>'envelope_id'
                WHERE (x->>'balance_minor')::numeric < least(0,(y->>'balance_minor')::numeric));
        END IF;
        impact:=jsonb_build_object('group',g,'destination',CASE WHEN dest.id IS NOT NULL THEN to_jsonb(dest) END,'members',members,
            'destination_members',(SELECT count(*) FROM finance_categories WHERE book_id=b AND group_id=dest.id),
            'targets',targets,'envelopes',envelopes,'budget_before',budget_before,'budget_after',budget_after,'blocked',blocked,'affected_entries',(SELECT count(DISTINCT entry_id) FROM finance_current_activity WHERE book_id=b AND category_id=ANY(ids)),
            'activity_minor',(SELECT coalesce(sum(CASE WHEN kind='refund' THEN -book_minor ELSE book_minor END),0)::text FROM finance_current_activity WHERE book_id=b AND category_id=ANY(ids)));
        token:=finance_review_token(jsonb_build_array(action,impact));
        IF op IN ('groups.inspect','categories.preview_move') THEN RETURN impact||jsonb_build_object('review_token',token); END IF;
        IF coalesce(c.revision,g.revision) IS DISTINCT FROM (args->>'expected_revision')::bigint OR blocked OR
            (action IN ('delete','merge','move') AND args->>'review_token' IS DISTINCT FROM token)
            THEN RAISE EXCEPTION 'blocked or stale organization review' USING ERRCODE='40001'; END IF;
        CASE action
        WHEN 'restore_category' THEN
            IF g.archived OR EXISTS(SELECT FROM finance_category_merges WHERE book_id=b AND source_id=c.id) THEN RAISE EXCEPTION 'category retired or group archived'; END IF;
            UPDATE finance_categories SET archived=false,revision=revision+1 WHERE book_id=b AND id=c.id;
        WHEN 'move','merge' THEN
            UPDATE finance_categories SET group_id=dest.id,revision=revision+1 WHERE book_id=b AND id=ANY(ids);
            IF action='merge' THEN UPDATE finance_category_groups SET archived=true,revision=revision+1 WHERE book_id=b AND id=src; END IF;
        WHEN 'delete' THEN DELETE FROM finance_category_groups WHERE book_id=b AND id=src;
        WHEN 'rename','archive','restore' THEN
            IF action='rename' AND nullif(trim(args->>'name'),'') IS NULL THEN RAISE EXCEPTION 'name required'; END IF;
            UPDATE finance_category_groups SET name=CASE WHEN action='rename' THEN args->>'name' ELSE name END,
                name_zh=CASE WHEN action='rename' THEN coalesce(args->>'name_zh',name_zh) ELSE name_zh END,
                archived=CASE action WHEN 'archive' THEN true WHEN 'restore' THEN false ELSE archived END,revision=revision+1 WHERE book_id=b AND id=src;
        ELSE RAISE EXCEPTION 'invalid group action'; END CASE;
        result:=jsonb_build_object('from_group',src,'destination_id',dest.id,'members',members,'before',before_state,'action',action,
            'after',CASE WHEN c.id IS NULL THEN (SELECT to_jsonb(x) FROM finance_category_groups x WHERE book_id=b AND id=src)
                ELSE (SELECT to_jsonb(x) FROM finance_categories x WHERE book_id=b AND id=c.id) END);
    END IF;
    INSERT INTO finance_organization_events(book_id,object_id,operation,actor,details) VALUES(b,id0,op,actor,result);
    RETURN result;
END $$;
