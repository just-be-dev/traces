-- Content search over AI Search was removed. Every new row has a NULL `indexed_at`,
-- so this partial index would grow with every insert while nothing reads it. The
-- column stays; it is unused.
DROP INDEX IF EXISTS events_unindexed;
