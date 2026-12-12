CREATE TABLE finance_recon_controls (
 book_id uuid NOT NULL,session_id uuid NOT NULL,source_id uuid NOT NULL,account_id uuid NOT NULL,
 revision bigint NOT NULL, controls jsonb NOT NULL,
 PRIMARY KEY(book_id,session_id,source_id,account_id),
 FOREIGN KEY(book_id,session_id,source_id) REFERENCES finance_session_sources,
 FOREIGN KEY(book_id,account_id) REFERENCES finance_accounts(book_id,id)
);
CREATE TABLE finance_reference_formats (
 book_id uuid NOT NULL,source_id uuid NOT NULL,account_id uuid NOT NULL,
 provider text NOT NULL,prefix text NOT NULL, revision bigint NOT NULL,
 PRIMARY KEY(book_id,source_id,account_id,prefix),
 FOREIGN KEY(book_id,source_id) REFERENCES finance_sources(book_id,id),
 FOREIGN KEY(book_id,account_id) REFERENCES finance_accounts(book_id,id)
);
CREATE TABLE finance_recon_plans (
 book_id uuid NOT NULL,id uuid NOT NULL DEFAULT gen_random_uuid(),session_id uuid NOT NULL,
 scope jsonb NOT NULL,revision bigint NOT NULL DEFAULT 1,created_at timestamptz NOT NULL DEFAULT now(),actor text NOT NULL,
 PRIMARY KEY(book_id,id),FOREIGN KEY(book_id,session_id) REFERENCES finance_import_sessions
);
CREATE TABLE finance_recon_items (
 book_id uuid NOT NULL,plan_id uuid NOT NULL,row_id uuid NOT NULL,group_key text NOT NULL,
 evidence jsonb NOT NULL, proposal text NOT NULL, decision jsonb NOT NULL,
 status text NOT NULL CHECK(status IN ('ready','exception','applied','stale','failed')), outcome jsonb,
 PRIMARY KEY(book_id,plan_id,row_id),FOREIGN KEY(book_id,plan_id) REFERENCES finance_recon_plans,
 FOREIGN KEY(book_id,row_id) REFERENCES finance_statement_rows(book_id,id)
);
CREATE INDEX finance_recon_group ON finance_recon_items(book_id,plan_id,group_key,status,row_id);
CREATE INDEX finance_recon_ready ON finance_recon_items(book_id,plan_id,status,row_id);
CREATE TABLE finance_recon_history (
 sequence bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,book_id uuid NOT NULL,plan_id uuid NOT NULL,row_id uuid NOT NULL,
 revision bigint NOT NULL,actor text NOT NULL,event text NOT NULL,detail jsonb NOT NULL,at_time timestamptz NOT NULL DEFAULT clock_timestamp(),
 FOREIGN KEY(book_id,plan_id,row_id) REFERENCES finance_recon_items
);
CREATE INDEX finance_recon_row_history ON finance_recon_history(book_id,plan_id,row_id,sequence);

-- Keep the original identifier in every observation. Only an explicit format can unify two namespaces.
CREATE FUNCTION finance_recon_identity(src uuid,ref text,provider text,prefix text) RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
 SELECT CASE WHEN provider IS NOT NULL AND starts_with(ref,prefix) AND length(ref)>length(prefix)
 THEN jsonb_build_array('provider',provider,substr(ref,length(prefix)+1))
 ELSE jsonb_build_array('source',src,ref) END
$$;

CREATE FUNCTION finance_recon_evidence(b uuid,ids uuid[]) RETURNS TABLE(row_id uuid,evidence jsonb)
LANGUAGE sql STABLE SET jit=off AS $$
 WITH observations AS MATERIALIZED (
  SELECT r.*,a.currency,finance_recon_identity(r.document_id,r.source_ref,f.provider,f.prefix) identity_key,
   f.revision format_revision,coalesce(m.canonical,lower(btrim(coalesce(r.merchant,r.description)))) merchant_key
  FROM finance_statement_rows r JOIN finance_accounts a ON (a.book_id,a.id)=(r.book_id,r.account_id)
  LEFT JOIN LATERAL (SELECT provider,prefix,revision FROM finance_reference_formats
   WHERE (book_id,source_id,account_id)=(r.book_id,r.document_id,r.account_id) AND starts_with(r.source_ref,prefix)
   ORDER BY length(prefix) DESC LIMIT 1) f ON true
  LEFT JOIN finance_merchant_aliases m ON m.book_id=b AND m.spelling=lower(btrim(coalesce(r.merchant,r.description)))
  WHERE r.book_id=b
 ), selected AS MATERIALIZED (SELECT * FROM observations WHERE id=ANY(ids)),
 movements AS MATERIALIZED (
  SELECT p.account_id,p.entry_id,p.financial_date,p.currency,sum(p.signed_minor) amount,e.kind,e.memo,e.revision
  FROM finance_postings p JOIN finance_current_entries e USING(book_id,entry_id) WHERE p.book_id=b
  GROUP BY p.account_id,p.entry_id,p.financial_date,p.currency,e.kind,e.memo,e.revision
 ), refs AS MATERIALIZED (
  SELECT account_id,entry_id,identity_key,document_id,source_ref FROM observations WHERE entry_id IS NOT NULL
  UNION SELECT o.account_id,p.entry_id,o.identity_key,o.document_id,o.source_ref FROM observations o JOIN finance_active_parts p ON p.book_id=b AND p.row_id=o.id
  UNION SELECT coalesce(w.account_id,j.account_id),i.entry_id,finance_recon_identity(i.source_id,i.source_ref,f.provider,f.prefix),i.source_id,i.source_ref
   FROM finance_reviewed_instructions i JOIN finance_current_entries j USING(book_id,entry_id) LEFT JOIN finance_statement_rows w ON w.book_id=b AND w.id=(i.payload->>'row_id')::uuid
   LEFT JOIN LATERAL (SELECT provider,prefix FROM finance_reference_formats
    WHERE (book_id,source_id,account_id)=(i.book_id,i.source_id,coalesce(w.account_id,j.account_id)) AND starts_with(i.source_ref,prefix) ORDER BY length(prefix) DESC LIMIT 1)f ON true WHERE i.book_id=b
 ), matches AS (
  SELECT s.id,m.entry_id,false reference_match,NULL::jsonb reference FROM selected s JOIN movements m ON m.account_id=s.account_id
   AND m.amount=s.signed_minor AND m.financial_date BETWEEN s.financial_date-3 AND s.financial_date+3
  UNION ALL SELECT s.id,r.entry_id,true,jsonb_build_object('source_id',r.document_id,'source_ref',r.source_ref) FROM selected s JOIN refs r ON r.account_id=s.account_id AND r.identity_key=s.identity_key
 ), ranked AS (
  SELECT u.*,m.revision,m.kind,m.financial_date,m.amount,m.memo,row_number() OVER(PARTITION BY u.id ORDER BY u.strong DESC,u.entry_id) n
  FROM (SELECT id,entry_id,bool_or(reference_match) strong,min(reference::text)::jsonb reference FROM matches GROUP BY id,entry_id)u JOIN selected s ON s.id=u.id
  JOIN movements m ON m.entry_id=u.entry_id AND m.account_id=s.account_id
 ), candidates AS (
  SELECT id,count(*) total,jsonb_agg(jsonb_build_object('entry_id',entry_id,'revision',revision,'kind',kind,'date',financial_date,
   'amount_minor',amount,'memo',memo,'reference_match',strong,'supporting_reference',reference) ORDER BY n) FILTER(WHERE n<=8) examples FROM ranked GROUP BY id
 ), peer_pairs AS (
  SELECT s.id,o.id peer_id FROM selected s JOIN observations o ON o.account_id=s.account_id AND o.identity_key=s.identity_key AND o.id<>s.id
  UNION
  SELECT s.id,o.id FROM selected s JOIN observations o ON o.currency=s.currency AND abs(o.signed_minor)=abs(s.signed_minor)
   AND o.financial_date BETWEEN s.financial_date-3 AND s.financial_date+3 AND o.id<>s.id AND
   ((o.signed_minor=s.signed_minor AND (o.account_id=s.account_id OR o.merchant_key=s.merchant_key))
    OR (o.signed_minor=-s.signed_minor AND (o.account_id<>s.account_id OR o.merchant_key=s.merchant_key)))
 ), peer_hits AS (
  SELECT s.id,o.id peer_id,o.entry_id,o.work_status,o.document_id,o.source_ref,o.signed_minor,o.financial_date,
   CASE WHEN s.account_id=o.account_id AND s.identity_key=o.identity_key THEN 'shared_reference'
   WHEN o.signed_minor=-s.signed_minor AND o.account_id<>s.account_id THEN 'possible_transfer'
   WHEN o.signed_minor=-s.signed_minor THEN 'possible_refund' ELSE 'similar_payment' END reason
  FROM peer_pairs k JOIN selected s ON s.id=k.id JOIN observations o ON o.id=k.peer_id
 ), peers AS (
  SELECT id,count(*) total,bool_or(reason='shared_reference' AND own_source=document_id) repeated,bool_or(reason='shared_reference' AND (signed_minor<>own_amount OR financial_date<>own_date)) conflicting,
   jsonb_agg(jsonb_build_object('row_id',peer_id,'source_id',document_id,'source_ref',source_ref,'entry_id',entry_id,'reason',reason,
    'amount_minor',signed_minor,'date',financial_date,'status',work_status) ORDER BY n) FILTER(WHERE n<=8) examples
  FROM (SELECT h.*,s.signed_minor own_amount,s.financial_date own_date,s.document_id own_source,row_number() OVER(PARTITION BY h.id ORDER BY (reason='shared_reference') DESC,peer_id) n
   FROM peer_hits h JOIN selected s ON s.id=h.id)x GROUP BY id
 )
 SELECT s.id,jsonb_build_object('source_id',s.document_id,'source_ref',s.source_ref,'identity',s.identity_key,'format_revision',s.format_revision,
 'account_id',s.account_id,'date',s.financial_date,'currency',s.currency,'amount_minor',s.signed_minor,'merchant',s.merchant_key,'description',s.description,
 'row_revision',s.match_revision,'disposition',s.work_status,'entry_id',s.entry_id,
 'classification',finance_classify(b,s.account_id,s.description,s.merchant,CASE WHEN s.signed_minor>0 THEN 'income' ELSE 'expense' END),
 'staged_classification',s.suggestion,'valuation',finance_row_value(b,r,'{}'),
 'candidate_count',coalesce(c.total,0),'candidates',coalesce(c.examples,'[]'),'peer_count',coalesce(h.total,0),
 'peers',coalesce(h.examples,'[]'),'reference_conflict',coalesce(h.conflicting,false),'repeated_in_source',coalesce(h.repeated,false),
 'pending_card',EXISTS(SELECT FROM finance_card_purchases p WHERE p.book_id=b AND p.funding_id=s.account_id AND p.transfer_id IS NULL
  AND s.signed_minor<0 AND (p.recognition->>'date')::date<=s.financial_date))
 FROM selected s JOIN finance_statement_rows r ON r.book_id=b AND r.id=s.id LEFT JOIN candidates c ON c.id=s.id LEFT JOIN peers h ON h.id=s.id
$$;

CREATE FUNCTION finance_recon_proposal(e jsonb) RETURNS text LANGUAGE sql IMMUTABLE AS $$
 SELECT CASE
 WHEN (e->>'reference_conflict')::boolean THEN 'reference_conflict'
 WHEN (e->>'repeated_in_source')::boolean THEN 'duplicate_observation'
 WHEN (e->>'candidate_count')::int=1 AND (e#>>'{candidates,0,reference_match}')::boolean AND e#>'{candidates,0,amount_minor}'=e->'amount_minor'
 AND e#>'{candidates,0,date}'=e->'date' THEN 'reference_match'
 WHEN (e->>'candidate_count')::int>0 THEN 'review_candidates'
 WHEN (e->>'peer_count')::int>0 THEN 'review_related_rows'
 WHEN (e->>'pending_card')::boolean THEN 'pending_settlement'
 WHEN e#>>'{valuation,basis}'='valuation_required' THEN 'valuation_required'
 WHEN e->'classification'=e->'staged_classification' AND NOT (e#>>'{classification,conflict}')::boolean
 AND e#>>'{classification,category}' IS NOT NULL THEN 'rule_post'
 ELSE 'review_classification' END
$$;
REVOKE ALL ON FUNCTION finance_recon_identity(uuid,text,text,text),finance_recon_evidence(uuid,uuid[]),finance_recon_proposal(jsonb) FROM PUBLIC;
