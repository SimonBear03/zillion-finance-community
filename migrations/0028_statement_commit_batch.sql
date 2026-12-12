ALTER FUNCTION finance_apply(text,text,text,jsonb) RENAME TO finance_before_batch;

CREATE FUNCTION finance_apply(org text,actor text,op text,args jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    b uuid;
    decisions jsonb;
    duplicate_ids uuid[];
    decision jsonb;
    rid uuid;
    staged finance_statement_rows%ROWTYPE;
    applied jsonb;
    outcome jsonb;
    outcomes jsonb:='[]';
    err text;
BEGIN
    IF op='guide.get' THEN
        applied:=finance_before_batch(org,actor,op,args);
        RETURN applied||jsonb_build_object('guide',(applied->>'guide')||
            ' Use statements.commit_batch for 1–50 reviewed rows from one Book. Pass each staged row_id once, in review order. Set entry_id only for a verified match. Use category for a new posting and create_distinct:true only for a confirmed separate payment. Inspect every outcome. Recover an uncertain call with the identical arguments and idempotency key. After a recorded partial result, retry only corrected error rows with a new key.');
    END IF;
    IF op<>'statements.commit_batch' THEN RETURN finance_before_batch(org,actor,op,args); END IF;

    b:=(args->>'book_id')::uuid;
    IF NOT EXISTS(SELECT FROM finance_books WHERE id=b AND owner_id=actor AND organization_id=org) THEN RAISE NO_DATA_FOUND; END IF;
    decisions:=args->'reviewed_rows';
    IF jsonb_typeof(decisions) IS DISTINCT FROM 'array' OR jsonb_array_length(decisions) NOT BETWEEN 1 AND 50
        THEN RAISE EXCEPTION 'expected 1 to 50 reviewed rows'; END IF;

    SELECT ARRAY(SELECT (v->>'row_id')::uuid FROM jsonb_array_elements(decisions) v
        GROUP BY (v->>'row_id')::uuid HAVING count(*)>1) INTO duplicate_ids;

    FOR decision IN SELECT value FROM jsonb_array_elements(decisions) LOOP
        rid:=(decision->>'row_id')::uuid;
        SELECT * INTO staged FROM finance_statement_rows WHERE book_id=b AND id=rid;
        outcome:=jsonb_build_object('row_id',rid,'entry_id',staged.entry_id,'source_id',staged.document_id,'source_ref',staged.source_ref);
        err:=NULL;
        IF staged.id IS NULL THEN err:='row_not_found';
        ELSIF rid=ANY(duplicate_ids) THEN err:='duplicate_row_id';
        ELSIF decision ? 'entry_id' AND (decision ? 'category' OR (decision->>'create_distinct')::boolean IS TRUE)
            THEN err:='conflicting_choices';
        ELSE
            BEGIN
                applied:=finance_before_batch(org,actor,'statements.commit',decision||jsonb_build_object('book_id',b));
                -- Surface deferred posting checks inside this row's savepoint.
                SET CONSTRAINTS ALL IMMEDIATE;
                SET CONSTRAINTS ALL DEFERRED;
                outcome:=outcome||jsonb_build_object('entry_id',applied->'entry_id','status',
                    CASE WHEN staged.entry_id IS NOT NULL THEN 'already_applied'
                         WHEN decision ? 'entry_id' THEN 'matched' ELSE 'posted' END);
            EXCEPTION
                WHEN serialization_failure THEN
                    CASE SQLERRM
                    WHEN 'select the matching entry or confirm a distinct payment' THEN err:='review_match_or_distinct';
                    WHEN 'match conflict' THEN err:='different_existing_match';
                    ELSE RAISE;
                    END CASE;
                WHEN no_data_found THEN err:='reference_not_found';
                WHEN raise_exception THEN
                    CASE SQLERRM
                    WHEN 'invalid match' THEN err:='invalid_match';
                    WHEN 'unknown or archived category' THEN err:='invalid_category';
                    ELSE err:='posting_rejected';
                    END CASE;
                WHEN check_violation OR foreign_key_violation OR invalid_parameter_value OR numeric_value_out_of_range
                    THEN err:='posting_rejected';
            END;
        END IF;
        IF err IS NOT NULL THEN outcome:=outcome||jsonb_build_object('status','error','error',err); END IF;
        outcomes:=outcomes||jsonb_build_array(outcome);
    END LOOP;
    RETURN jsonb_build_object('outcomes',outcomes);
END $$;
REVOKE ALL ON FUNCTION finance_apply(text,text,text,jsonb) FROM PUBLIC;
