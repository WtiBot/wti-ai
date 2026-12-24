package wti.ai.orch.mcp;

import java.nio.file.Path;
import java.sql.*;
import java.time.Clock;
import java.util.Objects;
import java.util.regex.Pattern;

/** Local authority for isolated use; deliberately not connected to the MCP entry point. */
final class SqliteClaimStore {
    private static final Pattern ID = Pattern.compile("[A-Za-z0-9][A-Za-z0-9_.-]{0,127}");
    private static final int BUSY_MS = 250;
    private static final int MAX_TTL_SECONDS = 3600;

    enum Status { CLAIMED, RENEWED, RELEASED, HELD, STALE, INVOCATION_CONFLICT, OPERATION_CONFLICT, RETRY }
    private enum Action { CLAIM, RENEW, RELEASE }

    record Run(String board, String stage, String revision) {
        Run { requireId(board); requireId(stage); requireId(revision); }
        String key() { return board + ":" + stage + ":" + revision; }
    }

    record Lease(Run run, String actor, String invocation, long generation, long expiresAt) {
        Lease {
            Objects.requireNonNull(run); requireId(actor); requireId(invocation);
            if (generation < 1 || expiresAt < 1) throw new IllegalArgumentException("Invalid lease");
        }
    }

    /** A replay is historical evidence, not proof that an old lease is still current. */
    record Reply(Status status, Lease lease, boolean replayed) {}

    private record Mutation(Action action, Run run, String actor, String invocation,
                            long generation, int ttlSeconds, String operation) {
        Mutation {
            Objects.requireNonNull(run);
            requireId(actor); requireId(invocation); requireId(operation);
            if (ttlSeconds < 0 || ttlSeconds > MAX_TTL_SECONDS
                    || (action != Action.RELEASE && ttlSeconds == 0)) {
                throw new IllegalArgumentException("Invalid lease duration");
            }
        }

        String payload() {
            // Every variable string is restricted to IDs without ':', so encoding is injective.
            return action + ":" + run.key() + ":" + actor + ":" + invocation + ":" + generation + ":" + ttlSeconds;
        }

        Lease lease(long sequence, long deadline) {
            return new Lease(run, actor, invocation, sequence, deadline);
        }
    }

    private record Row(String owner, String invocation, long generation, long expiresAt) {}

    private final String jdbcUrl;
    private final Clock clock;

    SqliteClaimStore(Path trustedLocalDatabase) {
        this(trustedLocalDatabase, Clock.systemUTC());
    }

    // Trusted test seam: time is never supplied in a mutation or taken from a worker report.
    SqliteClaimStore(Path trustedLocalDatabase, Clock clock) {
        this.jdbcUrl = "jdbc:sqlite:" + trustedLocalDatabase.toAbsolutePath().normalize();
        this.clock = Objects.requireNonNull(clock);
        initialize();
    }

    Reply claim(Run run, String actor, String invocation, int ttlSeconds, String operation) {
        return mutate(new Mutation(Action.CLAIM, run, actor, invocation, 0, ttlSeconds, operation));
    }

    Reply renew(Lease lease, int ttlSeconds, String operation) {
        return mutate(new Mutation(Action.RENEW, lease.run, lease.actor, lease.invocation,
                lease.generation, ttlSeconds, operation));
    }

    Reply release(Lease lease, String operation) {
        return mutate(new Mutation(Action.RELEASE, lease.run, lease.actor, lease.invocation,
                lease.generation, 0, operation));
    }

    private void initialize() {
        try (Connection con = connect(); Statement sql = con.createStatement()) {
            sql.execute("BEGIN IMMEDIATE");
            sql.executeUpdate("""
                    CREATE TABLE IF NOT EXISTS orch_clock (
                        singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
                        seconds INTEGER NOT NULL
                    )
                    """);
            sql.executeUpdate("INSERT OR IGNORE INTO orch_clock VALUES (1, 0)");
            sql.executeUpdate("""
                    CREATE TABLE IF NOT EXISTS orch_lease (
                        run_key TEXT PRIMARY KEY NOT NULL,
                        owner TEXT NOT NULL,
                        invocation TEXT NOT NULL,
                        generation INTEGER NOT NULL CHECK (generation > 0),
                        expires_at INTEGER NOT NULL CHECK (expires_at >= 0)
                    )
                    """);
            sql.executeUpdate("""
                    CREATE TABLE IF NOT EXISTS orch_intent (
                        run_key TEXT PRIMARY KEY NOT NULL REFERENCES orch_lease(run_key),
                        invocation TEXT NOT NULL UNIQUE,
                        created_at INTEGER NOT NULL
                    )
                    """);
            sql.executeUpdate("""
                    CREATE TABLE IF NOT EXISTS orch_operation (
                        operation TEXT PRIMARY KEY NOT NULL,
                        payload TEXT NOT NULL,
                        outcome TEXT NOT NULL,
                        reply_generation INTEGER NOT NULL,
                        reply_expiry INTEGER NOT NULL
                    )
                    """);
            sql.execute("COMMIT");
        } catch (SQLException ex) {
            throw new IllegalStateException("Claim store initialization unavailable");
        }
    }

    private Connection connect() throws SQLException {
        Connection con = DriverManager.getConnection(jdbcUrl);
        try (Statement statement = con.createStatement()) {
            statement.execute("PRAGMA busy_timeout = " + BUSY_MS);
            statement.execute("PRAGMA foreign_keys = ON");
        } catch (SQLException ex) {
            con.close();
            throw ex;
        }
        return con;
    }

    private Reply mutate(Mutation m) {
        boolean committing = false;
        try (Connection con = connect(); Statement transaction = con.createStatement()) {
            transaction.execute("BEGIN IMMEDIATE");
            // SQLite ensures closing an uncommitted connection rolls back. No business result is
            // returned until COMMIT is confirmed; a caller retries the exact operation on RETRY.
            long now = authorityNow(con);
            Reply reply = replay(con, m);
            if (reply == null) {
                Row row = readLease(con, m.run.key());
                reply = switch (m.action) {
                    case CLAIM -> claim(con, m, row, now);
                    case RENEW, RELEASE -> change(con, m, row, now);
                };
                execute(con, "INSERT INTO orch_operation VALUES (?, ?, ?, ?, ?)", m.operation, m.payload(),
                        reply.status.name(), reply.lease == null ? 0 : reply.lease.generation,
                        reply.lease == null ? 0 : reply.lease.expiresAt);
            }
            committing = true;
            transaction.execute("COMMIT");
            return reply;
        } catch (SQLException ex) {
            int sqliteBase = ex.getErrorCode() & 0xff;
            if (committing || sqliteBase == 5 || sqliteBase == 6) return outcome(Status.RETRY);
            throw new IllegalStateException("Claim store operation unavailable");
        }
    }

    private Reply claim(Connection con, Mutation m, Row row, long now) throws SQLException {
        if (row != null && !row.invocation.equals(m.invocation)) return outcome(Status.INVOCATION_CONFLICT);
        if (row != null && !row.owner.isEmpty() && now < row.expiresAt) return outcome(Status.HELD);
        if (row == null && invocationExists(con, m.invocation)) return outcome(Status.INVOCATION_CONFLICT);
        long generation = row == null ? 1 : Math.addExact(row.generation, 1);
        long expires = Math.addExact(now, m.ttlSeconds);
        execute(con, """
                INSERT INTO orch_lease VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(run_key) DO UPDATE SET owner=excluded.owner, generation=excluded.generation,
                    expires_at=excluded.expires_at
                """, m.run.key(), m.actor, m.invocation, generation, expires);
        if (row == null) {
            // Immutable dispatch intent is committed atomically with the first claim. An intent is
            // not admission; no receiver, attempt tracking, callback or completion is wired here.
            execute(con, "INSERT INTO orch_intent VALUES (?, ?, ?)", m.run.key(), m.invocation, now);
        }
        return new Reply(Status.CLAIMED, m.lease(generation, expires), false);
    }

    private Reply change(Connection con, Mutation m, Row row, long now) throws SQLException {
        if (row == null || row.generation != m.generation || !row.owner.equals(m.actor)
                || !row.invocation.equals(m.invocation) || now >= row.expiresAt) {
            return outcome(Status.STALE);
        }
        if (m.action == Action.RELEASE) {
            execute(con, "UPDATE orch_lease SET owner='', expires_at=0 WHERE run_key=?", m.run.key());
            return outcome(Status.RELEASED);
        }
        long expires = Math.max(row.expiresAt, Math.addExact(now, m.ttlSeconds));
        execute(con, "UPDATE orch_lease SET expires_at=? WHERE run_key=?", expires, m.run.key());
        return new Reply(Status.RENEWED, m.lease(row.generation, expires), false);
    }

    private long authorityNow(Connection con) throws SQLException {
        long now = clock.instant().getEpochSecond();
        execute(con, "UPDATE orch_clock SET seconds=max(seconds, ?) WHERE singleton=1", now);
        try (PreparedStatement sql = con.prepareStatement("SELECT seconds FROM orch_clock WHERE singleton=1");
             ResultSet row = sql.executeQuery()) {
            if (!row.next()) throw new SQLException();
            return row.getLong(1);
        }
    }

    private static Reply replay(Connection con, Mutation mutation) throws SQLException {
        try (PreparedStatement sql = con.prepareStatement("SELECT * FROM orch_operation WHERE operation=?")) {
            sql.setString(1, mutation.operation);
            try (ResultSet row = sql.executeQuery()) {
                if (!row.next()) return null;
                if (!mutation.payload().equals(row.getString("payload"))) return outcome(Status.OPERATION_CONFLICT);
                long generation = row.getLong("reply_generation");
                Lease lease = generation == 0 ? null : mutation.lease(generation, row.getLong("reply_expiry"));
                return new Reply(Status.valueOf(row.getString("outcome")), lease, true);
            }
        }
    }

    private static Row readLease(Connection con, String runKey) throws SQLException {
        try (PreparedStatement sql = con.prepareStatement("SELECT * FROM orch_lease WHERE run_key=?")) {
            sql.setString(1, runKey);
            try (ResultSet row = sql.executeQuery()) {
                return row.next() ? new Row(row.getString("owner"), row.getString("invocation"),
                        row.getLong("generation"), row.getLong("expires_at")) : null;
            }
        }
    }

    private static boolean invocationExists(Connection con, String invocation) throws SQLException {
        try (PreparedStatement sql = con.prepareStatement("SELECT 1 FROM orch_intent WHERE invocation=?")) {
            sql.setString(1, invocation);
            try (ResultSet row = sql.executeQuery()) { return row.next(); }
        }
    }

    private static void execute(Connection con, String statement, Object... args) throws SQLException {
        try (PreparedStatement sql = con.prepareStatement(statement)) {
            for (int i = 0; i < args.length; i++) sql.setObject(i + 1, args[i]);
            sql.executeUpdate();
        }
    }

    private static Reply outcome(Status status) { return new Reply(status, null, false); }

    private static void requireId(String value) {
        if (value == null || !ID.matcher(value).matches()) throw new IllegalArgumentException("Invalid claim ID");
    }
}
