# Count Antigravity tokens from conversation databases

Antigravity keeps one SQLite database per conversation (`<id>.db`) across its CLI (`~/.gemini/antigravity-cli/conversations`), desktop (`~/.gemini/antigravity/conversations`), ACP (`~/.gemini/antigravity-acp/conversations`) and T3 Code (`~/.t3/userdata/providers/antigravity/*/antigravity-acp/conversations`) folders. Each holds the usage of every model request. We read them all (whichever exist) for token history under the Antigravity Provider, pricing Google models from models.dev's `google` table and Claude models (`claude*`) from the `anthropic` table.

Antigravity keeps these databases open in WAL mode, so each read is of a clone of the database and its WAL. A conversation is rewritten in place as it grows. A read is skipped while the database's and WAL's size and mtime are unchanged, and it starts at the first request that hadn't finished last time.

## The format

It is undocumented protobuf in SQLite blobs. Field numbers come from decoding real databases.

- A `gen_metadata` row is one model request. Field 2 lists the steps it produced, field 1.19 names the model, and field 1.4 holds the usage. The request itself is also there (fields 1.1 and 1.2), up to tens of megabytes when a prompt carries video. SQLite's incremental blob reads let us skip it rather than load it.
- The request's first step is the model's reply. Its `steps.metadata` has the completion time (field 7) and a copy of the usage (field 9) in one write. Reading the usage from the step, with the time that marks it finished, means a request still streaming is never counted early.
- Usage field 2 is input without cache reads, field 5 cache reads, and field 3 output. Output was thinking (9) plus text (10) in every sample, so it already includes reasoning. Fields 1 and 6 are not token counts. Field 7 is the API's response id.

A request counts once per response id, on the local day its reply completed, which is when Claude Code dates a response. The id keeps a copied conversation from counting twice, in one folder or across roots. A conversation runs one request at a time, so one that never finished is passed over once a later one has.

## Consequences

- A request whose reply never completes, interrupted or cut off by a crash, is not counted.
- Antigravity has no Activity counters.
- Response ids are kept for good. Prompts and responses stay out of SQLite.
