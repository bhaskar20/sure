# FR-005: Ask about statement lines the rules cannot place

| Field | Value |
| --- | --- |
| Status | In review |
| Priority | P2 |
| Owner | — |
| Branch | claude/pdf-processing-progress-813300 |
| PR | [bhaskar20/sure#15](https://github.com/bhaskar20/sure/pull/15) |
| Depends on | FR-004 |

## Problem

The counterparty rules (FR-004) import "TRF TOP-UP TO PAYLAH!" as a transfer of the family's own
money, because a wallet top-up is usually that. Sometimes it is spending, and nothing tells the
reviewer which of the many transfer lines deserve a second look.

## Requirements

- After rows are generated, lines read as own money on generic evidence alone, and lines left
  unknown, are put to the model once, in batches, with how the rules read them.
- For each, the model answers `own_money`, `external` or `unsure`, with a short question for the
  reviewer when it is unsure or disagrees with the rules.
- The question is kept on the row and shown in the Counterparty cell's tooltip; the import page
  counts the lines with one. It disappears once the reviewer sets the line.
- The answer never changes how a line imports; a failed or unavailable model leaves the rules'
  result untouched.

## Out of scope

- Applying the model's verdict without the reviewer.
- Lines the rules classified as external.

## Acceptance criteria

- [x] Ambiguous lines carry the model's question after processing.
- [x] A reviewer's own choice clears the question and the count.
- [x] A model failure does not fail the import.

## Touches

`Ai::Generations::ReviewStatementLines`, `PdfImport::AmbiguityReview`, `ProcessPdfJob`,
`Import::Row#counterparty_question`, the import summary and Counterparty tooltip.

## Decisions

- 2026-12-07: Rides the extraction lane, not categorization, so it needs no extra route.
- 2026-12-07: Stored as a reason in `counterparty_reasons`; no migration.

## Open questions

- Should an `external` verdict against an own-money line be one tap to apply?
