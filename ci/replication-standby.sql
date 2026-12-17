-- ci/replication-standby.sql: read-only checks on the physical standby.
--
-- The replication executor runs this with psql -f on the standby. The primary deliberately holds a
-- blocked pair on lock_tree_replication_probe. This probe proves that the extension's functions and
-- relations arrived through replay, and that the standby's tree contains none of the primary's
-- sessions: a standby reports only the locks it can see locally.
\set ON_ERROR_STOP on

DO $$
DECLARE
    missing text;
    n       bigint;
    summary record;
BEGIN
    IF NOT (SELECT pg_is_in_recovery()) THEN
        RAISE EXCEPTION 'the probe is not on a standby';
    END IF;

    FOREACH missing IN ARRAY ARRAY[
        'public.lock_tree',
        'public.lock_tree_history',
        'public.lock_tree_alert'
    ] LOOP
        IF to_regclass(missing) IS NULL THEN
            RAISE EXCEPTION 'relation % is missing on the standby', missing;
        END IF;
    END LOOP;

    FOREACH missing IN ARRAY ARRAY[
        'public.lock_tree_roots()',
        'public.lock_tree_text(integer)',
        'public.lock_tree_text_short(integer)',
        'public.lock_tree_wide()',
        'public.lock_tree_summary()',
        'public.lock_tree_root_holds()',
        'public.lock_tree_backend(integer)',
        'public.lock_tree_deadlock_cycle()',
        'public.lock_tree_actions()',
        'public.lock_tree_command()'
    ] LOOP
        IF to_regprocedure(missing) IS NULL THEN
            RAISE EXCEPTION 'function % is missing on the standby', missing;
        END IF;
    END LOOP;

    IF EXISTS (
        SELECT 1 FROM public.lock_tree
         WHERE application_name IN ('pg_lock_tree_primary_holder',
                                    'pg_lock_tree_primary_waiter')
    ) THEN
        RAISE EXCEPTION 'the standby tree contains a primary session';
    END IF;

    SELECT count(*) INTO n FROM public.lock_tree;
    IF n <> 0 THEN
        RAISE EXCEPTION 'the standby tree has % row(s), expected its own quiet view', n;
    END IF;

    SELECT * INTO summary FROM public.lock_tree_summary();
    IF summary.blocked_sessions <> 0 OR summary.roots <> 0 OR summary.max_depth <> 0 THEN
        RAISE EXCEPTION 'the standby summary is not quiet: blocked=%, roots=%, depth=%',
                        summary.blocked_sessions, summary.roots, summary.max_depth;
    END IF;

    SELECT count(*) INTO n FROM public.lock_tree_text();
    IF n <> 0 THEN
        RAISE EXCEPTION 'the standby text tree has % line(s), expected none', n;
    END IF;

    SELECT count(*) INTO n
      FROM public.lock_tree_backend(pg_backend_pid());
    IF n <> 1 THEN
        RAISE EXCEPTION 'lock_tree_backend() returned % row(s) for the probe session', n;
    END IF;
END
$$;

SELECT format('standby probes ok: %s functions checked, quiet local tree',
              10);
