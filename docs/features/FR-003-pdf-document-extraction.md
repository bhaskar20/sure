# FR-003: Extract any supported data from an uploaded PDF or CSV

| Field | Value |
| --- | --- |
| Status | In review |
| Priority | P1 |
| Owner | claude-fr-003 |
| Branch | `feature/FR-003-pdf-document-extraction` |
| PR | [#19](https://github.com/bhaskar20/sure/pull/19) (phase 1), [#21](https://github.com/bhaskar20/sure/pull/21) (phase 2), [#22](https://github.com/bhaskar20/sure/pull/22) (phase 3), [#23](https://github.com/bhaskar20/sure/pull/23) (phase 4), [#24](https://github.com/bhaskar20/sure/pull/24) (phase 5), [#26](https://github.com/bhaskar20/sure/pull/26) (phase 5b), [#28](https://github.com/bhaskar20/sure/pull/28) (phase 6), [#29](https://github.com/bhaskar20/sure/pull/29) (review fixes), [#30](https://github.com/bhaskar20/sure/pull/30) (open choices) |
| Depends on | — |

## Problem

People get most of their financial records as PDFs: bank and card statements,
brokerage and pension statements, loan and mortgage statements, payslips,
utility and subscription bills, receipts, insurance and tax documents. Sure
can already turn a bank or credit card statement into transactions, but any
other PDF is only classified and summarized. The user then has to read it and
type the balances, holdings, trades or bills into Sure by hand.

## Requirements

- One upload flow takes any PDF. Sure works out what the document is and
  which core data it contains, without the user choosing a type first.
- Sure extracts every kind of core data it supports from the document:

  | Document examples | Data extracted |
  | --- | --- |
  | Bank and credit card statements | Transactions, opening/closing balance, statement period |
  | Brokerage, pension and retirement statements | Holdings (security, quantity, price, value), trades, cash balance |
  | Loan, mortgage and property statements | Balance or valuation, interest rate, payment amounts |
  | Payslips | Income transaction, with gross, deductions and net where available |
  | Utility, phone and subscription bills | A bill or recurring transaction (payee, amount, due date, frequency) |
  | Receipts and invoices | A transaction, or a match to an existing one, with the PDF attached |
  | Any document naming an account | The account it belongs to, or a proposal to create one |

- Extracted records are **categorized**: transactions get categories,
  merchants and tags using the family's existing categories and rules, and
  securities are matched to known securities.
- Extracted records are **matched to what already exists**: the right
  account (existing account matching), and transactions or balances already in
  Sure are recognized so they are not imported twice (existing reconciliation).
- The user **reviews before anything is saved**. The review shows each
  extracted record grouped by type, its confidence, and the page it came from,
  and lets the user edit, exclude or re-assign records, then publish.
- Publishing writes through the existing import machinery and models, so
  balances, syncs and holdings update as they would for any other import, and
  the import can be reverted.
- A document with several kinds of data (for example an investment statement
  with holdings, trades and a cash balance) produces all of them from one
  upload.
- Documents with no extractable core data (a contract, a letter) are still
  stored and summarized for the assistant, as today, and the user is told
  nothing was extracted.
- Text PDFs and scanned PDFs (images only) both work.
- It works with every configured LLM provider, including the local model in
  Sure Desktop, falling back to text extraction where a model cannot read
  PDFs or images directly.
- **CSV files use the same flow.** CSV exports have no standard layout:
  headers may be missing, cryptic or in another language, there may be
  preamble or summary lines, amounts may be split into debit/credit columns,
  and dates and numbers use local formats. Sure handles a CSV in two steps:
  1. **Understand the columns.** From the headers and a sample of rows, work
     out what the file holds (transactions, trades, holdings, balances) and
     map each column to a field, with the date format, number format, sign
     convention and rows to skip. The user can correct the mapping.
  2. **Fill the rows.** Apply the mapping to every row deterministically.
     Rows the mapping cannot parse are sent to the model in small batches to
     fill in, and are flagged for review.
- Failures and partial extractions are logged with `DebugLogEntry.capture`,
  with the document type and provider, so support can see what went wrong.

## Out of scope

- File types other than PDF and CSV (images, XLSX, email); a later feature can
  reuse the pipeline.
- Automatic publishing without review.
- Fetching documents automatically from email or bank portals.
- Filing tax returns or any legal interpretation of documents.

## What exists today

- `PdfImport` (`app/models/pdf_import.rb`) with `ProcessPdfJob`
  (`app/jobs/process_pdf_job.rb`): uploads a PDF, asks the LLM to classify and
  summarize it (`Ai::Generations::ReadPdf`), adds it to the vector store,
  and, for `bank_statement` and `credit_card_statement` only, extracts
  transactions (`Ai::Generations::ExtractBankStatement`) into import rows for
  review.
- Document types today: `bank_statement`, `credit_card_statement`,
  `investment_statement`, `financial_document`, `contract`, `other`
  (`Import::DOCUMENT_TYPES`).
- `AccountStatement` with account matching, metadata detection and coverage;
  duplicate-upload detection; reconciliation of already-recorded entries.
- Text extraction (`DocumentFile::TextLayer`, `pdf-reader`), and vision
  processing by converting pages to images when the model supports it.
- Existing importers for trades (`TradeImport`), accounts and valuations that
  the new extractors can feed.

## Recommended approach

Extend `PdfImport` rather than build a second pipeline:

1. **Classify** into a richer set of document types (add payslip, bill,
   receipt, loan statement, retirement statement, …), and return which data
   kinds the document contains.
2. **Extract per data kind** with one extractor each (transactions exist;
   add holdings, trades, balances/valuations, bills, account details), each
   with a strict JSON schema, so a document runs every extractor it needs.
3. **Normalize and categorize** extracted records with existing auto
   categorization, merchant detection, rules and security resolution.
4. **Match and reconcile** with existing account matching and reconciliation,
   extended to holdings, trades and balances.
5. **Review** in one screen with a section per data kind, then publish each
   kind through its existing import or model path inside one revertable
   import.

## Acceptance criteria

- [ ] Uploading a bank or credit card statement still produces transactions
      as today (no regression).
- [ ] An investment statement produces holdings, trades and cash balance for
      review, and publishing updates the account's holdings and balance.
- [ ] A loan or property statement produces a balance or valuation on the
      matched account.
- [ ] A payslip produces an income transaction; a bill produces a bill or
      recurring transaction; a receipt matches or creates a transaction with
      the PDF attached.
- [ ] Extracted transactions are categorized using the family's categories
      and rules.
- [ ] Records already in Sure are recognized and not imported twice.
- [ ] Nothing is saved until the user publishes, and a published import can
      be reverted.
- [ ] A scanned (image-only) PDF is extracted.
- [ ] Extraction works with the OpenAI-compatible and Anthropic providers and
      with Sure Desktop's local model, with a clear message when the
      configured model cannot handle the document.
- [ ] Each extractor has Minitest coverage with fixture PDFs and recorded
      (VCR) or stubbed LLM responses; lint, Biome and Brakeman pass.

## Touches

Expected areas; refine before building.

- `app/models/pdf_import.rb`, `app/models/import.rb` (`DOCUMENT_TYPES`),
  `app/jobs/process_pdf_job.rb`.
- `app/models/provider/openai/pdf_processor.rb`,
  `app/models/provider/openai/bank_statement_extractor.rb`, and new extractors
  beside it; the Anthropic provider's equivalents.
- `app/models/account_statement/` (matching, metadata), `app/models/pdf/`.
- CSV: `app/models/import.rb` (`*_col_label`, `rows_to_skip`,
  `amount_type_strategy`, `generate_rows_from_csv`), `app/models/import/`,
  and a new `Ai::Generations::*` for column inference.
- Import review views and controllers under `app/views/imports/` and
  `app/controllers/import/`.
- Test fixtures: sample PDFs for each document type, with no real personal
  data.

## Decisions

- 2026-12-13 (owner): CSV files are in scope. The model first infers what
  the columns mean (no assumption that they are standard or documented); the
  rows are then filled from that mapping, with the model handling only rows
  the mapping cannot parse.
- 2026-12-13 (owner): PDFs come first; CSV moves after the PDF phases.
- Document types added: `retirement_statement`, `loan_statement`, `payslip`,
  `bill`, `receipt`. Tax forms and property valuations stay
  `financial_document`; the data kinds say what they hold.
- Data kinds (`Import::DOCUMENT_DATA_KINDS`): transactions, holdings, trades,
  balances, valuations, income, bills. `ReadPdf` answers one true/false flag
  per kind rather than a list, because `Ai::Schema` reads a schema's only
  array property as a batched answer. They are stored in
  `imports.document_data_kinds`.
- 2026-12-13 (owner): an investment statement's holdings come into Sure as
  **position adjustments**. Sure derives holdings from trades, so for each
  position whose quantity in Sure on the statement date differs from the
  statement's (after the statement's own new trades), the review lists a Buy
  or Sell of the difference at the statement price, dated the statement date.
  The statement's total value becomes the account's balance on that date
  through a reconciliation valuation, unless the account already has a
  valuation that day.
- 2026-12-13 (owner): an unknown account is picked or created in the review
  with the existing PDF import account picker (investment and retirement
  statements suggest Investment accounts); nothing is created automatically.
- Positions without a printed ticker (ISIN or name only) get no adjustment
  yet: securities are resolved by ticker, as in `TradeImport`.
- Trades already in the account (same date, ticker and quantity; for cash
  activity, same date and amount) are left out of the review.
- Phase 3 adds a `property_valuation` document type (appraisals, tax
  assessments, home value estimates), suggested for Property accounts; loan
  statements suggest Loan accounts.
- A loan statement's balance owed, or a property document's value, becomes
  one editable row dated the statement date, and publishing records it as a
  reconciliation valuation belonging to the import. A day the account already
  has a valuation for gives no row, so an existing value is never replaced by
  an import that can't restore it.
- A loan statement's interest rate, rate type, loan type and original amount
  fill the loan's own fields only where they are blank and not locked.
- Phase 4: a payslip's net pay becomes one income transaction (gross pay and
  deductions in its notes), and a receipt's total one purchase, through the
  statement path, so they are matched, categorized and reviewed as statement
  rows are. Payslips suggest Depository accounts.
- Receipts and payslips: the PDF is attached to the transaction they create,
  or, when the account already has that payment, to the existing transaction
  once the user confirms the match on the import page.
- Receipt line items: the total only, with the PDF attached (no split).
- Bills become declared bills (`RecurringTransaction::DeclaredBill`, the same
  objects the assistant's `create_bill` makes), not plain recurring
  transactions. An account is optional. Their ids are kept on the import, so
  reverting removes them and the import counts as committed.
- Phase 5 (CSV): on upload, when no Sure export preset applies and no past
  template fits the file, `InferCsvColumnsJob` asks `Ai::Generations::InferCsvColumns`
  about the file's first 25 lines: the header line, the header for each
  field, the date and number formats, and how amounts are signed (one signed
  column, or an amount with a type column naming money in).
  `Import::ColumnInference` keeps only headers the file has and formats the
  importer supports, for the user to confirm on the configuration step.
  Transaction and trade imports only; a trade's quantity sign keeps its
  default, since the model is asked about money in and out.
- Each upload gets a token, and an answer applies only while the import still
  waits for it: replacing the file or saving the configuration ends it. A
  replaced file whose columns don't fit the old mapping starts over.
- The configuration page polls only a status banner while the model reads,
  so the form keeps what the user is typing; the banner offers to show the
  suggested columns when they are filled.
- CSV inference runs on `extract_pdf`'s routes (the feature that reads
  imported files) rather than a new AI feature, so it needs no new setting.
  A CSV imports without AI, so unlike a PDF it needs the user's AI switch.
- Phase 5b: a file with separate money-out and money-in columns is read by the
  importer itself (`amount_type_strategy: "split_columns"`, with
  `amount_col_label` for money out and `inflow_col_label` for money in), not
  by the model as first planned. Column inference suggests it. The web form
  sets it; the public API doesn't take `inflow_col_label` yet.
- Rows the mapping can't read are sent to the model once the configuration is
  saved (`Import::RowFill`, `FillCsvRowsJob`, `Ai::Generations::FillCsvRows`):
  a transaction's date and amount, a trade's date and price, never a trade's
  quantity, whose sign decides buy or sell. An answer is used only when the
  row prints that value (`Import::PrintedDate` for dates), not from a column
  that holds numbers in most rows, such as a balance, and only in a cell that
  is still unread. With a type column, the answer's direction must agree with
  it. Filled cells
  are named in `import_rows.ai_filled` and marked on the clean step until the
  user edits them.
- At most 100 unread rows per file go to the model. More than that means the
  mapping is wrong, and the clean step says so instead.
- Phase 6: a row can be left out of an import and put back, in the rows editor
  PDF and CSV imports share (`import_rows.excluded`). `Import#rows` holds only
  the rows to import, `Import#all_rows` every row. The last row can't be left
  out. Rows generated again (another account, new column settings, a revert)
  are all offered again.
- Each PDF row shows the page it came from (`import_rows.source_page`). The
  investment reader gives it; for a statement, `PdfImport::SourcePages` finds
  the page that prints the amount, and gives none when it isn't certain.
- An investment statement's rows are grouped under trades and position
  adjustments. Every other document gives one kind of row.
- Confidence is per document, not per row: the reading's own checks are shown
  above the rows. Models' own scores for a row aren't collected.
- Scanned PDFs need no bundled OCR engine: every extractor already falls back
  to page images (a vision model), an OCR model, or a local OCR command
  (`PDF_OCR_COMMAND`; Sure Desktop bundles one). A document with a page nothing
  could read is now flagged as incomplete for every document type.
- Build on `PdfImport#document_currency_code` (statement currency read from
  the document), from the statement currency fix.
- 2026-12-26 (agent, at the owner's request to decide the open choices):
  - **Batch upload:** the document upload takes up to 10 PDFs at once
    (`Import::MAX_PDF_BATCH`). Each becomes its own import, read and reviewed on
    its own; a file that can't be added is named without stopping the rest.
  - **Long documents:** extraction is already chunked, so the limit is 200 pages
    (`PdfImport::MAX_PAGES`), refused before anything is sent to a model.
  - **ISIN-only positions:** `PdfImport::IsinTickers` fills a missing ticker from
    the statement's other rows, then the securities providers. A result must
    carry the ISIN, or be the only ticker found; otherwise it stays blank.
    A listing the statement prints elsewhere or the account has held wins. No
    ticker is taken when that is unclear, or while the account holds something
    the statement doesn't list, since that may be the same fund under another
    ticker.
  - **CSV reading** is its own AI feature, `read_csv`, with its own disclosure
    and usage, on the models chosen for `extract_pdf`.
  - **CSV sample:** sending the first 25 lines to a hosted provider is
    acceptable with the user's AI switch on. The feature's description and the
    page shown while it runs both say so.

## Proposed phases

Each phase is one PR.

1. **Richer PDF classification** (this PR): new document types, the data
   kinds each document holds, stored and shown after processing, with a note
   naming the kinds Sure does not import yet. Statement-to-transactions is
   unchanged.
2. **Investment and retirement statements** (PR 2): holdings, trades and the
   statement value. `Ai::Generations::ExtractInvestmentStatement` reads every
   page; `PdfImport::InvestmentRows` builds trade and adjustment rows; the
   PDF review and the rows editor show them; publishing writes trades and the
   valuation inside the import, so reverting removes them.
3. **Loan, mortgage and property statements** (PR 3): balances and
   valuations through `Ai::Generations::ExtractBalanceStatement`, with loan
   terms filling blank loan fields.
4. **Payslips, bills and receipts** (PR 4): one
   `Ai::Generations::ExtractPaymentDocument` for all three.
5. **CSV column understanding** (PR 5: columns; PR 6, phase 5b: separate
   debit and credit columns, and filling the rows the mapping can't read). A new `Ai::Generations::InferCsvColumns`
   reads headers plus a row sample and returns the data kind, a column→field
   map, date/number format, sign convention (single signed column, debit and
   credit columns, or a type column) and rows to skip, with confidence. It
   fills the existing CSV import configuration (`*_col_label`,
   `rows_to_skip`, `amount_type_strategy`, `date_format`, `col_sep`) so the
   mapping screen opens pre-filled for the user to confirm or correct. Rows
   the mapping cannot parse are filled by the model in batches and flagged.
6. **Review**: leave rows out, see each row's page and kind, and know when part
   of a scan couldn't be read.

## Open questions

None.

## Blockers

None. OCR and later-phase questions do not block phase 1.

## Progress

- 2026-11-11: Request recorded, with a survey of the existing PDF import.
- 2026-12-13: Claimed with the owner's approval; CSV added to scope; phased
  plan proposed. Owner chose PDFs first.
- 2026-12-13: Phase 1 built: richer classification and data kinds
  (`db/migrate/20261213120000_add_document_data_kinds_to_imports.rb`), PR #19.
- 2026-12-13: Phase 2 built on `feature/FR-003-phase-2-investment-statements`
  (stacked on phase 1): investment and retirement statements produce trades,
  position adjustments and the statement value for review and publish.
- 2026-12-14: Phase 2 merged with `main` after phase 1 was squash-merged.
  Phase 3 built on `feature/FR-003-phase-3-balance-statements` (stacked on
  phase 2): loan statements and property valuations produce a balance for
  review and publish.
- 2026-12-14: Phase 3 merged with `main` after phase 2 was squash-merged.
  Phase 4 built on `feature/FR-003-phase-4-payslips-bills-receipts`
  (stacked on phase 3): payslips, receipts and bills.
- 2026-12-14: Phase 4 merged with `main` after phase 3 was squash-merged.
  Phase 5 built on `feature/FR-003-phase-5-csv-columns` (stacked on phase
  4): CSV column inference in the existing CSV import
  (`db/migrate/20261214120000_add_column_inference_to_imports.rb`).
- 2026-12-26: Phase 5 merged with `main`. Phase 5b built on
  `feature/FR-003-phase-5b-csv-rows` (stacked on phase 5): two amount columns
  and row filling (`db/migrate/20261226120000_add_row_fill_to_imports.rb`).
- 2026-12-26: Phase 5b merged. Phase 6 built on
  `feature/FR-003-phase-6-review`
  (`db/migrate/20261226150000_add_excluded_and_source_page_to_import_rows.rb`).
- 2026-12-26: Phase 6 merged. Review fixes built on
  `fix/import-review-data-loss`; the open choices decided and built on
  `feature/FR-003-open-choices` (stacked on it, no migration).

## Handoff

Not started.
