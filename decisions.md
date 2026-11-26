# Design Decisions

One line per decision: what was decided, why, and the alternative rejected.

| # | Decision | Why | Rejected alternative |
|---|---|---|---|
| 1 | The copilot targets one-off diagnostic questions, not recurring KPIs | Recurring KPIs belong in dashboards; the long tail of one-off questions is what queues behind the data team, worst at peak | Replacing dashboards |
| 2 | Synthetic data with planted scenarios (known answers) | Known ground truth to check both the AI and my own answer key | Random realistic data (correct answers unknowable) |
| 3 | Answer key written before any AI run | A fixed bar that doesn't move with the AI; no anchoring on its answers. Every later change is logged. | Eyeballing the AI's output for whether it "looks right" |
| 4 | The judge checks only the Check columns, by value, ignoring names and row order | Correct answers use different column names and extra supporting columns | Matching every column (fails correct answers). Known gap: right numbers with swapped meaning can pass; LLM judge planned |
| 5 | Two model calls (write SQL / explain result) with my code in between | Numbers always come from the database, never the model; my code controls and checks what runs; call 2 is cheaper; each stage is testable | One call without tools (guessed numbers); a tool-use agent (later) |
| 6 | The judge compares results, not SQL text | Many different SQL queries are equally correct; the user only sees the result; plain Python, no tokens | Comparing SQL text (fails correct answers) |
| 7 | Worked SQL examples use different questions from the test set | Avoids test contamination: the score measures understanding, not memory | Using the test questions' SQL as examples (inflated 100%) |
| 8 | JSON reply with a "can't answer" path and visible assumptions | Without it the copilot invents confident substitutes when data is missing ("no trucks overweight" with no weight data); assumptions let users spot a wrong reading | SQL-only replies (v1) |
| 9 | Guardrails enforced in code: read-only connection, SELECT-only check, 30 s timeout, 10k-row limit, one retry | The prompt asks, the code enforces; a frozen eval run showed the need for timeouts | Relying on prompt instructions |
| 10 | Indexes + ANALYZE on join and filter columns | The slowest question went from 44 s (timeout + retry) to 9 s; speed was a data problem | A bigger or faster model |
| 11 | Business logic in tested views (semantic layer), not rebuilt by the AI | Fewer places to go wrong on new questions; consistent answers; same definitions as dashboards. No accuracy or cost gain: the win is risk and consistency. | Definitions only in the prompt (re-derived every time) |