package wti.ai.orch.mcp

import spock.lang.Specification
import spock.lang.TempDir
import java.nio.file.Files
import java.nio.file.Path
import java.sql.DriverManager
import java.time.Clock
import java.time.Instant
import java.time.ZoneId
import java.time.ZoneOffset
import java.util.concurrent.TimeUnit
import static wti.ai.orch.mcp.SqliteClaimStore.Status.*

class SqliteClaimStoreSpec extends Specification {
    @TempDir Path home
    Path database
    MutableClock clock = new MutableClock(second: 100)
    SqliteClaimStore store
    def run = new SqliteClaimStore.Run('engineering', 'design', 'r1')

    def setup() {
        database = home.resolve('synthetic.db')
        store = new SqliteClaimStore(database, clock)
    }

    def 'two separate JVMs contending for one stage commit one generation and one outbox intent'() {
        given:
        Process a = launch('A')
        Process b = launch('B')

        when:
        long deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(10)
        while ((!Files.exists(home.resolve('A.ready')) || !Files.exists(home.resolve('B.ready'))) &&
                System.nanoTime() < deadline && a.alive && b.alive) {
            Thread.sleep(10)
        }
        assert Files.exists(home.resolve('A.ready')) && Files.exists(home.resolve('B.ready'))
        Files.createFile(home.resolve('go'))
        assert a.waitFor(10, TimeUnit.SECONDS)
        assert b.waitFor(10, TimeUnit.SECONDS)
        def outputs = ['A', 'B'].collect { Files.readString(home.resolve(it + '.out')).trim() }.sort()

        then:
        a.pid() != b.pid()
        a.exitValue() == 0
        b.exitValue() == 0
        outputs == ['CLAIMED:1', 'HELD:0']
        rows('SELECT invocation, generation FROM orch_lease') == [['inv1', 1]]
        rows('SELECT invocation, created_at FROM orch_intent') == [['inv1', 100]]
        rows('SELECT count(*) FROM orch_operation') == [[2]]

        cleanup:
        a?.destroyForcibly()
        b?.destroyForcibly()
    }

    def 'exact operation replay retains old receipt and conflicting reuse changes nothing'() {
        when:
        def owner = store.claim(run, 'A', 'inv1', 10, 'op1')
        def reopened = new SqliteClaimStore(database, clock)
        clock.second = 105
        def replay = reopened.claim(run, 'A', 'inv1', 10, 'op1')

        then:
        owner.status() == CLAIMED
        !owner.replayed()
        owner.lease().generation() == 1
        owner.lease().expiresAt() == 110
        replay.status() == CLAIMED
        replay.replayed()
        replay.lease() == owner.lease()
        reopened.claim(run, 'A', 'inv1', 20, 'op1').status() == OPERATION_CONFLICT
        reopened.claim(run, 'B', 'inv1', 10, 'op1').lease() == null
        reopened.claim(run, 'A', 'inv2', 10, 'op1').status() == OPERATION_CONFLICT
        rows('SELECT generation, expires_at FROM orch_lease') == [[1, 110]]
        rows('SELECT count(*) FROM orch_operation') == [[1]]

        when:
        clock.second = 110
        def replaced = reopened.claim(run, 'B', 'inv1', 10, 'op2')
        def historical = store.claim(run, 'A', 'inv1', 10, 'op1')

        then:
        replaced.lease().generation() == 2
        historical.replayed()
        historical.lease().generation() == 1
        reopened.renew(historical.lease(), 10, 'stale').status() == STALE
    }

    def 'positive renew and release fence inexact actor, invocation, and previous generation'() {
        given:
        def lease = store.claim(run, 'A', 'inv1', 10, 'a1').lease()
        def wrongActor = new SqliteClaimStore.Lease(run, 'B', 'inv1', 1, 110)
        def wrongInvocation = new SqliteClaimStore.Lease(run, 'A', 'inv2', 1, 110)

        when:
        clock.second = 109
        def fresh = store.renew(lease, 10, 'renew')

        then:
        fresh.status() == RENEWED
        fresh.lease().generation() == 1
        fresh.lease().expiresAt() == 119
        store.renew(wrongActor, 10, 'foreignActor').status() == STALE
        store.release(wrongInvocation, 'foreignInvocation').status() == STALE

        when:
        clock.second = 110
        def held = store.claim(run, 'B', 'inv1', 10, 'held')
        def released = store.release(lease, 'release')
        def successor = store.claim(run, 'B', 'inv1', 10, 'b1')

        then:
        held.status() == HELD
        released.status() == RELEASED
        successor.lease().generation() == 2
        successor.lease().invocation() == 'inv1'
        store.claim(run, 'B', 'inv1', 10, 'held').status() == HELD
        store.claim(run, 'B', 'inv1', 10, 'held').replayed()
        store.release(lease, 'release').replayed()
        store.release(lease, 'staleRelease').status() == STALE
        store.renew(lease, 10, 'staleRenew').status() == STALE
        rows('SELECT invocation, created_at FROM orch_intent') == [['inv1', 100]]
    }

    def 'expiry is half open and observed authority time survives wall-clock rollback'() {
        given:
        def lease = store.claim(run, 'A', 'inv1', 10, 'a1').lease()
        clock.second = 110

        expect:
        store.renew(lease, 10, 'atBoundary').status() == STALE

        when:
        clock.second = 99
        def successor = new SqliteClaimStore(database, clock).claim(run, 'B', 'inv1', 10, 'b1')

        then:
        successor.status() == CLAIMED
        successor.lease().generation() == 2
        successor.lease().expiresAt() == 120
        store.release(lease, 'staleAfterClockRollback').status() == STALE
    }

    def 'separate stage run requires a fresh invocation and does not reuse generation'() {
        given:
        def next = new SqliteClaimStore.Run('engineering', 'design', 'r2')
        def first = store.claim(run, 'A', 'inv1', 10, 'a1')

        expect:
        store.release(first.lease(), 'rel').status() == RELEASED
        store.claim(run, 'B', 'inv2', 10, 'wrongRun').status() == INVOCATION_CONFLICT
        store.claim(next, 'B', 'inv1', 10, 'duplicateInvocation').status() == INVOCATION_CONFLICT
        store.claim(next, 'B', 'inv2', 10, 'freshRun').lease().generation() == 1
        rows('SELECT invocation FROM orch_intent ORDER BY invocation') == [['inv1'], ['inv2']]
    }

    def 'SQLite write contention is bounded retry without lease or operation commit'() {
        given:
        def blocking = DriverManager.getConnection('jdbc:sqlite:' + database)
        blocking.createStatement().execute('BEGIN IMMEDIATE')
        long start = System.nanoTime()

        when:
        def reply = store.claim(run, 'A', 'inv1', 10, 'op1')
        long elapsed = System.nanoTime() - start
        blocking.createStatement().execute('ROLLBACK')

        then:
        reply.status() == RETRY
        reply.lease() == null
        elapsed < TimeUnit.SECONDS.toNanos(3)
        rows('SELECT count(*) FROM orch_operation') == [[0]]
        rows('SELECT count(*) FROM orch_intent') == [[0]]
        !store.claim(run, 'A', 'inv1', 10, 'op1').replayed()
        rows('SELECT generation FROM orch_lease') == [[1]]

        cleanup:
        blocking?.close()
    }

    def 'failure writing the operation receipt rolls back both lease and intent'() {
        given:
        execute("""
                CREATE TRIGGER fail_receipt BEFORE INSERT ON orch_operation
                WHEN NEW.operation='testRollback'
                BEGIN SELECT RAISE(ABORT, 'synthetic receipt failure'); END
                """)

        when:
        store.claim(run, 'A', 'inv1', 10, 'testRollback')

        then:
        def error = thrown(IllegalStateException)
        error.message == 'Claim store operation unavailable'
        rows('SELECT count(*) FROM orch_lease') == [[0]]
        rows('SELECT count(*) FROM orch_intent') == [[0]]
        rows('SELECT count(*) FROM orch_operation') == [[0]]

        when:
        execute('DROP TRIGGER fail_receipt')

        then:
        store.claim(run, 'A', 'inv1', 10, 'testRollback').lease().generation() == 1
    }

    private Process launch(String actor) {
        def binary = Path.of(System.getProperty('java.home'), 'bin', 'java').toString()
        def pb = new ProcessBuilder(binary, '-cp', System.getProperty('orchMcp.testClasspath'),
                'wti.ai.orch.mcp.ClaimContender', database.toString(), actor)
                .redirectOutput(home.resolve(actor + '.out').toFile())
                .redirectError(home.resolve(actor + '.err').toFile())
        pb.environment().clear()
        pb.environment().put('HOME', home.toString())
        pb.start()
    }

    private void execute(String query) {
        DriverManager.getConnection('jdbc:sqlite:' + database).withCloseable { con ->
            con.createStatement().withCloseable { statement -> statement.execute(query) }
        }
    }

    private List rows(String query) {
        DriverManager.getConnection('jdbc:sqlite:' + database).withCloseable { con ->
            con.createStatement().withCloseable { statement ->
                statement.executeQuery(query).withCloseable { result ->
                    def values = []
                    while (result.next()) {
                        values << (1..result.metaData.columnCount).collect { result.getObject(it) }
                    }
                    values
                }
            }
        }
    }

    private static final class MutableClock extends Clock {
        long second
        @Override Instant instant() { Instant.ofEpochSecond(second) }
        @Override ZoneId getZone() { ZoneOffset.UTC }
        @Override Clock withZone(ZoneId zone) { Clock.fixed(instant(), zone) }
    }
}

final class ClaimContender {
    static void main(String[] args) {
        Path db = Path.of(args[0])
        String actor = args[1]
        def clock = Clock.fixed(Instant.ofEpochSecond(100), ZoneOffset.UTC)
        def store = new SqliteClaimStore(db, clock)
        Files.createFile(db.parent.resolve(actor + '.ready'))
        long deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(10)
        while (!Files.exists(db.parent.resolve('go'))) {
            if (System.nanoTime() >= deadline) throw new IllegalStateException('Test barrier expired')
            Thread.sleep(10)
        }
        def run = new SqliteClaimStore.Run('engineering', 'design', 'r1')
        def reply = store.claim(run, actor, 'inv1', 10, 'start' + actor)
        println(reply.status().name() + ':' + (reply.lease()?.generation() ?: 0))
    }
}
