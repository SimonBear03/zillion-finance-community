-- Run as the migration owner in the dedicated Finance database.
-- Supply the NOLOGIN/LOGIN runtime role through psql -v runtime_role=...
BEGIN;
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
GRANT USAGE ON SCHEMA public TO :"runtime_role";
GRANT SELECT ON _sqlx_migrations TO :"runtime_role";
GRANT SELECT, INSERT ON finance_books, finance_accounts, finance_entries,
    finance_entry_revisions, finance_rates, finance_rules, finance_plans,
    finance_reconciliations, finance_receipts TO :"runtime_role";
-- PostgreSQL requires an UPDATE privilege for SELECT ... FOR SHARE / FOR UPDATE.
GRANT UPDATE (id) ON finance_books, finance_entries TO :"runtime_role";
GRANT SELECT, INSERT ON finance_installments, finance_obligations,
    finance_items, finance_statement_rows TO :"runtime_role";
GRANT UPDATE (payment_id) ON finance_installments TO :"runtime_role";
GRANT UPDATE (disposed_on,refund_id,revision) ON finance_items TO :"runtime_role";
GRANT UPDATE (entry_id) ON finance_statement_rows TO :"runtime_role";
GRANT SELECT ON finance_postings, finance_current_entries TO :"runtime_role";
REVOKE EXECUTE ON FUNCTION finance_apply(text,text,text,jsonb), finance_ledger(text,text,text,jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION finance_apply(text,text,text,jsonb), finance_ledger(text,text,text,jsonb) TO :"runtime_role";
GRANT SELECT ON finance_book_preferences, finance_currencies TO :"runtime_role";
GRANT UPDATE (is_default) ON finance_books TO :"runtime_role";
REVOKE EXECUTE ON FUNCTION finance_domain(text,text,text,jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION finance_domain(text,text,text,jsonb) TO :"runtime_role";
GRANT SELECT ON finance_current_activity, finance_ledger_accounts,finance_posting_lines TO :"runtime_role";
GRANT EXECUTE ON FUNCTION finance_cashflow(jsonb),finance_plan_progress(jsonb),finance_inspect_journal(jsonb) TO :"runtime_role";
GRANT SELECT,INSERT ON finance_item_events,finance_item_allocations,finance_item_valuations TO :"runtime_role";
GRANT SELECT ON finance_line_identities TO :"runtime_role";
GRANT EXECUTE ON FUNCTION finance_link_item_amount(uuid,uuid,uuid,text,date,jsonb),finance_item_action(uuid,text,jsonb) TO :"runtime_role";
GRANT SELECT,INSERT ON finance_category_groups,finance_categories,finance_category_aliases TO :"runtime_role";
GRANT UPDATE (name,name_zh,revision,archived) ON finance_categories TO :"runtime_role";
GRANT EXECUTE ON FUNCTION finance_category_action(uuid,text,jsonb),finance_create_category(uuid,text,text,text,text,text) TO :"runtime_role";
GRANT SELECT,INSERT ON finance_budget_targets,finance_target_revisions,finance_budget_envelopes,finance_budget_allocations,finance_budget_funding TO :"runtime_role";
GRANT UPDATE(category_id) ON finance_obligations TO :"runtime_role";
GRANT EXECUTE ON FUNCTION finance_budget_action(uuid,text,text,jsonb),finance_budget_funds(uuid,date),finance_envelope_balances(uuid,date) TO :"runtime_role";
GRANT SELECT,INSERT ON finance_loans TO :"runtime_role";
GRANT EXECUTE ON FUNCTION finance_loan_action(uuid,text,jsonb) TO :"runtime_role";
GRANT SELECT,INSERT ON finance_investment_values TO :"runtime_role";
GRANT EXECUTE ON FUNCTION finance_investment_value(uuid,jsonb),finance_wealth(uuid,date) TO :"runtime_role";
GRANT SELECT,INSERT ON finance_positions,finance_trades,finance_lot_disposals TO :"runtime_role";
GRANT EXECUTE ON FUNCTION finance_position_action(text,text,text,jsonb),finance_open_lots(uuid,uuid,date) TO :"runtime_role";
GRANT SELECT,INSERT ON finance_category_merges TO :"runtime_role";
GRANT SELECT ON finance_category_reporting TO :"runtime_role";
GRANT UPDATE(category_id) ON finance_category_aliases TO :"runtime_role";
GRANT EXECUTE ON FUNCTION finance_category_merge(uuid,text,text,jsonb) TO :"runtime_role";
GRANT EXECUTE ON FUNCTION finance_trial_balance(uuid,date),finance_ledger_detail(uuid,jsonb) TO :"runtime_role";
GRANT SELECT,INSERT ON finance_stock_splits,finance_split_lots TO :"runtime_role";
GRANT EXECUTE ON FUNCTION finance_position_split(uuid,jsonb) TO :"runtime_role";
GRANT SELECT,INSERT ON finance_item_wealth_choices TO :"runtime_role";
GRANT EXECUTE ON FUNCTION finance_wealth(uuid,date),finance_account_wealth(uuid,date),finance_item_wealth_choice(uuid,jsonb),finance_book_action(text,text,text,jsonb) TO :"runtime_role";
GRANT EXECUTE ON FUNCTION finance_simple_item(uuid,text,jsonb) TO :"runtime_role";
GRANT EXECUTE ON FUNCTION finance_position_transfer(text,text,jsonb) TO :"runtime_role";
GRANT SELECT ON finance_spending_lines,finance_claim_movements TO :"runtime_role";
GRANT SELECT,INSERT ON finance_split_rules,finance_claim_allocations TO :"runtime_role";
GRANT EXECUTE ON FUNCTION finance_prior_apply(text,text,text,jsonb),finance_calculate_split(uuid,jsonb),finance_spending_report(uuid,jsonb,boolean),finance_compare_items(uuid,jsonb),finance_portfolio_report(uuid,date),finance_claims(uuid,date,uuid),finance_reimbursement_action(text,text,text,jsonb) TO :"runtime_role";
GRANT EXECUTE ON FUNCTION finance_portfolio_funding(uuid,date,jsonb),finance_wealth_breakdown(uuid,date) TO :"runtime_role";
GRANT UPDATE(amount_minor) ON finance_claim_allocations TO :"runtime_role";
GRANT SELECT, INSERT ON finance_sources,finance_entry_sources,finance_statement_sources TO :"runtime_role";
GRANT UPDATE(label,revision) ON finance_sources TO :"runtime_role";
GRANT SELECT ON finance_source_entries TO :"runtime_role";
GRANT EXECUTE ON FUNCTION finance_resolve_source(uuid,text),finance_before_sources(text,text,text,jsonb) TO :"runtime_role";
GRANT EXECUTE ON FUNCTION finance_preview_document(uuid,jsonb) TO :"runtime_role";
GRANT UPDATE(document_id) ON finance_statement_rows TO :"runtime_role";
GRANT SELECT ON finance_match_details TO :"runtime_role";
GRANT SELECT,INSERT ON finance_edit_events TO :"runtime_role";
GRANT EXECUTE ON FUNCTION finance_before_edits(text,text,text,jsonb),finance_annotate(uuid,text,jsonb),finance_review_changes(uuid,jsonb,jsonb,jsonb),finance_entry_postings(uuid,uuid) TO :"runtime_role";
GRANT EXECUTE ON FUNCTION finance_before_batch(text,text,text,jsonb) TO :"runtime_role";
GRANT UPDATE(name, archived, revision), DELETE ON finance_accounts TO :"runtime_role";
GRANT DELETE ON finance_ledger_accounts TO :"runtime_role";
GRANT UPDATE(name, name_zh, archived, revision), DELETE ON finance_category_groups TO :"runtime_role";
GRANT UPDATE(group_id) ON finance_categories TO :"runtime_role";
GRANT SELECT, INSERT ON finance_organization_events,finance_tags,finance_tag_aliases TO :"runtime_role";
GRANT UPDATE(name,merged_into,revision) ON finance_tags TO :"runtime_role";
GRANT UPDATE(tag_id) ON finance_tag_aliases TO :"runtime_role";
GRANT SELECT ON finance_current_tag_lines TO :"runtime_role";
GRANT UPDATE(rule_reviewable) ON finance_statement_rows TO :"runtime_role";
GRANT UPDATE,DELETE ON finance_rules TO :"runtime_role";
GRANT EXECUTE ON FUNCTION finance_apply(text,text,text,jsonb),finance_domain(text,text,text,jsonb),
    finance_before_organization(text,text,text,jsonb),finance_pre_classification_domain(text,text,text,jsonb),
    finance_review_token(jsonb),finance_account_dependencies(uuid,uuid),finance_manage_account(uuid,text,text,jsonb),
    finance_manage_group(uuid,text,text,jsonb),finance_manage_tag(uuid,text,text,jsonb),finance_canonical_tags(uuid,text[]),
    finance_register_tag(uuid,text),finance_classify(uuid,uuid,text,text,text),finance_manage_rule(uuid,text,text,jsonb),
    finance_bulk_organization(text,text,text,jsonb) TO :"runtime_role";
GRANT SELECT,INSERT ON finance_import_events TO :"runtime_role";
GRANT UPDATE(work_status,valuation,match_revision) ON finance_statement_rows TO :"runtime_role";
GRANT EXECUTE ON FUNCTION finance_before_reconstruction(text,text,text,jsonb),finance_row_value(uuid,finance_statement_rows,jsonb),finance_commit_reviewed(text,text,uuid,jsonb),finance_import_error(text) TO :"runtime_role";
GRANT SELECT,INSERT ON finance_reviewed_instructions,finance_refund_links TO :"runtime_role";
GRANT EXECUTE ON FUNCTION finance_before_journal_batches(text,text,text,jsonb),finance_review_instruction(text,text,uuid,jsonb,boolean),finance_check_refund(uuid,uuid,uuid) TO :"runtime_role";
GRANT EXECUTE ON FUNCTION finance_allocate(uuid,text,text,jsonb),finance_before_allocations(text,text,text,jsonb) TO :"runtime_role";
GRANT SELECT,INSERT ON finance_match_groups,finance_match_parts,finance_import_sessions,finance_session_sources TO :"runtime_role";
GRANT UPDATE(released) ON finance_match_groups TO :"runtime_role";
GRANT SELECT ON finance_active_parts TO :"runtime_role";
GRANT SELECT,INSERT ON finance_merchant_aliases TO :"runtime_role";
GRANT EXECUTE ON FUNCTION finance_before_relations(text,text,text,jsonb),finance_check_payment_relation(uuid,uuid,uuid,text) TO :"runtime_role";
GRANT SELECT,INSERT,DELETE ON finance_payment_relations TO :"runtime_role";
GRANT DELETE ON finance_refund_links TO :"runtime_role";
GRANT UPDATE(valuation_source) ON finance_rates TO :"runtime_role";
GRANT SELECT,INSERT ON finance_card_purchases,finance_purchase_clearing TO :"runtime_role";
GRANT UPDATE(transfer_id,fee_id,difference_id,settlement_row,settlement) ON finance_card_purchases TO :"runtime_role";
GRANT EXECUTE ON FUNCTION finance_before_pending_purchases(text,text,text,jsonb) TO :"runtime_role";
GRANT EXECUTE ON FUNCTION finance_before_pending_commit(text,text,uuid,jsonb),finance_commit_reviewed(text,text,uuid,jsonb) TO :"runtime_role";
GRANT EXECUTE ON FUNCTION finance_before_pending_instruction(text,text,uuid,jsonb,boolean),finance_review_instruction(text,text,uuid,jsonb,boolean) TO :"runtime_role";
GRANT SELECT,INSERT ON finance_recon_controls,finance_reference_formats,finance_recon_plans,finance_recon_items,finance_recon_history TO :"runtime_role";
GRANT UPDATE(controls,revision) ON finance_recon_controls TO :"runtime_role";
GRANT UPDATE(provider,prefix,revision) ON finance_reference_formats TO :"runtime_role";
GRANT UPDATE(revision) ON finance_recon_plans TO :"runtime_role";
GRANT UPDATE(decision,status,outcome) ON finance_recon_items TO :"runtime_role";
GRANT EXECUTE ON FUNCTION finance_recon_category(uuid,bigint,text),finance_before_workspace(text,text,text,jsonb),finance_recon_identity(uuid,text,text,text),finance_recon_evidence(uuid,uuid[]),finance_recon_proposal(jsonb),finance_recon_totals(uuid,uuid),finance_recon_decide(text,text,uuid,finance_recon_plans,jsonb),finance_recon_apply(text,text,uuid,finance_recon_plans),finance_recon_groups(uuid,uuid,text),finance_recon_csv_cell(text),finance_recon_report(uuid,uuid,text,jsonb) TO :"runtime_role";
COMMIT;
