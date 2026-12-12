use serde_json::{Value, json};
use sha2::{Digest, Sha256};

pub struct Operation {
    pub name: &'static str,
    pub description: &'static str,
    pub write: bool,
    pub required: &'static str,
    pub optional: &'static str,
}
macro_rules! op {
    ($name:literal,$desc:literal,$write:literal,$req:literal,$opt:literal) => {
        Operation {
            name: $name,
            description: $desc,
            write: $write,
            required: $req,
            optional: $opt,
        }
    };
}
pub const OPS: &[Operation] = &[
    op!(
        "reconciliation.configure",
        "Declare an expected statement or a provider reference convention",
        true,
        "book_id account_id source_label expected_version reason",
        "name session_id provider prefix format_revision source_kind from to expected_rows opening_minor closing_minor missing_evidence"
    ),
    op!(
        "reconciliation.analyze",
        "Save a fixed reconciliation plan from staged session rows",
        true,
        "book_id session_id",
        "source_id account_id from to previous_plan_id"
    ),
    op!(
        "reconciliation.summary",
        "Resume a session with source coverage, progress and latest plans",
        false,
        "book_id session_id",
        "after_id"
    ),
    op!(
        "reconciliation.review",
        "Inspect a saved revision, grouped proposals or individual evidence",
        false,
        "book_id plan_id",
        "group_key row_id after_id after_group before_sequence"
    ),
    op!(
        "reconciliation.decide",
        "Save an evidenced row or group decision on a reviewed revision",
        true,
        "book_id plan_id expected_revision resolution reason",
        "row_id group_key entry_id category book_amount_minor valuation_source create_distinct instruction purchase_id account_id fees_minor"
    ),
    op!(
        "reconciliation.apply",
        "Apply a bounded page of approved proposals from a fixed plan revision",
        true,
        "book_id plan_id expected_revision",
        ""
    ),
    op!(
        "reconciliation.verify",
        "Compare current balances and source controls for a session",
        false,
        "book_id session_id",
        "after_id"
    ),
    op!(
        "reconciliation.export",
        "Page through saved reconciliation evidence and outcomes",
        false,
        "book_id plan_id",
        "after_id row_id group_key format"
    ),
    op!(
        "purchases.pending",
        "List outstanding card purchases or inspect one purchase",
        false,
        "book_id",
        "purchase_id account_id after_id"
    ),
    op!(
        "purchases.recognize",
        "Record merchant evidence while the funding amount is pending",
        true,
        "book_id account_id currency purchase_amount_minor date category source_label source_ref",
        "book_amount_minor valuation_source memo create_distinct"
    ),
    op!(
        "purchases.settle",
        "Clear a reviewed purchase against its actual funding row",
        true,
        "book_id purchase_id row_id expected_revision reason",
        "book_amount_minor valuation_source fees_minor category create_distinct"
    ),
    op!(
        "entries.preview_relation",
        "Review a refund, fee or principal settlement relationship",
        false,
        "book_id entry_id destination_id expected_revision destination_revision relation reason",
        "purchase_amount_minor valuation_source unlink"
    ),
    op!(
        "entries.relate",
        "Apply a reviewed relationship between existing journals",
        true,
        "book_id entry_id destination_id expected_revision destination_revision relation reason review_token",
        "purchase_amount_minor valuation_source unlink"
    ),
    op!(
        "merchants.alias",
        "Associate an evidenced merchant spelling with a canonical name for search",
        true,
        "book_id merchant name reason",
        ""
    ),
    op!(
        "statements.unmatched",
        "List ledger movements without supporting evidence from this statement",
        false,
        "book_id source_id account_id from to",
        "after_id"
    ),
    op!(
        "statements.attempts",
        "Inspect failed staging or posting attempts by source and original reference",
        false,
        "book_id source_id",
        "source_ref before_sequence"
    ),
    op!(
        "entries.preview_batch",
        "Review source-qualified journal instructions and valued posting lines",
        false,
        "book_id instructions",
        ""
    ),
    op!(
        "entries.post_batch",
        "Post individually reviewed journal instructions",
        true,
        "book_id instructions",
        ""
    ),
    op!(
        "statements.candidates",
        "Find possible ledger movements across settlement dates; review evidence",
        false,
        "book_id row_id from to",
        "query after_id"
    ),
    op!(
        "statements.preview_allocation",
        "Verify a source allocation across one or more rows and movements",
        false,
        "book_id allocations reason",
        ""
    ),
    op!(
        "statements.allocate",
        "Attach reviewed statement evidence to existing movements",
        true,
        "book_id allocations reason review_token",
        ""
    ),
    op!(
        "statements.release_allocation",
        "Release an evidence allocation for a corrected review",
        true,
        "book_id allocation_id reason",
        ""
    ),
    op!(
        "imports.attach",
        "Group an existing statement source into a named reconstruction session",
        true,
        "book_id name source_id",
        ""
    ),
    op!(
        "imports.sessions",
        "List reconstruction sessions and their source references",
        false,
        "book_id",
        "after_id"
    ),
    op!(
        "statements.worklist",
        "Resume statement processing by source, account or disposition",
        false,
        "book_id",
        "source_id account_id row_id source_ref disposition after_id"
    ),
    op!(
        "statements.history",
        "Inspect row attempts and their outcomes",
        false,
        "book_id row_id",
        "before_sequence"
    ),
    op!(
        "statements.decide",
        "Exclude or reopen a reviewed row with a reason",
        true,
        "book_id row_id expected_revision disposition reason",
        ""
    ),
    op!(
        "statements.stage_batch",
        "Stage independent source rows with per-row outcomes",
        true,
        "book_id account_id merchant_rows source_label",
        ""
    ),
    op!(
        "statements.valuation",
        "Inspect settlement and Book valuation before posting",
        false,
        "book_id row_id",
        "book_amount_minor valuation_source"
    ),
    op!(
        "statements.period",
        "Compare source controls, row processing and ledger movements",
        false,
        "book_id source_id account_id from to",
        "opening_minor closing_minor expected_rows missing_evidence"
    ),
    op!(
        "statements.checkpoint",
        "Save a reconstruction period review with its evidence and discrepancies",
        true,
        "book_id source_id account_id from to",
        "opening_minor closing_minor expected_rows missing_evidence"
    ),
    op!(
        "statements.checkpoints",
        "Read saved period reviews for a source",
        false,
        "book_id source_id",
        "before_sequence"
    ),
    op!(
        "statements.match_candidates",
        "List unlinked statement rows to review for an explicitly selected entry",
        false,
        "book_id entry_id",
        "after_id"
    ),
    op!(
        "organization.history",
        "Inspect the audit trail for an organizational object",
        false,
        "book_id object_id",
        "before_sequence"
    ),
    op!(
        "accounts.directory",
        "List accounts with optional archived accounts",
        false,
        "book_id",
        "after_id include_archived"
    ),
    op!(
        "accounts.inspect",
        "Inspect account dependencies and preview deletion eligibility",
        false,
        "book_id account_id",
        ""
    ),
    op!(
        "accounts.manage",
        "Rename, archive, restore or delete a reviewed unused account",
        true,
        "book_id account_id expected_revision account_action",
        "name review_token"
    ),
    op!(
        "groups.list",
        "List category groups",
        false,
        "book_id",
        "after_id"
    ),
    op!(
        "groups.inspect",
        "Inspect members and budget impact or preview a group merge or deletion",
        false,
        "book_id group_id",
        "group_action destination_id"
    ),
    op!(
        "groups.create",
        "Create an income or expense category group",
        true,
        "book_id flow name",
        "name_zh"
    ),
    op!(
        "groups.manage",
        "Rename, archive, restore, delete or merge a reviewed group",
        true,
        "book_id group_id expected_revision group_action",
        "name name_zh destination_id review_token"
    ),
    op!(
        "categories.restore",
        "Restore an archived category",
        true,
        "book_id category_id expected_revision",
        ""
    ),
    op!(
        "categories.preview_move",
        "Review group and budget impacts before moving a category",
        false,
        "book_id category_id destination_id",
        ""
    ),
    op!(
        "categories.move",
        "Move a reviewed category to its destination group",
        true,
        "book_id category_id destination_id expected_revision review_token",
        ""
    ),
    op!(
        "tags.list",
        "List tags and distinct transaction and line counts",
        false,
        "book_id",
        "after_id"
    ),
    op!(
        "tags.inspect",
        "Inspect tagged lines and preview a merge with an optional destination tag",
        false,
        "book_id tag_id",
        "destination_id after_id"
    ),
    op!(
        "tags.rename",
        "Rename a tag throughout the Book",
        true,
        "book_id tag_id expected_revision name",
        ""
    ),
    op!(
        "tags.merge",
        "Merge a reviewed source tag into a destination tag",
        true,
        "book_id tag_id destination_id expected_revision review_token",
        ""
    ),
    op!(
        "rules.list",
        "List classification rules including disabled rules",
        false,
        "book_id",
        "after_id"
    ),
    op!(
        "rules.inspect",
        "Inspect a classification rule",
        false,
        "book_id rule_id",
        ""
    ),
    op!(
        "rules.define",
        "Create a conditional category or tag assignment",
        true,
        "book_id",
        "prefix merchant account_id currency match_mode category tags priority enabled"
    ),
    op!(
        "rules.replace",
        "Replace a rule definition using its current revision",
        true,
        "book_id rule_id expected_revision",
        "prefix merchant account_id currency match_mode category tags priority enabled"
    ),
    op!(
        "rules.enable",
        "Enable or disable an existing rule",
        true,
        "book_id rule_id expected_revision enabled",
        ""
    ),
    op!(
        "rules.delete",
        "Delete a rule and retain its audit history",
        true,
        "book_id rule_id expected_revision",
        ""
    ),
    op!(
        "organization.preview",
        "Preview per-entry metadata, rule classification, explicit statement match or source link changes",
        false,
        "book_id changes",
        ""
    ),
    op!(
        "organization.apply",
        "Apply reviewed changes with one outcome per entry",
        true,
        "book_id changes",
        ""
    ),
    op!(
        "statements.stage",
        "Stage statement rows with an optional explicit merchant for classification",
        true,
        "book_id account_id merchant_rows source_label",
        ""
    ),
    op!(
        "entries.edit_metadata",
        "Edit a memo or add/remove tags and change a category on one line. Specify line_id for split entries",
        true,
        "book_id entry_id expected_revision",
        "line_id category add_tags remove_tags memo"
    ),
    op!(
        "entries.preview_correction",
        "Preview a complete replacement revision, account deltas, statement matches and affected reconciliations",
        false,
        "book_id entry_id expected_revision kind date account_id amount_minor",
        "counter_account_id counter_amount_minor category memo book_amount_minor splits tags"
    ),
    op!(
        "entries.apply_correction",
        "Apply the reviewed replacement revision and release only statement rows that cease to agree",
        true,
        "book_id entry_id expected_revision kind date account_id amount_minor review_token",
        "counter_account_id counter_amount_minor category memo book_amount_minor splits tags"
    ),
    op!(
        "statements.preview_match",
        "Review removal or replacement of one row match. Omit destination_id for removal",
        false,
        "book_id row_id entry_id",
        "destination_id"
    ),
    op!(
        "statements.change_match",
        "Apply a reviewed match removal or replacement for this statement row only",
        true,
        "book_id row_id entry_id review_token",
        "destination_id"
    ),
    op!(
        "reconciliations.review",
        "List recorded closing balances and subsequent edit events affecting them",
        false,
        "book_id",
        "account_id after_id"
    ),
    op!(
        "sources.list",
        "Find source labels in this Book, optionally by text",
        false,
        "book_id",
        "query after_id"
    ),
    op!(
        "sources.rename",
        "Correct a source label everywhere it is referenced",
        true,
        "book_id source_id expected_revision label",
        ""
    ),
    op!(
        "sources.link",
        "Link an existing entry to a named source",
        true,
        "book_id entry_id source_label",
        ""
    ),
    op!(
        "sources.entries",
        "List current entries attributed to a source, 100 per page",
        false,
        "book_id source_id",
        "after_id"
    ),
    op!(
        "reimbursements.allocate_payment",
        "Apply an already posted repayment to claims as of its payment date without recording a second deposit",
        true,
        "book_id loan_id payment_id date",
        "claim_ids"
    ),
    op!(
        "reports.spending",
        "Show gross spending, refunds, net and monthly running totals in the Book currency",
        false,
        "book_id period",
        "date from to category_id"
    ),
    op!(
        "reports.spending_detail",
        "Trace a spending summary to its current expense and refund journal lines (100 per page)",
        false,
        "book_id period",
        "date from to category_id after_id"
    ),
    op!(
        "entries.preview_split",
        "Preview fixed amounts then divide the remainder by weights or percentages. Input order breaks rounding ties",
        false,
        "book_id account_id amount_minor participants source",
        ""
    ),
    op!(
        "entries.record_split",
        "Post a purchase using the same rule as split preview and preserve the rule in the journal",
        true,
        "book_id account_id amount_minor participants source date",
        "book_amount_minor memo owned_items source_label"
    ),
    op!(
        "reimbursements.open",
        "List open purchases, balances by counterparty agreement, and unapplied credits",
        false,
        "book_id date",
        "loan_id"
    ),
    op!(
        "reimbursements.preview",
        "Preview a payment against selected claims in supplied order, or oldest first. Excess stays as credit",
        false,
        "book_id date loan_id account_id amount_minor",
        "claim_ids"
    ),
    op!(
        "reimbursements.settle",
        "Deposit reimbursement and settle selected claims, or oldest first, in one transaction",
        true,
        "book_id date loan_id account_id amount_minor source",
        "claim_ids"
    ),
    op!(
        "items.compare",
        "Compare ownership dates, net cost, cost per day and recorded use for selected items",
        false,
        "book_id date item_ids",
        ""
    ),
    op!(
        "reports.upcoming",
        "Inspect scheduled and settled occurrences and the projected balance of each paying account",
        false,
        "book_id from to",
        ""
    ),
    op!(
        "reports.portfolio",
        "Separate investment purchases and proceeds from FIFO gains and dated unrealized gains by currency and position",
        false,
        "book_id date",
        "brokerage_cash_account_ids"
    ),
    op!(
        "positions.transfer",
        "Transfer units of the same security between custody positions with original acquisition dates and FIFO basis",
        true,
        "book_id position_id destination_id date quantity source",
        ""
    ),
    op!(
        "items.include_in_wealth",
        "Choose whether to count a separately valued possession in net worth from a date",
        true,
        "book_id item_id date enabled source expected_revision",
        ""
    ),
    op!(
        "positions.split",
        "Apply a dated stock split to open lots while preserving their cost basis",
        true,
        "book_id position_id date numerator denominator source",
        ""
    ),
    op!(
        "reports.trial_balance",
        "Inspect book-currency debit and credit totals for every ledger account as of a financial date",
        false,
        "book_id date",
        ""
    ),
    op!(
        "reports.ledger",
        "Trace reported balances or categories to individually dated, attributed journal lines",
        false,
        "book_id from to",
        "category_id ledger_account_id tag after_id"
    ),
    op!(
        "categories.merge_preview",
        "Inspect the entries and budget dependencies affected by merging two categories",
        false,
        "book_id category_id destination_id",
        ""
    ),
    op!(
        "categories.merge",
        "Merge from an inspected preview while retaining journal history",
        true,
        "book_id category_id destination_id expected_revision destination_revision affected_entries",
        ""
    ),
    op!(
        "positions.create",
        "Open a security position with its own cost-basis account",
        true,
        "book_id name symbol currency source",
        ""
    ),
    op!(
        "positions.trade",
        "Record a buy or FIFO sale with gross proceeds and fees in account minor units",
        true,
        "book_id position_id account_id side quantity amount_minor date source",
        "fees_minor"
    ),
    op!(
        "positions.inspect",
        "Inspect an investment position, its FIFO lots and dated ledger references",
        false,
        "book_id position_id date",
        ""
    ),
    op!(
        "investments.value",
        "Record a dated whole-account statement valuation in its account currency",
        true,
        "book_id account_id date amount_minor source",
        "expected_revision"
    ),
    op!(
        "loans.register",
        "Track a loan or reimbursement in a dedicated balance-sheet account",
        true,
        "book_id account_id direction counterparty source",
        "date"
    ),
    op!(
        "loans.inspect",
        "Inspect a loan balance and its source entries through the given date",
        false,
        "book_id loan_id date",
        ""
    ),
    op!(
        "budgets.target",
        "Create a category or group spending target",
        true,
        "book_id cadence amount_minor from",
        "category_id group_id to"
    ),
    op!(
        "budgets.revise",
        "Revise a target with an effective date",
        true,
        "book_id target_id expected_revision amount_minor",
        "date"
    ),
    op!(
        "budgets.funding",
        "Select an account for budget funds",
        true,
        "book_id account_id enabled",
        ""
    ),
    op!(
        "budgets.envelope",
        "Open an envelope for one category or group",
        true,
        "book_id",
        "category_id group_id date"
    ),
    op!(
        "budgets.allocate",
        "Assign, release or move funds between envelopes",
        true,
        "book_id amount_minor",
        "from_envelope_id to_envelope_id"
    ),
    op!(
        "budgets.inspect",
        "Inspect budget funds, envelopes and target progress as of a date",
        false,
        "book_id date",
        ""
    ),
    op!(
        "categories.list",
        "List Book categories with group names and bilingual labels",
        false,
        "book_id",
        "after_id"
    ),
    op!(
        "categories.create",
        "Create a user-requested financial category",
        true,
        "book_id flow group_name name",
        "group_zh name_zh"
    ),
    op!(
        "categories.rename",
        "Rename a category and retain its labels as aliases",
        true,
        "book_id category_id expected_revision name",
        "name_zh"
    ),
    op!(
        "categories.archive",
        "Archive a category for new transactions while retaining history",
        true,
        "book_id category_id expected_revision",
        ""
    ),
    op!(
        "items.acquire",
        "Record an owned purchase, gift or existing possession",
        true,
        "book_id name acquisition_kind date source",
        "warranty_until entry_id line_id amount_minor"
    ),
    op!(
        "items.event",
        "Record item upkeep, use, warranty, sale or disposal",
        true,
        "book_id item_id expected_revision event_kind date source",
        "uses entry_id line_id amount_minor"
    ),
    op!(
        "items.value",
        "Record a dated estimate of item value",
        true,
        "book_id item_id expected_revision date source currency amount_minor",
        ""
    ),
    op!(
        "items.inspect",
        "Read an item's events, allocations, cost per day and cost per use",
        false,
        "book_id item_id date",
        ""
    ),
    op!(
        "books.open_default",
        "Open the default Book. Supply selected_id when several Books exist, or currency and timezone on first use.",
        true,
        "",
        "selected_id currency timezone"
    ),
    op!(
        "entries.journal",
        "Inspect dated revisions, balanced lines, and their currency conversion basis",
        false,
        "book_id entry_id",
        ""
    ),
    op!("guide.get", "Read the Finance service guide", false, "", ""),
    op!(
        "books.list",
        "List your financial Books",
        false,
        "",
        "after_id"
    ),
    op!(
        "books.create",
        "Create an empty private Book",
        true,
        "name currency timezone",
        ""
    ),
    op!(
        "accounts.create",
        "Create an account within a Book",
        true,
        "book_id name account_kind currency",
        ""
    ),
    op!(
        "accounts.list",
        "List accounts and currencies",
        false,
        "book_id",
        "after_id"
    ),
    op!(
        "entries.record",
        "Record a dated income, expense, opening balance, refund, repayment or transfer",
        true,
        "book_id kind date account_id amount_minor",
        "counter_account_id counter_amount_minor category memo book_amount_minor splits tags owned_items"
    ),
    op!(
        "entries.record_sourced",
        "Record a transaction with a reusable source label",
        true,
        "book_id kind date account_id amount_minor source_label",
        "counter_account_id counter_amount_minor category memo book_amount_minor splits tags owned_items"
    ),
    op!(
        "entries.correct",
        "Append a corrected entry revision",
        true,
        "book_id entry_id expected_revision kind date account_id amount_minor",
        "counter_account_id counter_amount_minor category memo book_amount_minor splits tags"
    ),
    op!(
        "entries.list",
        "List current entries in a Book",
        false,
        "book_id",
        "after_id account_id category kind from to"
    ),
    op!(
        "entries.history",
        "Inspect the revisions of a financial entry",
        false,
        "book_id entry_id",
        ""
    ),
    op!(
        "reports.balances",
        "Show account balances through a financial date in each original currency",
        false,
        "book_id date",
        ""
    ),
    op!(
        "obligations.create",
        "Schedule a bill, subscription or installment",
        true,
        "book_id name account_id amount_minor date frequency occurrences",
        "category_id"
    ),
    op!(
        "obligations.settle",
        "Link an expense to one unpaid occurrence",
        true,
        "book_id obligation_id entry_id date",
        ""
    ),
    op!(
        "obligations.list",
        "Read dated financial commitments and settlements",
        false,
        "book_id from to",
        ""
    ),
    op!(
        "plans.create",
        "Create a category budget or account savings goal",
        true,
        "book_id plan_kind name currency amount_minor from to",
        "account_id category"
    ),
    op!(
        "plans.progress",
        "Compare actual spending or savings with targets",
        false,
        "book_id date",
        ""
    ),
    op!(
        "items.register",
        "Link a possession and warranty to a purchase",
        true,
        "book_id name entry_id",
        "warranty_until"
    ),
    op!(
        "items.dispose",
        "Record disposal and an optional refund",
        true,
        "book_id item_id expected_revision date",
        "entry_id"
    ),
    op!(
        "items.list",
        "List possessions and purchase references",
        false,
        "book_id",
        ""
    ),
    op!(
        "rates.record",
        "Record an observed minor-unit exchange rate into Book currency",
        true,
        "book_id currency date rate",
        "valuation_source"
    ),
    op!(
        "reports.wealth",
        "Value balances at a historical date with rate provenance",
        false,
        "book_id date",
        ""
    ),
    op!(
        "reports.cashflow",
        "Aggregate spending, refunds and income by currency and category",
        false,
        "book_id from to",
        ""
    ),
    op!(
        "reports.forecast",
        "Project balances from posted activity and unsettled commitments",
        false,
        "book_id from to",
        ""
    ),
    op!(
        "rules.create",
        "Assign a category by statement description prefix",
        true,
        "book_id prefix category",
        ""
    ),
    op!(
        "statements.preview",
        "Stage statement rows and inspect duplicate or manual matches",
        true,
        "book_id account_id rows source_label",
        ""
    ),
    op!(
        "statements.commit_batch",
        "Commit 1–50 reviewed statement rows in order and return the result for each row",
        true,
        "book_id reviewed_rows",
        ""
    ),
    op!(
        "statements.commit",
        "Confirm a reviewed row or match it to an existing entry",
        true,
        "book_id row_id",
        "entry_id category create_distinct book_amount_minor valuation_source review_token original_currency original_amount_minor original_source"
    ),
    op!(
        "reconciliations.record",
        "Record the difference between statement and ledger closing balances",
        true,
        "book_id account_id date amount_minor",
        ""
    ),
];
fn field(key: &str) -> Value {
    match key {
        "expected_version" | "format_revision" => json!({"type":"integer","minimum":0}),
        "resolution" => {
            json!({"type":"string","enum":["match","confirm_candidate","post","exclude","defer","journal","recognize","settle"]})
        }
        "source_kind" => json!({"type":"string","enum":["statement","merchant_activity"]}),
        "format" => json!({"type":"string","enum":["json","csv"]}),
        "instruction" => field("instructions")["items"].clone(),
        "allocations" => {
            json!({"type":"array","minItems":1,"maxItems":100,"items":{"type":"object","additionalProperties":false,"required":["row_id","entry_id","amount_minor","expected_revision"],"properties":{"row_id":field("row_id"),"entry_id":field("entry_id"),"amount_minor":field("amount_minor"),"expected_revision":field("expected_revision")}}})
        }
        "instructions" => {
            let mut props = serde_json::Map::new();
            for key in "kind date account_id amount_minor counter_account_id counter_amount_minor category memo book_amount_minor valuation_source splits tags source_label source_ref row_id expected_revision review_token create_distinct purchase_id reason".split_whitespace(){
                props.insert(key.to_owned(),field(key));
            }
            json!({"type":"array","minItems":1,"maxItems":50,"items":{"type":"object","additionalProperties":false,"properties":props,"required":["kind","date","account_id","amount_minor","source_label","source_ref"]}})
        }
        "opening_minor" | "closing_minor" | "amount_minor" | "counter_amount_minor" => {
            json!({"type":"integer","minimum":-9007199254740991_i64,"maximum":9007199254740991_i64})
        }
        "expected_rows" => json!({"type":"integer","minimum":0,"maximum":9007199254740991_i64}),
        "purchase_amount_minor" | "original_amount_minor" => {
            json!({"type":"integer","minimum":1,"maximum":9007199254740991_i64})
        }
        "original_currency" => field("currency"),
        "before_sequence" => json!({"type":"integer","minimum":1,"maximum":9007199254740991_i64}),
        "include_archived" => json!({"type":"boolean"}),
        "account_action" => json!({"enum":["archive","restore","rename","delete"],"type":"string"}),
        "group_action" => {
            json!({"enum":["archive","restore","rename","delete","merge"],"type":"string"})
        }
        "match_mode" => json!({"type":"string","enum":["exact","prefix"]}),
        "priority" => json!({"type":"integer","minimum":-10000,"maximum":10000}),
        "merchant_rows" => {
            let mut rows = field("rows");
            rows["items"]["properties"]["merchant"] = field("merchant");
            rows
        }
        "changes" => {
            json!({"type":"array","minItems":1,"maxItems":50,"items":{"type":"object","additionalProperties":false,
            "required":["entry_id","expected_revision","change_kind"],"properties":{
                "entry_id":field("entry_id"),"expected_revision":field("expected_revision"),"change_kind":{"type":"string","enum":["metadata","link","match","classify"]},
                "include_reviewed":{"type":"boolean"},"row_id":field("row_id"),"source_label":field("source_label"),"memo":field("memo"),"review_token":field("review_token"),
                "line_edits":{"type":"array","minItems":1,"maxItems":100,"items":{"type":"object","additionalProperties":false,
                "properties":{"line_id":field("line_id"),"category":field("category"),"add_tags":field("add_tags"),"remove_tags":field("remove_tags")}}}
            }}})
        }
        "relation" => json!({"enum":["refund","transfer_fee","principal_settlement"]}),
        "side" => json!({"type":"string","enum":["buy","sell"]}),
        "quantity" => {
            json!({"type":"string","pattern":"^[0-9]{1,18}([.][0-9]{1,12})?$","maxLength":31})
        }
        "fees_minor" => json!({"type":"integer","minimum":0,"maximum":9007199254740991_i64}),
        "numerator" | "denominator" => json!({"type":"integer","minimum":1,"maximum":1000000}),
        "unlink" | "enabled" | "create_distinct" => json!({"type":"boolean"}),
        "direction" => json!({"type":"string","enum":["borrowed","lent","reimbursable"]}),
        "cadence" => json!({"type":"string","enum":["once","month","year"]}),
        "flow" => json!({"type":"string","enum":["income","expense"]}),
        "acquisition_kind" => json!({"type":"string","enum":["purchase","gift","existing"]}),
        "event_kind" => {
            json!({"type":"string","enum":["repair","upkeep","refund","sale","usage","loan","return","disposal","gift","warranty"]})
        }
        "uses" => json!({"type":"integer","minimum":1,"maximum":1000000}),
        "book_amount_minor" => json!({"type":"integer","minimum":0,"maximum":9007199254740991_i64}),
        "affected_entries" => json!({"type":"integer","minimum":0,"maximum":9007199254740991_i64}),
        "expected_revision" | "destination_revision" => {
            json!({"type":"integer","minimum":1,"maximum":9007199254740991_i64})
        }
        "kind" => {
            json!({"type":"string","enum":["opening","income","expense","transfer","repayment","refund"]})
        }
        "account_kind" => {
            json!({"type":"string","enum":["cash","bank","credit","asset","liability"]})
        }
        "from" | "to" | "warranty_until" | "date" => {
            json!({"type":"string","format":"date","maxLength":10})
        }
        "currency" => json!({"type":"string","pattern":"^[A-Z]{3}$","maxLength":3}),
        key if key.ends_with("_id") => json!({"type":"string","format":"uuid","maxLength":36}),
        "tags" | "add_tags" | "remove_tags" => {
            json!({"type":"array","maxItems":16,"items":{"type":"string","minLength":1,"maxLength":64}})
        }
        "owned_items" => {
            json!({"type":"array","minItems":1,"maxItems":32,"items":{"type":"object","properties":{
            "name":field("name"),"source":field("source"),"line_key":field("source_ref"),"amount_minor":{"type":"integer","minimum":1,"maximum":9007199254740991_i64},
            "warranty_until":field("date")},"required":["name","source","amount_minor"],"additionalProperties":false}})
        }
        "period" => json!({"type":"string","enum":["month_to_date","year_to_date","custom"]}),
        "item_ids" | "claim_ids" | "brokerage_cash_account_ids" => {
            json!({"type":"array","minItems":1,"maxItems":100,"items":field("entry_id")})
        }
        "participants" => {
            json!({"type":"array","minItems":2,"maxItems":100,"items":{"type":"object","properties":{
            "line_key":field("source_ref"),"category":field("category"),"account_id":field("account_id"),
            "fixed_minor":{"type":"integer","minimum":0,"maximum":9007199254740991_i64},"weight":{"type":"integer","minimum":1,"maximum":1000000},
            "percent_bps":{"type":"integer","minimum":1,"maximum":10000}},"required":["line_key"],"additionalProperties":false}})
        }
        "splits" => json!({"type":"array","minItems":2,"maxItems":100,"items":{
            "type":"object","properties":{"line_key":field("source_ref"),"amount_minor":{"type":"integer","minimum":1,"maximum":9007199254740991_i64},
            "account_id":field("account_id"),"category":field("category"),"source":field("memo"),"tags":field("tags")},
            "required":["line_key","amount_minor","source"],"additionalProperties":false}}),
        "reviewed_rows" => json!({
            "type":"array","minItems":1,"maxItems":50,
            "items":{"type":"object","properties":{
                "row_id":field("row_id"),"entry_id":field("entry_id"),
                "category":field("category"),"create_distinct":field("create_distinct"),
                "book_amount_minor":field("book_amount_minor"),"valuation_source":field("valuation_source"),"review_token":field("review_token"),
                "original_currency":field("currency"),"original_amount_minor":field("original_amount_minor"),"original_source":field("original_source")
            },"required":["row_id"],"additionalProperties":false}
        }),
        "rows" => {
            json!({"type":"array","minItems":1,"maxItems":100,"items":{"type":"object","properties":{"source_ref":field("source_ref"),"date":field("date"),"amount_minor":field("amount_minor"),"memo":field("memo")},"required":["source_ref","date","amount_minor","memo"],"additionalProperties":false}})
        }
        "rate" => {
            json!({"type":"string","pattern":"^[0-9]{1,18}([.][0-9]{1,18})?$","maxLength":37})
        }
        "plan_kind" => json!({"type":"string","enum":["budget","goal"]}),
        "frequency" => json!({"type":"string","enum":["once","monthly","yearly"]}),
        "occurrences" => json!({"type":"integer","minimum":1,"maximum":600}),
        "memo" => json!({"type":"string","maxLength":1024}),
        _ => json!({"type":"string","minLength":1,"maxLength":160}),
    }
}
pub fn validator(
    op: &Operation,
) -> Result<jsonschema::Validator, jsonschema::ValidationError<'static>> {
    jsonschema::options()
        .should_validate_formats(true)
        .build(&schema(op))
}

pub fn schema(op: &Operation) -> Value {
    let properties = op
        .required
        .split_whitespace()
        .chain(op.optional.split_whitespace())
        .map(|key| (key.to_owned(), field(key)))
        .collect::<serde_json::Map<_, _>>();
    json!({"type":"object","properties":properties,"required":op.required.split_whitespace().collect::<Vec<_>>(),"additionalProperties":false})
}
fn digest(schema: &Value) -> String {
    format!("sha256:{:x}", Sha256::digest(schema.to_string().as_bytes()))
}
fn batch_commit_output() -> Value {
    let nullable_id = json!({"type":["string","null"],"format":"uuid"});
    json!({
        "type":"object","additionalProperties":false,"required":["receipt_ref","outcomes"],
        "properties":{
            "receipt_ref":field("row_id"),
            "outcomes":{"type":"array","minItems":1,"maxItems":50,"items":{
                "type":"object","additionalProperties":false,
                "required":["row_id","entry_id","source_id","source_ref","status"],
                "properties":{
                    "row_id":field("row_id"),"entry_id":nullable_id,"source_id":nullable_id,
                    "source_ref":{"type":["string","null"]},
                    "status":{"enum":["posted","matched","already_applied","error"]},
                    "detail":{"type":"object"},"error":{"enum":["row_not_found","duplicate_row_id","conflicting_choices",
                        "review_match_or_distinct","different_existing_match","reference_not_found",
                        "invalid_match","invalid_category","posting_rejected","valuation_required","valuation_source_required","valuation_conflict","stale_review","excluded_row","classification_conflict","original_evidence_required","already_applied_conflict"]}
                }
            }}
        }
    })
}
pub fn manifest() -> Value {
    let default_output = json!({"type":"object","maxProperties":20,"additionalProperties":true});
    let checkpoint_output = json!({"type":"object","maxProperties":22,"additionalProperties":true});
    let batch_output = batch_commit_output();
    let operations:Vec<_>=OPS.iter().map(|op|{
        let id=format!("finance.{}",op.name);
        let input=schema(op);
        let output=if op.name=="statements.commit_batch" {&batch_output} else if op.name=="statements.checkpoint" {&checkpoint_output} else {&default_output};
        let version=if op.name=="statements.commit" {"3"} else if matches!(op.name,"statements.commit_batch" | "rates.record") {"2"} else if matches!(op.name, "entries.record" | "entries.record_split" | "statements.commit" | "statements.preview" | "entries.correct" | "obligations.create") {"2"} else {"1"};
        json!({"id":id,"version":version,"mcp_name":id.replace('.',"_"),"description":op.description,"visibility":["api","mcp"],"effect":if op.write {"write"} else {"read"},"input_schema":input,"input_digest":digest(&input),"output_schema":output,"output_digest":digest(output),"max_input_bytes":65536,"max_output_bytes":1048576,"approval_policy_ref":if op.write {"finance-write-v1"}else{"finance-read-v1"},"safety":{"idempotent":true,"open_world":false,"destructive":matches!(op.name,"accounts.manage"|"groups.manage"|"tags.merge"|"rules.delete")}})
    }).collect();
    json!({"contract_version":"1","service_id":"finance","version":"1","service":{"title":"Zillion Finance","description":"Personal financial Books, accounts and records","guide":{"operation_id":"finance.guide.get","operation_version":"1"}},"operations":operations})
}
