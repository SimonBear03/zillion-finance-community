-- Simulate each reviewed entry inside a subtransaction. A successful preview raises
-- a private sentinel so no posting, source, or annotation survives the simulation.
CREATE FUNCTION finance_bulk_organization(org text,actor text,op text,args jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE b uuid:=(args->>'book_id')::uuid; patch jsonb; changes jsonb:=args->'changes'; outcomes jsonb:='[]';
    e uuid; current_row finance_current_entries%ROWTYPE; staged finance_statement_rows%ROWTYPE; before_state jsonb;
    result jsonb; outcome jsonb; token text; command text; payload jsonb; affected integer:=0;
    outcome_bytes integer:=0;
    preview boolean:=op='organization.preview'; suggestion jsonb; journal jsonb;
BEGIN
    IF jsonb_array_length(changes) NOT BETWEEN 1 AND 50 THEN RAISE EXCEPTION 'expected 1 to 50 entries'; END IF;
    FOR patch IN SELECT value FROM jsonb_array_elements(changes) LOOP
        e:=(patch->>'entry_id')::uuid; outcome:=jsonb_build_object('entry_id',e);
        BEGIN
            IF (SELECT count(*) FROM jsonb_array_elements(changes) c WHERE c->>'entry_id'=e::text)>1 THEN RAISE EXCEPTION 'duplicate entry'; END IF;
            SELECT * INTO STRICT current_row FROM finance_current_entries WHERE book_id=b AND entry_id=e;
            IF current_row.revision IS DISTINCT FROM (patch->>'expected_revision')::bigint THEN RAISE EXCEPTION 'entry changed' USING ERRCODE='40001'; END IF;
            command:=patch->>'change_kind'; payload:=patch-'change_kind'-'review_token'||jsonb_build_object('book_id',b);
            before_state:=jsonb_build_object('entry',to_jsonb(current_row),'lines',(SELECT jsonb_agg(to_jsonb(l) ORDER BY line_no) FROM finance_posting_lines l
                WHERE (book_id,entry_id,revision)=(b,e,current_row.revision)));
            IF (command='metadata' AND patch ?| ARRAY['source_label','row_id']) OR
               (command IN ('link','match','classify') AND patch ?| ARRAY['memo','line_edits']) OR
               (command='link' AND (NOT patch ? 'source_label' OR patch ? 'row_id')) OR
               (command IN ('match','classify') AND (NOT patch ? 'row_id' OR patch ? 'source_label')) THEN
                RAISE EXCEPTION 'incompatible change fields';
            END IF;
            IF command<>'classify' AND patch ? 'include_reviewed' THEN RAISE EXCEPTION 'include_reviewed only applies to classification'; END IF;
            IF command IN ('match','classify') THEN
                SELECT * INTO STRICT staged FROM finance_statement_rows WHERE book_id=b AND id=(patch->>'row_id')::uuid;
                before_state:=before_state||jsonb_build_object('statement',to_jsonb(staged));
            END IF;
            IF command='classify' THEN
                IF staged.entry_id IS DISTINCT FROM e THEN RAISE EXCEPTION 'expected a linked statement'; END IF;
                IF ((NOT staged.rule_reviewable OR current_row.revision<>1) AND NOT coalesce((patch->>'include_reviewed')::boolean,false)) OR EXISTS(
                    SELECT FROM finance_posting_lines WHERE book_id=b AND entry_id=e AND revision=current_row.revision AND line_no>2)
                    THEN RAISE EXCEPTION 'keep manually reviewed classification'; END IF;
                suggestion:=finance_classify(b,staged.account_id,staged.description,staged.merchant,CASE WHEN staged.signed_minor>0 THEN 'income' ELSE 'expense' END);
                IF (suggestion->>'conflict')::boolean OR suggestion->'rules'='[]' THEN RAISE EXCEPTION 'no unambiguous rule'; END IF;
                payload:=jsonb_strip_nulls(jsonb_build_object('book_id',b,'entry_id',e,'expected_revision',current_row.revision,
                    'category',suggestion->>'category','add_tags',suggestion->'tags'));
                before_state:=before_state||jsonb_build_object('suggestion',suggestion);
            END IF;
            IF command='link' THEN
                before_state:=before_state||jsonb_build_object('sources',(SELECT coalesce(jsonb_agg(to_jsonb(l) ORDER BY source_id),'[]') FROM finance_entry_sources l WHERE book_id=b AND entry_id=e));
            END IF;
            -- Both paths compute the proposed result before accepting the review.
            IF command IN ('metadata','classify') THEN
                result:=finance_annotate(b,actor,payload);
                SELECT jsonb_agg(jsonb_build_object('line_id',logical_id,'category',category,'tags',tags) ORDER BY line_no)
                    INTO journal FROM finance_posting_lines WHERE book_id=b AND entry_id=e AND revision=current_row.revision+1;
                result:=result||jsonb_build_object('lines',journal,'memo',coalesce(payload->>'memo',current_row.memo));
            ELSIF command='link' THEN
                result:=finance_before_organization(org,actor,'sources.link',payload)||jsonb_build_object('source_label',payload->>'source_label');
                IF preview THEN result:=result-'source_id'; END IF;
            ELSIF command='match' THEN
                result:=finance_before_organization(org,actor,'statements.commit',payload)||jsonb_build_object('row_id',staged.id,'source_ref',staged.source_ref,'source_id',staged.document_id);
            ELSE RAISE EXCEPTION 'unknown change kind'; END IF;
            SET CONSTRAINTS ALL IMMEDIATE;
            SET CONSTRAINTS ALL DEFERRED;
            -- A newly created source label can receive a different UUID on real application.
            token:=finance_review_token(jsonb_build_array(b,patch-'review_token',before_state,
                CASE WHEN command IN ('metadata','classify') THEN result END));
            IF NOT preview AND token IS DISTINCT FROM patch->>'review_token' THEN RAISE EXCEPTION 'review expired' USING ERRCODE='40001'; END IF;
            outcome:=outcome||jsonb_build_object('before',jsonb_build_object('revision',current_row.revision,'memo',current_row.memo,'lines',
                (SELECT jsonb_agg(jsonb_build_object('line_id',logical_id,'category',category,'tags',tags) ORDER BY line_no)
                    FROM finance_posting_lines WHERE book_id=b AND entry_id=e AND revision=current_row.revision)),
                'result',result,'classification',CASE WHEN command='classify' THEN suggestion END,'review_token',token,'status',CASE WHEN preview THEN 'reviewed' ELSE 'applied' END);
            IF outcome_bytes+octet_length(outcome::text)>950000 THEN RAISE EXCEPTION 'review fewer entries or lines'; END IF;
            IF preview THEN RAISE EXCEPTION USING ERRCODE='F3001'; END IF;
            IF command IN ('metadata','classify','link') THEN
                INSERT INTO finance_edit_events(book_id,entry_id,actor,operation,details) VALUES(b,e,actor,'organization.'||command,
                    jsonb_strip_nulls(jsonb_build_object('revision',result->'revision','previous_revision',current_row.revision,
                        'row_id',patch->'row_id','source_id',result->'source_id','classification',outcome->'classification','review_token',token)));
            END IF;
        EXCEPTION WHEN SQLSTATE 'F3001' THEN NULL;
            WHEN no_data_found OR integrity_constraint_violation OR raise_exception OR serialization_failure THEN
                outcome:=jsonb_build_object('entry_id',e,'status','error','error',CASE WHEN SQLSTATE='P0001' THEN SQLERRM
                    WHEN SQLSTATE='40001' THEN 'review expired' WHEN SQLSTATE='P0002' THEN 'reference not found' ELSE 'constraint rejected' END);
        END;
        IF outcome->>'status'<>'error' THEN affected:=affected+1; END IF;
        outcome_bytes:=outcome_bytes+octet_length(outcome::text);
        outcomes:=outcomes||jsonb_build_array(outcome);
    END LOOP;
    RETURN jsonb_build_object('affected',affected,'outcomes',outcomes);
END $$;

ALTER FUNCTION finance_apply(text,text,text,jsonb) RENAME TO finance_before_organization;
CREATE FUNCTION finance_apply(org text,actor text,op text,args jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE b uuid:=(args->>'book_id')::uuid; guide jsonb;
BEGIN
    IF b IS NOT NULL AND NOT EXISTS(SELECT FROM finance_books WHERE id=b AND organization_id=org AND owner_id=actor) THEN RAISE NO_DATA_FOUND; END IF;
    IF op IN ('budgets.target','budgets.envelope') AND args ? 'group_id' AND EXISTS(
        SELECT FROM finance_category_groups WHERE book_id=b AND id=(args->>'group_id')::uuid AND archived)
        THEN RAISE EXCEPTION 'destination group archived'; END IF;
    IF op='accounts.directory' THEN RETURN finance_manage_account(b,actor,'accounts.list',args);
    ELSIF op='statements.match_candidates' THEN
        IF NOT EXISTS(SELECT FROM finance_entries WHERE book_id=b AND id=(args->>'entry_id')::uuid) THEN RAISE NO_DATA_FOUND; END IF;
        RETURN jsonb_build_object('rows',coalesce((SELECT jsonb_agg(to_jsonb(v) ORDER BY id) FROM
            (SELECT r.id,r.source_ref,r.description,r.financial_date,r.signed_minor::text,r.sources FROM finance_match_details r
             WHERE r.book_id=b AND r.entry_id IS NULL AND (args->>'after_id' IS NULL OR r.id>(args->>'after_id')::uuid)
             AND EXISTS(SELECT FROM finance_postings p WHERE (p.book_id,p.entry_id,p.account_id,p.financial_date,p.signed_minor)=
                (b,(args->>'entry_id')::uuid,r.account_id,r.financial_date,r.signed_minor)) ORDER BY r.id LIMIT 100)v),'[]'));
    ELSIF op='statements.stage' THEN RETURN finance_preview_document(b,args||jsonb_build_object('rows',args->'merchant_rows'));
    ELSIF op IN ('accounts.list','accounts.inspect','accounts.manage') THEN RETURN finance_manage_account(b,actor,op,args);
    ELSIF op LIKE 'groups.%' OR op IN ('categories.restore','categories.move','categories.preview_move') THEN RETURN finance_manage_group(b,actor,op,args);
    ELSIF op LIKE 'tags.%' THEN RETURN finance_manage_tag(b,actor,op,args);
    ELSIF op LIKE 'rules.%' THEN RETURN finance_manage_rule(b,actor,op,args);
    ELSIF op='organization.history' THEN
        RETURN jsonb_build_object('events',coalesce((SELECT jsonb_agg(to_jsonb(v) ORDER BY id DESC) FROM
            (SELECT * FROM finance_organization_events WHERE book_id=b AND (object_id=(args->>'object_id')::uuid OR
                details->>'destination_id'=args->>'object_id' OR details->>'from_group'=args->>'object_id' OR
                details->'members' @> jsonb_build_array(jsonb_build_object('category_id',args->>'object_id')))
            AND (args->>'before_sequence' IS NULL OR id<(args->>'before_sequence')::bigint) ORDER BY id DESC LIMIT 100)v),'[]'));
    ELSIF op LIKE 'organization.%' THEN RETURN finance_bulk_organization(org,actor,op,args);
    ELSIF op='guide.get' THEN
        guide:=finance_before_organization(org,actor,op,args);
        RETURN guide||jsonb_build_object('guide',(guide->>'guide')||' Inspect accounts before deletion and pass its review_token. Archive used accounts. Use groups.inspect with group_action for delete or merge review. A merge also needs destination_id. Preview category moves and tag merges with categories.preview_move and tags.inspect. Supply current expected_revision on changes. statements.match_candidates lists possibilities for human review. Verify original source and merchant references. For rules use explicit descriptions or merchants and inspect staged suggestions. rules.replace replaces the full definition. organization.preview takes up to 50 distinct entries: metadata with memo or line_edits, link with source_label, match or classify with row_id. Review each outcome and copy its review_token to that change in organization.apply. Keep the same arguments and key on uncertain writes. Retry corrected errors separately. Use entries.preview_correction for money changes.');
    END IF;
    RETURN finance_before_organization(org,actor,op,args);
END $$;
REVOKE ALL ON FUNCTION finance_apply(text,text,text,jsonb),finance_domain(text,text,text,jsonb),
    finance_review_token(jsonb),finance_account_dependencies(uuid,uuid),finance_manage_account(uuid,text,text,jsonb),
    finance_manage_group(uuid,text,text,jsonb),finance_manage_tag(uuid,text,text,jsonb),finance_canonical_tags(uuid,text[]),
    finance_register_tag(uuid,text),finance_classify(uuid,uuid,text,text,text),finance_manage_rule(uuid,text,text,jsonb),
    finance_bulk_organization(text,text,text,jsonb),finance_register_line_tags(),finance_check_group() FROM PUBLIC;
