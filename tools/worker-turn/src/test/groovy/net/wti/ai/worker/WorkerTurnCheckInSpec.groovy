/* SPDX-License-Identifier: EPL-2.0 */
package net.wti.ai.worker

import groovy.json.JsonOutput
import groovy.json.JsonSlurper
import spock.lang.Requires
import spock.lang.Specification
import spock.lang.TempDir
import spock.lang.Timeout

import java.nio.file.Path
import java.nio.file.Files
import java.nio.file.attribute.PosixFilePermissions
import java.time.Instant
import java.util.concurrent.TimeUnit

/**
 * Drives the real {@code tools/worker-turn/check-in} script against fake HOST, RUNNER and REPORTER
 * scripts (loaded from {@code src/test/resources/net/wti/ai/worker/fixtures}). Each fake writes what
 * it saw into the temp directory, so a test can assert exactly which turns were admitted, run,
 * closed and reported. Marker files ({@code reject-admit}, {@code reject-close}, {@code reject-report},
 * {@code deadline}) make a fake fail on purpose.
 *
 * Every feature shells out, so the class timeout guards against a script that hangs.
 */
@Timeout(value = 60, unit = TimeUnit.SECONDS)
class WorkerTurnCheckInSpec extends Specification {
    @TempDir Path dir
    static final String WORKER = 'worker-one'
    static final String RUN = 'run-fixture'
    static final String REV_A = 'a' * 40
    static final String REV_B = 'b' * 40
    static final String TURN_A = '41000000-0000-4000-8000-000000000001'
    static final String TURN_B = '41000000-0000-4000-8000-000000000002'
    static final String TURN_BLOCK = '41000000-0000-4000-8000-000000000003'
    static final String TEST_UID = ['id', '-u'].execute().text.trim()

    /** Installs the three fakes the gate needs, plus a file the gate must not let the runner inherit. */
    def setup() {
        script 'host'      // serves snapshot.json; records admitted/closed turns
        script 'runner'    // the "worker": records what it was handed
        script 'observer'  // the reporter: records one observation per turn
        file('do-not-inherit').text = 'fixture-only descriptor'
        // The gate trusts only root-owned helpers and has no runtime override. The fixtures are
        // owned by the test account, so the test runs a copy whose trusted_uid line names it.
        def gate = new File('check-in').text
        def copy = gate.replaceFirst(/(?m)^trusted_uid=0$/, "trusted_uid=$TEST_UID")
        assert copy != gate || TEST_UID == '0'
        file('check-in').text = copy
        Files.setPosixFilePermissions(file('check-in').toPath(), PosixFilePermissions.fromString('rwx------'))
    }

    def 'a second turn sees the revised assignments and waits; a revoked quest and old message are not forwarded'() {
        given:
        snapshot(TURN_A, REV_A, 'quest-old', 'old message')

        when:
        def first = launch(TURN_A, REV_A)
        snapshot(TURN_B, REV_B, 'quest-new', 'new message')
        def second = launch(TURN_B, REV_B)

        then:
        first.code == 0
        second.code == 0
        lines('admitted') == ["$TURN_A $REV_A", "$TURN_B $REV_B"]
        lines('closed') == ["$TURN_A 0", "$TURN_B 0"]
        delivered()[0].assignments*.questId == ['quest-old']
        delivered()[1].assignments*.questId == ['quest-new']
        delivered()[1].waitingOnMe*.questId == ['quest-new']
        delivered()[1].messages*.body == ['new message']
        lines('observed').size() == 2
        !file('delivered').text.contains('HOST_FIXTURE_SECRET')
    }

    def 'a #fault snapshot cannot refresh lastSeen or start the model'() {
        given:
        def bad = snap(TURN_BLOCK, REV_B, 'quest-new', 'message')
        switch (fault) {
            case 'stale': bad.checkedAt -= 600; break
            case 'future': bad.checkedAt += 600; break
            case 'wrong revision': bad.revision = REV_A; break
            case 'other worker row': bad.assignments[0].ownerId = 'worker-other'; break
            case 'foreign inbox': bad.messages[0].recipientId = 'worker-other'; break
            case 'revoked wait': bad.waitingOnMe[0].questId = 'quest-old'; break
            case 'rejected compare': file('reject-admit').createNewFile(); break
        }
        if (fault != 'missing') store(bad)

        when:
        def result = launch(TURN_BLOCK, REV_B)

        then:
        result.code == 75
        result.output.contains('blocked: check-in')
        !file('admitted').exists()
        !file('closed').exists()
        !file('delivered').exists()
        lines('observed').size() == 1

        where:
        fault << ['stale', 'future', 'missing', 'wrong revision', 'other worker row',
                  'foreign inbox', 'revoked wait', 'rejected compare']
    }

    def 'a helper the gate account could replace (#how) is refused before anything runs'() {
        given:
        snapshot(TURN_A, REV_A, 'quest-new', 'message')
        switch (how) {
            case 'group-writable file': file('host').setWritable(true, false); break
            case 'symlink': Files.move(file('host').toPath(), file('host-real').toPath())
                            Files.createSymbolicLink(file('host').toPath(), file('host-real').toPath()); break
        }

        when:
        def result = launch(TURN_A, REV_A)

        then:
        result.code == 2
        result.output.contains('Invalid trusted worker-turn configuration')
        !file('admitted').exists()
        !file('delivered').exists()

        where:
        how << ['group-writable file', 'symlink']
    }

    def 'a lost admission receipt is uncertain (77), not a refusal, and nothing runs'() {
        given:
        snapshot(TURN_A, REV_A, 'quest-new', 'message')
        file('lose-receipt').createNewFile()

        when:
        def result = launch(TURN_A, REV_A)

        then: 'the host recorded admission, but the gate does not run or close the turn'
        result.code == 77
        result.output.contains('admission unconfirmed')
        lines('admitted').size() == 1
        !file('delivered').exists()
        !file('closed').exists()
    }

    def 'deadline and missing clock-out remain observable even if the worker emits no report'() {
        given:
        snapshot(TURN_A, REV_A, 'quest-new', 'message')
        file('deadline').createNewFile()

        when:
        def stopped = launch(TURN_A, REV_A, 'observer', '1')
        file('deadline').delete()
        file('reject-close').createNewFile()
        snapshot(TURN_B, REV_B, 'quest-new', 'message')
        def notClosed = launch(TURN_B, REV_B)

        then:
        stopped.code == 124
        stopped.output.contains('stopped')
        notClosed.code == 76
        notClosed.output.contains('clock-out was not confirmed')
        lines('admitted').size() == 2
        lines('closed') == ["$TURN_A 124"]
        lines('observed').size() == 2
    }

    def 'a runner that ends #runner is clocked out as 74, and a failed clock-out then exits #code'() {
        given:
        snapshot(TURN_A, REV_A, 'quest-new', 'message')
        file('exit-code').text = runner
        if (rejectClose) file('reject-close').createNewFile()

        when:
        def result = launch(TURN_A, REV_A)

        then:
        result.code == code
        lines('admitted').size() == 1
        lines('delivered').size() == 1
        lines('closed') == (rejectClose ? [] : ["$TURN_A 74"])

        where:
        runner | rejectClose || code
        '74'   | false       || 74
        '137'  | false       || 74
        '74'   | true        || 78
        '137'  | true        || 78
    }

    def 'a gate stopped #moment still clocks the admitted turn out'() {
        given:
        snapshot(TURN_A, REV_A, 'quest-new', 'message')
        markers.each { file(it).createNewFile() }

        when: 'the gate is sent TERM once the host has recorded the step'
        def output = file("output-${TURN_A}")
        def command = ['/bin/bash', '-c', 'exec 3<"$1"; shift; exec "$@"', 'fixture', file('do-not-inherit').path,
                       file('check-in').path, file('host').path, file('runner').path, file('observer').path,
                       WORKER, RUN, TURN_A, REV_A, '30', '60']
        def process = new ProcessBuilder(command).redirectErrorStream(true).redirectOutput(output).start()
        def by = System.currentTimeMillis() + 10_000
        while (!file(signalAfter).exists() && System.currentTimeMillis() < by) { sleep 20 }
        process.destroy()   // SIGTERM
        def finished = process.waitFor(15, TimeUnit.SECONDS)
        if (!finished) { process.destroyForcibly() }

        then: 'exactly one admission and one clock-out, with the expected result'
        finished
        process.exitValue() == code
        lines('admitted').size() == 1
        lines('closed') == ["$TURN_A $closedAs"]
        delivered().size() == ran
        output.getText('UTF-8').contains(says)

        where:
        moment                        | markers        | signalAfter | code | closedAs | ran | says
        'while the runner runs'       | ['deadline']   | 'delivered' | 143  | '143'    | 1   | 'cancelled'
        'after admission, pre-runner' | ['slow-admit'] | 'admitted'  | 143  | '143'    | 0   | 'cancelled'
        'during clock-out'            | ['slow-close'] | 'closed'    | 0    | '0'      | 1   | 'admitted; closed'
    }

    def 'reporter failure is not an admission or a lifecycle failure'() {
        given:
        snapshot(TURN_A, REV_A, 'quest-new', 'message')
        file('reject-report').createNewFile()

        when:
        def result = launch(TURN_A, REV_A)

        then:
        result.code == 0
        result.output.contains('observation was not confirmed')
        delivered().size() == 1
        lines('admitted').size() == 1
        lines('closed').size() == 1
        lines('observed').size() == 1
    }

    def 'clock-out receipt #receipt (strict: #strict) exits #code and is confirmed: #confirmed'() {
        given:
        snapshot(TURN_A, REV_A, 'quest-new', 'message')
        if (bind != null) file('close-receipt').text = bind
        if (runner) file('exit-code').text = runner

        when:
        def result = launch(TURN_A, REV_A, 'observer', '5', strict ? ['--require-clock-out-receipt'] : [])

        then: 'the host recorded clock-out every time; only a bound receipt (or legacy mode) confirms it'
        result.code == code
        lines('admitted') == ["$TURN_A $REV_A"]
        lines('delivered').size() == 1
        lines('closed') == ["$TURN_A ${runner ?: '0'}"]
        result.output.contains(says)
        confirmed == !result.output.contains('clock-out was not confirmed')
        confirmed || !result.output.contains('admitted; closed')
        lines('observed').size() == 1

        where:
        receipt                    | strict | bind                         | runner || code | confirmed | says
        'bound'                    | true   | ''                           | null   || 0    | true      | 'admitted; closed'
        'bound, runner 74'         | true   | ''                           | '74'   || 74   | true      | 'stopped (exit 74)'
        'missing'                  | true   | null                         | null   || 76   | false     | '(exit 0) but clock-out'
        'for another turn'         | true   | ".turnId = \"$TURN_B\""      | null   || 76   | false     | '(exit 0) but clock-out'
        'for another worker'       | true   | '.workerId = "worker-other"' | null   || 76   | false     | '(exit 0) but clock-out'
        'for another run'          | true   | '.runId = "run-other"'       | null   || 76   | false     | '(exit 0) but clock-out'
        'for another revision'     | true   | ".revision = \"$REV_B\""     | null   || 76   | false     | '(exit 0) but clock-out'
        'with another exit status' | true   | '.exitCode = 0'              | '74'   || 78   | false     | '(exit 74) but clock-out'
        'with a string exit'       | true   | '.exitCode = "0"'            | null   || 76   | false     | '(exit 0) but clock-out'
        'refusing closure'         | true   | '.closed = false'            | null   || 76   | false     | '(exit 0) but clock-out'
        'with an extra key'        | true   | '. + {extra: 1}'             | null   || 76   | false     | '(exit 0) but clock-out'
        'repeated'                 | true   | '., .'                       | null   || 76   | false     | '(exit 0) but clock-out'
        'missing (legacy)'         | false  | null                         | null   || 0    | true      | 'admitted; closed'
        'mis-bound (legacy)'       | false  | ".turnId = \"$TURN_B\""      | null   || 0    | true      | 'admitted; closed'
    }

    def 'an unknown or repeated option (#flags) is a usage error before anything runs'() {
        given:
        snapshot(TURN_A, REV_A, 'quest-new', 'message')

        when:
        def result = launch(TURN_A, REV_A, 'observer', '5', flags)

        then:
        result.code == 2
        result.output.contains('Usage: check-in')
        !file('admitted').exists()
        !file('delivered').exists()
        !file('closed').exists()

        where:
        flags << [['--require-clock-out'], ['--require-clock-out-receipt', '--require-clock-out-receipt']]
    }

    @Requires({ System.getenv('WTI_TEST_LOG_MCP') })
    def 'one short observation per A, B and blocked attempt through the actual local MCP reporter and a fake HTTPS transport'() {
        given:
        file('fixture-ca').text = ''
        file('synthetic-token').text = ('0' * 63) + '1\n'
        assert file('synthetic-token').setReadable(false, false)
        assert file('synthetic-token').setReadable(true, true)
        assert file('synthetic-token').setWritable(false, false)
        assert file('synthetic-token').setWritable(true, true)
        script 'curl'          // fake transport: answers like the report endpoint
        script 'mcp-observer'  // drives the real log-mcp runner with the fake curl on PATH
        file('log-mcp-path').text = System.getenv('WTI_TEST_LOG_MCP')
        snapshot(TURN_A, REV_A, 'quest-old', 'old message')

        when:
        def first = launch(TURN_A, REV_A, 'mcp-observer')
        snapshot(TURN_B, REV_B, 'quest-new', 'new message')
        def second = launch(TURN_B, REV_B, 'mcp-observer')
        def stale = snap(TURN_BLOCK, REV_B, 'quest-new', 'new message')
        stale.checkedAt -= 600
        store(stale)
        def blocked = launch(TURN_BLOCK, REV_B, 'mcp-observer')

        then:
        [first.code, second.code, blocked.code] == [0, 0, 75]
        [first.output, second.output, blocked.output].every { !it.contains('not confirmed') }
        lines('mcp-observed')*.split('\t')*.first() == [TURN_A, TURN_B, TURN_BLOCK]
        delivered().size() == 2
        delivered()[1].assignments*.questId == ['quest-new']
        delivered()[1].waitingOnMe*.questId == ['quest-new']
        lines('admitted').size() == 2
    }

    /**
     * Runs one gate turn. File descriptor 3 is opened on {@code do-not-inherit} first, so the runner
     * can prove the gate closed it. HOST_FIXTURE_SECRET stands in for host-only environment.
     */
    private Map launch(String turn, String revision, String observer = 'observer', String limit = '5',
                       List<String> flags = []) {
        def source = file('check-in').path
        def command = ['/bin/bash', '-c', 'exec 3<"$1"; shift; exec "$@"', 'fixture', file('do-not-inherit').path,
                       source] + flags + [file('host').path, file('runner').path, file(observer).path,
                       WORKER, RUN, turn, revision, '30', limit]
        def start = new ProcessBuilder(command).redirectErrorStream(true)
        start.environment().put('HOST_FIXTURE_SECRET', 'fixture-only secret')
        def output = file("output-${turn}")
        def process = start.redirectOutput(output).start()
        try {
            assert process.waitFor(15, TimeUnit.SECONDS): 'check-in fixture timed out'
            return [code: process.exitValue(), output: output.getText('UTF-8')]
        } finally {
            if (process.isAlive()) {
                def children = process.toHandle().descendants().toList()
                process.destroyForcibly()
                children.reverseEach { it.destroyForcibly() }
                assert process.waitFor(3, TimeUnit.SECONDS)
            }
        }
    }

    /** A complete, fresh snapshot for one worker with one message, assignment and waiting reason. */
    private Map snap(String turn, String revision, String quest, String message) {
        [version: 1, workerId: WORKER, runId: RUN, turnId: turn, revision: revision,
         checkedAt: Instant.now().epochSecond,
         messages: [[id: 'm-' + quest, recipientId: WORKER, body: message]],
         assignments: [[questId: quest, ownerId: WORKER, summary: 'Fixture assignment', state: 'ready']],
         waitingOnMe: [[questId: quest, ownerId: WORKER, waitingAgentId: 'worker-two']]]
    }

    private void snapshot(String turn, String revision, String quest, String message) { store(snap(turn, revision, quest, message)) }
    /** The fake HOST serves whatever was stored last. */
    private void store(Map snapshot) { file('snapshot.json').text = JsonOutput.toJson(snapshot) }
    /** Snapshots the fake runner actually received, one per admitted turn. */
    private List delivered() { lines('delivered').collect { new JsonSlurper().parseText(it) } }
    private List<String> lines(String name) { file(name).exists() ? file(name).readLines('UTF-8') : [] }
    private File file(String name) { dir.resolve(name).toFile() }

    /** Copies a fixture script from test resources into the temp directory as an owner-only executable. */
    private void script(String name) {
        def resource = getClass().getResource("fixtures/$name")
        assert resource : "missing fixture script $name"
        file(name).text = resource.getText('UTF-8')
        Files.setPosixFilePermissions(file(name).toPath(), PosixFilePermissions.fromString('rwx------'))
    }
}
