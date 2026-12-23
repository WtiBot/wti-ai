package net.wti.ai.worker

import groovy.json.JsonSlurper
import spock.lang.Specification
import spock.lang.TempDir
import spock.lang.Timeout

import java.nio.file.Files
import java.nio.file.Path
import java.nio.file.attribute.PosixFilePermissions
import java.util.concurrent.TimeUnit

/**
 * Drives a copy of the real {@code tools/worker-turn/wtibot-launch} against a fake HOST and a fake
 * check-in gate (fixtures {@code launch-host} and {@code launch-checkin}). The copy has only its
 * {@code root=''} and {@code trusted_uid=0} lines rewritten: a temp root for /etc/wtibot and
 * /var/lib/wtibot, and the test account as a trusted owner. It checks the registrar record, the
 * launcher's exit codes, signal forwarding (including a stop that lands before check-in starts),
 * and that unresolved or unreadable records block the next launch.
 */
@Timeout(value = 60, unit = TimeUnit.SECONDS)
class WtibotLaunchSpec extends Specification {
    @TempDir Path dir
    static final String AGENT = 'agent-one'
    static final String QUEST = 'quest-one'
    static final String TEST_UID = ['id', '-u'].execute().text.trim()

    def setup() {
        script 'launch-host', 'host'
        script 'launch-checkin', 'check-in'
        script 'launch-checkin', 'runner'   // never called: check-in is faked; it only has to be a protected install
        def source = new File('wtibot-launch').text
        def copy = source.replaceFirst(/(?m)^root=''$/, "root='${file('root').path}'")
                         .replaceFirst(/(?m)^trusted_uid=0$/, "trusted_uid=$TEST_UID")
        assert copy != source
        file('wtibot-launch').text = copy
        mode(file('wtibot-launch'), 'rwx------')
        def conf = file('root/etc/wtibot/workers/' + AGENT + '.conf')
        conf.parentFile.mkdirs()
        conf.text = """CHECKIN=${file('check-in').path}
HOST=${file('host').path}
RUNNER=${file('runner').path}
REPORTER=-
MAX_AGE_SECONDS=30
TURN_SECONDS=5
MAX_TURNS=3
"""
        mode(conf, 'rw-r--r--')
        // The operator's state folders and the root-owned per-agent lock (README "Prepare a worker").
        ['registrar', 'runs', 'locks'].each { file("root/var/lib/wtibot/$it").mkdirs() }
        file("root/var/lib/wtibot/locks/${AGENT}.launch.lock").text = ''
        file('root/usr/bin').mkdirs()
        def runtimeDir = file("root/run/user/${['id', '-u'].execute().text.trim()}")
        runtimeDir.mkdirs()
        Files.setPosixFilePermissions(runtimeDir.toPath(), PosixFilePermissions.fromString('rwx------'))
        file('root/usr/bin/podman').text = getClass().getResource('fixtures/podman').getText('UTF-8')
        mode(file('root/usr/bin/podman'), 'rwx------')
        mode(file("root/var/lib/wtibot/locks/${AGENT}.launch.lock"), 'rw-r--r--')
        file("root/var/lib/wtibot/locks/${AGENT}.runner.lock").text = ''
        mode(file("root/var/lib/wtibot/locks/${AGENT}.runner.lock"), 'rw-r--r--')
    }

    def 'a done turn is recorded as done and the launch exits 0'() {
        when:
        def result = launch()

        then:
        result.code == 0
        record().state == 'done'
        record().unresolved == null
        lines('checkins').size() == 1
    }

    def 'REQUIRE_CLOCK_OUT_RECEIPT #shown passes check-in no flag, so argv[1] is HOST as before'() {
        given:
        configure(extra)

        when:
        def result = launch()
        def args = checkinArgs()

        then:
        result.code == 0
        args.size() == 9
        args[0] == file('host').path
        !args.contains('--require-clock-out-receipt')
        lines('checkins') == ["$AGENT ${record().turn}".toString()]
        record().state == 'done'

        where:
        shown             | extra
        'unset'           | ''
        'false'           | 'REQUIRE_CLOCK_OUT_RECEIPT=false\n'
        'true then false' | 'REQUIRE_CLOCK_OUT_RECEIPT=true\nREQUIRE_CLOCK_OUT_RECEIPT=false\n'
    }

    def 'REQUIRE_CLOCK_OUT_RECEIPT=true passes --require-clock-out-receipt as check-in\'s argv[1], one word'() {
        given:
        configure('REQUIRE_CLOCK_OUT_RECEIPT=true\n')

        when:
        def result = launch()
        def args = checkinArgs()

        then:
        result.code == 0
        args.size() == 10
        args[0] == '--require-clock-out-receipt'
        args[1] == file('host').path
        args.count('--require-clock-out-receipt') == 1
        lines('checkins') == ["$AGENT ${record().turn}".toString()]   // the other arguments keep their places
        record().state == 'done'
        record().unresolved == null
    }

    def 'an invalid REQUIRE_CLOCK_OUT_RECEIPT (#shown) refuses (2) before anything runs or is written'() {
        given:
        configure(extra)

        when:
        def result = launch()

        then:
        result.code == 2
        result.output.contains('REQUIRE_CLOCK_OUT_RECEIPT')
        !file('checkin-argv').exists()
        !file('checkins').exists()
        !file("root/var/lib/wtibot/registrar/${AGENT}.json").exists()
        file('root/var/lib/wtibot/runs').list().length == 0

        where:
        shown             | extra
        'empty'           | 'REQUIRE_CLOCK_OUT_RECEIPT=\n'
        'TRUE'            | 'REQUIRE_CLOCK_OUT_RECEIPT=TRUE\n'
        'yes'             | 'REQUIRE_CLOCK_OUT_RECEIPT=yes\n'
        '1'               | 'REQUIRE_CLOCK_OUT_RECEIPT=1\n'
        'trailing space'  | 'REQUIRE_CLOCK_OUT_RECEIPT=true \n'
        'leading space'   | 'REQUIRE_CLOCK_OUT_RECEIPT= true\n'
        'two words'       | 'REQUIRE_CLOCK_OUT_RECEIPT=true --x\n'
        'carriage return' | 'REQUIRE_CLOCK_OUT_RECEIPT=true\r\n'
        'false then on'   | 'REQUIRE_CLOCK_OUT_RECEIPT=false\nREQUIRE_CLOCK_OUT_RECEIPT=on\n'
        'spaced key'      | 'REQUIRE_CLOCK_OUT_RECEIPT = true\n'
        'indented key'    | '  REQUIRE_CLOCK_OUT_RECEIPT=true\n'
    }

    def 'with REQUIRE_CLOCK_OUT_RECEIPT=true an uncertain end (#code) stays unresolved until the operator accepts it'() {
        given:
        configure('REQUIRE_CLOCK_OUT_RECEIPT=true\n')
        file('checkin-exit').text = code

        when:
        def first = launch()
        def pending = record().turn
        def evidence = file("root/var/lib/wtibot/registrar/${AGENT}.json").text
        file('checkin-exit').text = '10'
        def again = launch()
        configure('REQUIRE_CLOCK_OUT_RECEIPT=false\n')   // the last line wins: the opt-in is off again
        def off = launch()
        def untouched = file("root/var/lib/wtibot/registrar/${AGENT}.json").text == evidence
        approve(pending)
        def accepted = launch('--accept-unresolved', pending)

        then:
        first.code == code as int
        new JsonSlurper().parseText(evidence).unresolved.turn == pending
        again.code == 79
        again.output.contains("turn $pending is unresolved")
        off.code == 79
        untouched                                // neither refusal rewrote the record
        accepted.code == 0
        lines('checkins').size() == 2            // the refused launches admitted nothing
        record().state == 'done'
        record().unresolved == null

        where:
        code << ['76', '77', '78']
    }

    /** Appends lines to the fixture's worker config; as in the launcher, the last KEY= line wins. */
    private void configure(String extra) {
        file("root/etc/wtibot/workers/${AGENT}.conf") << extra
    }

    /** check-in's arguments as the fake gate received them, argv[1] first. */
    private List<String> checkinArgs() {
        def recorded = file('checkin-argv').readLines('UTF-8')
        assert recorded && recorded.size() == (recorded[0] as int) + 1: 'check-in arguments not one per line'
        recorded.drop(1)
    }

    def 'a stop that lands before check-in starts ends the launch and check-in is never started (startup race)'() {
        given:
        file('checkin-sleep').createNewFile()
        file('signal-on-revision').createNewFile()

        when:
        def result = launch()

        then:
        result.code == 130
        record().state == 'stopped'
        record().detail == 'launcher interrupted'
        record().turn == ''                 // no turn was created, so check-in was never invoked
        !file('checkins').exists()
    }

    def 'a missing runner lock refuses before admission (64) and is recorded'() {
        given:
        file("root/var/lib/wtibot/locks/${AGENT}.runner.lock").delete()

        when:
        def result = launch()

        then:
        result.code == 64
        result.output.contains('runner lock')
        !file('checkins').exists()
        record().state == 'blocked'
    }

    def 'a stop while check-in runs is forwarded to it and recorded with its result'() {
        given:
        file('checkin-sleep').createNewFile()

        when:
        def process = start()
        waitFor { file('checkins').exists() }
        sleep 200
        process.destroy()                    // TERM
        def result = finish(process)

        then:
        result.code == 130
        lines('checkin-term').size() == 1
        record().state == 'stopped'
        record().detail == 'launcher interrupted; turn exited 143'
    }

    def 'an uncertain admission (77) blocks every later launch until that exact turn is accepted'() {
        given:
        file('checkin-exit').text = '77'

        when:
        def first = launch()
        def pending = record().turn
        file('checkin-exit').text = '10'
        def blocked = launch()
        def wrongId = launch('--accept-unresolved', '00000000-0000-4000-8000-000000000000')
        def flagOnly = launch('--accept-unresolved', pending)      // no root-written approval yet
        approve('00000000-0000-4000-8000-000000000000')
        def otherApproval = launch('--accept-unresolved', pending) // approval names another turn
        approve(pending)
        def accepted = launch('--accept-unresolved', pending)

        then:
        first.code == 77
        blocked.code == 79
        blocked.output.contains("turn $pending is unresolved")
        wrongId.code == 79
        flagOnly.code == 79
        otherApproval.code == 79
        accepted.code == 0
        lines('checkins').size() == 2       // the blocked launches ran nothing
        record().state == 'done'
        record().unresolved == null
    }

    def 'an unreadable registrar record (#kind) refuses with 79 and is left as it was'() {
        given:
        def registrar = file("root/var/lib/wtibot/registrar/${AGENT}.json")
        registrar.parentFile.mkdirs()
        registrar.text = content

        when:
        def result = launch()

        then:
        result.code == 79
        result.output.contains('is unreadable')
        registrar.text == content
        !file('checkins').exists()

        where:
        kind          | content
        'truncated'   | '{"state":"done","tu'
        'empty'       | ''
        'an array'    | '[1,2]'
        'bad carry'   | '{"state":"done","unresolved":"junk"}'
        'no turn'     | '{"state":"checking-in"}'
        'no state'    | '{"turn":"t1","detail":"x"}'
        'odd state'   | '{"state":"paused","turn":"t1"}'
        'empty turn'  | '{"state":"checking-in","turn":""}'
        'partial'     | '{"state":"done","turn":"t"}'
        'other agent' | '{"version":1,"agent":"agent-two","quest":"q","runId":"r","pid":1,"state":"done","turn":"t","detail":"","startedAt":"a","updatedAt":"b","unresolved":null}'
        'null detail' | '{"version":1,"agent":"agent-one","quest":"q","runId":"r","pid":1,"state":"working","turn":"t","detail":null,"startedAt":"a","updatedAt":"b","unresolved":null}'
        'bad carry 2' | '{"version":1,"agent":"agent-one","quest":"q","runId":"r","pid":1,"state":"done","turn":"t","detail":"","startedAt":"a","updatedAt":"b","unresolved":{"turn":"x"}}'
    }

    def 'a symlinked agent lock refuses (64) and never touches what it points at'() {
        given:
        def registrar = file("root/var/lib/wtibot/registrar/${AGENT}.json")
        def evidence = '{"state":"checking-in","turn":"t-evidence","runId":"r","detail":""}'
        registrar.text = evidence
        def lock = file("root/var/lib/wtibot/locks/${AGENT}.launch.lock")
        lock.delete()
        Files.createSymbolicLink(lock.toPath(), registrar.toPath())

        when:
        def result = launch()

        then:
        result.code == 64
        result.output.contains('must be a root-owned file')
        registrar.text == evidence
        !file('checkins').exists()
    }

    def 'a symlinked state folder refuses (64) before anything is written'() {
        given:
        def runs = file('root/var/lib/wtibot/runs')
        runs.delete()
        file('elsewhere').mkdirs()
        Files.createSymbolicLink(runs.toPath(), file('elsewhere').toPath())

        when:
        def result = launch()

        then:
        result.code == 64
        result.output.contains('state folder')
        file('elsewhere').list().length == 0
        !file('checkins').exists()
    }

    def 'an uncertain end (#code) is written as unresolved in the same record'() {
        given:
        file('checkin-exit').text = code

        when:
        def result = launch()

        then:
        result.code == code as int
        record().unresolved?.turn == record().turn
        record().unresolved.state == 'blocked'

        where:
        code << ['74', '76', '77', '78', '137', '1']
    }

    def 'words in a finished record\'s detail never make it unresolved'() {
        given: 'a closed turn whose detail happens to contain "interrupted" (a quest name)'
        def registrar = file("root/var/lib/wtibot/registrar/${AGENT}.json")
        registrar.text = '{"version":1,"agent":"agent-one","quest":"quest-interrupted","runId":"r","pid":1,"state":"blocked","turn":"t","detail":"snapshot does not assign quest quest-interrupted","startedAt":"a","updatedAt":"b","unresolved":null}'

        when:
        def result = launch()

        then:
        result.code == 0
        file('checkins').exists()
    }

    def 'a missing rootless runtime folder refuses (69) before anything is admitted'() {
        given:
        file("root/run/user/$TEST_UID").deleteDir()

        when:
        def result = launch()

        then:
        result.code == 69
        result.output.contains('rootless podman')
        !file('checkins').exists()
    }

    def 'a container still running for this agent refuses before admission (73)'() {
        given:
        file("root/podman-state/containers/wtibot-${AGENT}-41000000").with { parentFile.mkdirs(); text = '' }

        when:
        def result = launch()

        then:
        result.code == 73
        result.output.contains('nothing was admitted')
        !file('checkins').exists()
        record().state == 'blocked'
    }

    def 'a runner still holding this worker\'s lock refuses before admission (73)'() {
        given:
        def lock = file("root/var/lib/wtibot/locks/${AGENT}.runner.lock")
        lock.text = ''
        mode(lock, 'rw-r--r--')
        def holder = new ProcessBuilder('flock', lock.path, 'sleep', '20').start()
        sleep 300

        when:
        def result = launch()

        then:
        result.code == 73
        !file('checkins').exists()

        cleanup:
        holder?.destroyForcibly()
    }

    /** The operator's approval: the turn id in the root-owned (here: test-owned) locks folder. */
    private void approve(String turn) {
        def f = file("root/var/lib/wtibot/locks/${AGENT}.accept")
        f.text = turn + '\n'
        mode(f, 'rw-r--r--')
    }

    private Map launch(String... extra) { finish(start(extra)) }

    private Process start(String... extra) {
        def command = ['/bin/bash', file('wtibot-launch').path, AGENT, QUEST] + (extra as List)
        def process = new ProcessBuilder(command).redirectErrorStream(true)
                .redirectOutput(file('output')).start()
        file('launcher.pid').text = process.pid().toString()
        process
    }

    private Map finish(Process process) {
        try {
            assert process.waitFor(20, TimeUnit.SECONDS): 'launcher fixture timed out'
            return [code: process.exitValue(), output: file('output').getText('UTF-8')]
        } finally {
            file('launcher.pid').delete()
            if (process.isAlive()) {
                def children = process.toHandle().descendants().toList()
                process.destroyForcibly()
                children.reverseEach { it.destroyForcibly() }
            }
        }
    }

    private static void waitFor(Closure<Boolean> condition) {
        def by = System.currentTimeMillis() + 10_000
        while (!condition()) {
            assert System.currentTimeMillis() < by: 'condition not met in time'
            sleep 50
        }
    }

    private Map record() {
        new JsonSlurper().parse(file("root/var/lib/wtibot/registrar/${AGENT}.json")) as Map
    }
    private List<String> lines(String name) { file(name).exists() ? file(name).readLines('UTF-8') : [] }
    private File file(String name) { dir.resolve(name).toFile() }
    private static void mode(File f, String perms) {
        Files.setPosixFilePermissions(f.toPath(), PosixFilePermissions.fromString(perms))
    }

    private void script(String fixture, String name) {
        def resource = getClass().getResource("fixtures/$fixture")
        assert resource : "missing fixture script $fixture"
        file(name).text = resource.getText('UTF-8')
        mode(file(name), 'rwx------')
    }
}
