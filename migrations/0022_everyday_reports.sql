CREATE VIEW finance_spending_lines AS
SELECT l.book_id,l.logical_id line_id,l.entry_id,l.revision,r.financial_date,r.memo,l.currency,l.native_minor,l.book_minor,
    l.side,m.current_id category_id,c.name category,l.conversion_basis
FROM finance_posting_lines l JOIN finance_current_entries r USING(book_id,entry_id,revision)
JOIN finance_ledger_accounts a ON (a.book_id,a.id)=(l.book_id,l.ledger_account_id)
LEFT JOIN finance_category_reporting m ON (m.book_id,m.original_id)=(l.book_id,l.category_id)
LEFT JOIN finance_categories c ON (c.book_id,c.id)=(m.book_id,m.current_id)
WHERE a.role='spending';

CREATE FUNCTION finance_spending_report(b uuid,args jsonb,detail boolean) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    bk finance_books%ROWTYPE;
    first_day date;
    last_day date;
    cid uuid:=(args->>'category_id')::uuid;
    period_name text:=args->>'period';
    data jsonb;
BEGIN
    SELECT * INTO STRICT bk FROM finance_books WHERE id=b;
    last_day:=coalesce((args->>'date')::date,(now() AT TIME ZONE bk.timezone)::date);
    IF period_name='custom' THEN
        first_day:=(args->>'from')::date;
        last_day:=(args->>'to')::date;
        IF args ? 'date' OR first_day IS NULL OR last_day IS NULL THEN RAISE EXCEPTION 'supply both custom dates'; END IF;
    ELSE
        IF args ?| ARRAY['from','to'] THEN RAISE EXCEPTION 'use custom period for explicit dates'; END IF;
        first_day:=date_trunc(CASE period_name WHEN 'month_to_date' THEN 'month' WHEN 'year_to_date' THEN 'year' END,last_day)::date;
    END IF;
    IF first_day IS NULL OR first_day>last_day THEN RAISE EXCEPTION 'invalid period'; END IF;
    IF last_day>first_day+interval '100 years' THEN RAISE EXCEPTION 'report range exceeds 100 years'; END IF;
    IF cid IS NOT NULL AND NOT EXISTS(SELECT FROM finance_categories WHERE book_id=b AND id=cid) THEN RAISE NO_DATA_FOUND; END IF;
    IF detail THEN
        SELECT jsonb_build_object('lines',coalesce(jsonb_agg(to_jsonb(d) ORDER BY line_id),'[]')) INTO data FROM
            (SELECT line_id,entry_id,revision,financial_date,memo,category_id,category,currency,side,native_minor::text,book_minor::text,conversion_basis
             FROM finance_spending_lines WHERE book_id=b AND financial_date BETWEEN first_day AND last_day
             AND (cid IS NULL OR category_id=cid) AND (args->>'after_id' IS NULL OR line_id>(args->>'after_id')::uuid)
             ORDER BY line_id LIMIT 100) d;
    ELSE
        WITH lines AS MATERIALIZED (
            SELECT financial_date,category_id,category,CASE side WHEN 'debit' THEN book_minor ELSE 0 END gross,
                CASE side WHEN 'credit' THEN book_minor ELSE 0 END refunds FROM finance_spending_lines
            WHERE book_id=b AND financial_date BETWEEN first_day AND last_day AND (cid IS NULL OR category_id=cid)
        ), months AS (
            SELECT d::date AS month,coalesce(sum(gross),0) gross,coalesce(sum(refunds),0) refunds
            FROM generate_series(date_trunc('month',first_day),last_day,interval '1 month') d
            LEFT JOIN lines ON date_trunc('month',financial_date)=d GROUP BY d
        ), cumulative AS (
            SELECT month,gross::text gross_minor,refunds::text refunds_minor,(gross-refunds)::text net_minor,
                (sum(gross-refunds) OVER(ORDER BY month))::text cumulative_minor FROM months
        ), categories AS (
            SELECT category_id,category,sum(gross)::text gross_minor,sum(refunds)::text refunds_minor,
                sum(gross-refunds)::text net_minor FROM lines GROUP BY category_id,category
        )
        SELECT jsonb_build_object('gross_minor',coalesce(sum(gross),0)::text,'refunds_minor',coalesce(sum(refunds),0)::text,
            'net_minor',coalesce(sum(gross-refunds),0)::text,'months',(SELECT jsonb_agg(to_jsonb(x) ORDER BY month) FROM cumulative x),
            'categories',coalesce((SELECT jsonb_agg(to_jsonb(x) ORDER BY category_id) FROM categories x),'[]')) INTO data FROM lines;
    END IF;
    RETURN data||jsonb_build_object('from',first_day,'to',last_day,'currency',bk.currency,'timezone',bk.timezone);
END;
$$;

CREATE FUNCTION finance_compare_items(b uuid,args jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    i uuid; info jsonb; obj jsonb; result jsonb:='[]'; seen uuid[]:='{}';
BEGIN
    FOR i IN SELECT value::uuid FROM jsonb_array_elements_text(args->'item_ids') LOOP
        IF i=ANY(seen) THEN RAISE EXCEPTION 'duplicate item'; END IF;
        seen:=array_append(seen,i);
        info:=finance_item_action(b,'items.inspect',args||jsonb_build_object('item_id',i));
        obj:=info->'item';
        result:=result||jsonb_build_array((info-ARRAY['events','allocations','item'])||jsonb_build_object(
            'item_id',i,'name',obj->'name','acquired_on',obj->'acquired_on',
            'disposed_on',CASE WHEN (obj->>'disposed_on')::date<=(args->>'date')::date THEN obj->'disposed_on' END,
            'usage_known',(info->>'uses')::int>0));
    END LOOP;
    RETURN jsonb_build_object('items',result);
END;
$$;

CREATE FUNCTION finance_portfolio_report(b uuid,dt date) RETURNS jsonb LANGUAGE sql STABLE AS $$
WITH positions AS (
    SELECT p.id position_id,p.symbol,a.name,a.currency,v.observed_on,v.amount_minor valuation_minor,v.source valuation_source,
        coalesce(t.buy,0) purchases,coalesce(t.sale,0) proceeds,coalesce(t.gain,0) realized,
        lots.basis,lots.qty,
        CASE WHEN lots.qty=0 THEN 0 WHEN v.observed_on IS NOT NULL AND NOT EXISTS(
            SELECT FROM finance_trades WHERE book_id=b AND position_id=p.id AND trade_date>v.observed_on AND trade_date<=dt)
            THEN v.amount_minor-lots.basis END unrealized
    FROM finance_positions p JOIN finance_accounts a ON (a.book_id,a.id)=(p.book_id,p.account_id)
    LEFT JOIN LATERAL (SELECT * FROM finance_investment_values WHERE book_id=b AND account_id=a.id AND observed_on<=dt ORDER BY observed_on DESC,revision DESC LIMIT 1) v ON true
    CROSS JOIN LATERAL (SELECT coalesce(sum(basis_minor),0) basis,coalesce(sum(quantity),0) qty FROM finance_open_lots(b,p.id,dt)) lots
    CROSS JOIN LATERAL (SELECT sum(amount_minor+fees_minor) FILTER(WHERE side='buy') buy,
        sum(amount_minor-fees_minor) FILTER(WHERE side='sell') sale,sum(amount_minor-fees_minor-basis_minor) FILTER(WHERE side='sell') gain
        FROM finance_trades WHERE book_id=b AND position_id=p.id AND trade_date<=dt) t
    WHERE p.book_id=b
)
SELECT jsonb_build_object('as_of',dt,'positions',coalesce(jsonb_agg(jsonb_build_object('position_id',position_id,'symbol',symbol,'name',name,
    'currency',currency,'quantity',qty::text,'purchases_including_fees_minor',purchases::text,'net_sale_proceeds_minor',proceeds::text,
    'net_cash_invested_minor',(purchases-proceeds)::text,'remaining_basis_minor',basis::text,'realized_gain_minor',realized::text,
    'unrealized_gain_minor',unrealized::text,'valuation_date',observed_on,'valuation_minor',valuation_minor::text,'valuation_source',valuation_source)
    ORDER BY position_id),'[]')) FROM positions;
$$;
REVOKE ALL ON FUNCTION finance_portfolio_report(uuid,date),finance_compare_items(uuid,jsonb),finance_spending_report(uuid,jsonb,boolean) FROM PUBLIC;

-- Cash contributions cross the selected portfolio boundary. Exclude trades and
-- transfers between custody positions and the selected settlement accounts.
CREATE FUNCTION finance_portfolio_funding(b uuid,dt date,selected jsonb) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE result jsonb;
BEGIN
    IF selected IS NULL THEN RETURN jsonb_build_object('funding_status','select_brokerage_cash_accounts'); END IF;
    IF EXISTS(SELECT FROM jsonb_array_elements_text(selected) s WHERE NOT EXISTS(
        SELECT FROM finance_accounts a WHERE a.book_id=b AND a.id=s::uuid AND a.kind IN ('cash','bank','asset'))) THEN RAISE NO_DATA_FOUND; END IF;
    WITH inside AS (SELECT value::uuid id FROM jsonb_array_elements_text(selected) UNION SELECT account_id FROM finance_positions WHERE book_id=b),
    boundary_entries AS (
        SELECT r.* FROM finance_current_entries r WHERE r.book_id=b AND r.financial_date<=dt AND r.kind='transfer'
        AND (EXISTS(SELECT FROM inside WHERE id=r.account_id) <> EXISTS(SELECT FROM inside WHERE id=r.counter_account_id))
        AND NOT EXISTS(SELECT FROM finance_trades t WHERE t.book_id=b AND t.principal_entry=r.entry_id)
    ), flows AS (
        SELECT p.currency,p.signed_minor amount FROM boundary_entries r JOIN finance_postings p USING(book_id,entry_id)
        JOIN inside ON inside.id=p.account_id
    )
    SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY currency),'[]') INTO result FROM (
        SELECT currency,coalesce(sum(amount) FILTER(WHERE amount>0),0)::text contributions_minor,
        (-coalesce(sum(amount) FILTER(WHERE amount<0),0))::text withdrawals_minor,sum(amount)::text net_contributions_minor FROM flows GROUP BY currency
    ) x;
    RETURN jsonb_build_object('funding_status','selected_accounts','brokerage_cash_account_ids',selected,'external_funding',result);
END;
$$;

CREATE FUNCTION finance_wealth_breakdown(b uuid,dt date) RETURNS jsonb LANGUAGE sql STABLE AS $$
WITH report AS (SELECT finance_wealth(b,dt) data), labeled AS (
    SELECT value||jsonb_build_object('account_name',a.name,'component',CASE
        WHEN l.direction IN ('lent','reimbursable') THEN 'receivables'
        WHEN a.kind IN ('liability','credit') THEN 'debts'
        WHEN p.id IS NOT NULL OR value->>'statement_date' IS NOT NULL THEN 'investments'
        WHEN a.kind IN ('cash','bank') THEN 'cash' ELSE 'other_assets' END) v
    FROM report,jsonb_array_elements(data->'valuations') JOIN finance_accounts a ON a.book_id=b AND a.id=(value->>'account_id')::uuid
    LEFT JOIN finance_positions p ON (p.book_id,p.account_id)=(a.book_id,a.id)
    LEFT JOIN finance_loans l ON (l.book_id,l.account_id)=(a.book_id,a.id)
)
SELECT data||jsonb_build_object('valuations',coalesce((SELECT jsonb_agg(v ORDER BY v->>'account_id') FROM labeled),'[]')) FROM report;
$$;
REVOKE ALL ON FUNCTION finance_portfolio_funding(uuid,date,jsonb),finance_wealth_breakdown(uuid,date) FROM PUBLIC;
