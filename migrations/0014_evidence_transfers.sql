-- Transfer bytes in bounded Gateway messages. Publication verifies both the
-- declared length and digest before creating the normal recoverable evidence.
ALTER TABLE finance_evidence DROP CONSTRAINT finance_evidence_contents_check;
ALTER TABLE finance_evidence ADD CHECK(octet_length(contents) BETWEEN 1 AND 16777216);
CREATE TABLE finance_uploads (
    book_id uuid NOT NULL,id uuid NOT NULL DEFAULT gen_random_uuid(),entry_id uuid NOT NULL,
    name text NOT NULL,media_type text NOT NULL,byte_size integer NOT NULL CHECK(byte_size BETWEEN 1 AND 16777216),
    digest text NOT NULL CHECK(digest ~ '^[a-f0-9]{64}$'),expires_at timestamptz NOT NULL DEFAULT now()+interval '1 day',
    PRIMARY KEY(book_id,id), FOREIGN KEY(book_id,entry_id) REFERENCES finance_entries(book_id,id)
);
CREATE TABLE finance_upload_chunks (
    book_id uuid NOT NULL,upload_id uuid NOT NULL,part integer NOT NULL CHECK(part>=0),
    contents bytea NOT NULL CHECK(octet_length(contents) BETWEEN 1 AND 30000),
    PRIMARY KEY(book_id,upload_id,part),FOREIGN KEY(book_id,upload_id) REFERENCES finance_uploads(book_id,id) ON DELETE CASCADE
);
CREATE FUNCTION finance_evidence_transfer(b uuid,op text,args jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    u finance_uploads%ROWTYPE;
    obj finance_evidence%ROWTYPE;
    part_number integer:=(args->>'part')::integer;
    data bytea;
    expected integer;
    eid uuid;
BEGIN
    IF op='evidence.read_part' THEN
        SELECT * INTO STRICT obj FROM finance_evidence WHERE book_id=b AND id=(args->>'evidence_id')::uuid AND NOT deleted;
        IF part_number<0 OR part_number*30000>=length(obj.contents) THEN RAISE EXCEPTION 'invalid part'; END IF;
        RETURN jsonb_build_object('part',part_number,'byte_size',length(obj.contents),'sha256',encode(sha256(obj.contents),'hex'),
            'base64',replace(encode(substring(obj.contents FROM part_number*30000+1 FOR 30000),'base64'),chr(10),''));
    END IF;
    DELETE FROM finance_uploads WHERE book_id=b AND expires_at<=now();
    IF op='evidence.prepare' THEN
        IF (SELECT coalesce(sum(byte_size),0) FROM finance_uploads WHERE book_id=b)+(args->>'byte_size')::int>67108864
        THEN RAISE EXCEPTION 'pending upload capacity reached'; END IF;
        INSERT INTO finance_uploads(book_id,entry_id,name,media_type,byte_size,digest)
        VALUES(b,(args->>'entry_id')::uuid,args->>'name',args->>'media_type',(args->>'byte_size')::int,args->>'sha256') RETURNING * INTO u;
        RETURN jsonb_build_object('upload_id',u.id,'part_bytes',30000,'expires_at',u.expires_at);
    END IF;
    SELECT * INTO STRICT u FROM finance_uploads WHERE book_id=b AND id=(args->>'upload_id')::uuid AND expires_at>now();
    IF op='evidence.put_part' THEN
        expected:=least(30000,u.byte_size-part_number*30000);
        data:=decode(args->>'base64','base64');
        IF expected<=0 OR length(data)<>expected THEN RAISE EXCEPTION 'invalid part length'; END IF;
        INSERT INTO finance_upload_chunks VALUES(b,u.id,part_number,data) ON CONFLICT DO NOTHING;
        IF NOT FOUND AND NOT EXISTS(SELECT FROM finance_upload_chunks c WHERE c.book_id=b AND c.upload_id=u.id AND c.part=part_number AND c.contents=data)
        THEN RAISE EXCEPTION 'conflicting part' USING ERRCODE='40001'; END IF;
        RETURN jsonb_build_object('upload_id',u.id,'part',part_number);
    END IF;
    SELECT string_agg(contents,''::bytea ORDER BY part) INTO data FROM finance_upload_chunks WHERE book_id=b AND upload_id=u.id;
    IF length(data) IS DISTINCT FROM u.byte_size OR encode(sha256(data),'hex')<>u.digest THEN RAISE EXCEPTION 'incomplete upload or digest mismatch'; END IF;
    INSERT INTO finance_evidence(book_id,entry_id,name,media_type,contents) VALUES(b,u.entry_id,u.name,u.media_type,data) RETURNING id INTO eid;
    DELETE FROM finance_uploads WHERE book_id=b AND id=u.id;
    RETURN jsonb_build_object('evidence_id',eid,'revision',1,'sha256',u.digest,'byte_size',u.byte_size);
END;
$$;
REVOKE ALL ON FUNCTION finance_evidence_transfer(uuid,text,jsonb) FROM PUBLIC;
