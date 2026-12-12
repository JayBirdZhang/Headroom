# Store daily totals, not individual Usage Records

The history database keeps one row per (day, Provider, model) with summed token counts (splitting 5-minute and 1-hour cache writes), plus a byte offset per log file (or cursor per conversation database). It does not keep individual Usage Records, prompts or responses. For Claude it additionally keeps each message ID and any nested advisor calls with the tokens counted for them, because Claude Code writes the same response several times and later copies can be more complete. Those tables hold IDs and counts only. IDs older than 90 days are pruned: copies of a message turned up at most 29 days later in real logs, and Claude Code deletes transcripts after 30 days.

Daily totals cover everything the dashboard shows and stay small: a few thousand rows from gigabytes of logs. They also keep nothing more sensitive than token counts and model names on disk.

## Consequences

- History outlives the logs. Claude Code deletes transcripts after 30 days, but their totals remain.
- That makes the aggregation hard to reverse. A finer view, such as hourly usage or per session, only works for logs still on disk. Older days stay at daily resolution forever.
- Days are local calendar days, fixed when a record is ingested. Changing time zone doesn't re-bucket past days.
