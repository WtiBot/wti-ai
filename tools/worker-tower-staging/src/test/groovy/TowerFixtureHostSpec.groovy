import groovy.json.JsonSlurper
import spock.lang.Specification
import spock.lang.TempDir
import spock.lang.Unroll

import java.nio.file.Files
import java.nio.file.Path
import java.nio.file.attribute.PosixFilePermissions
import java.security.MessageDigest
import java.util.concurrent.TimeUnit

class TowerFixtureHostSpec extends Specification {
    @TempDir Path root
    File host
    File podman
    File state
    File runs
    String user
    final String worker = 'synthetic-worker'
    final String run = 'synthetic-worker-20261223t190000z-0123abcd'
    final String turn = '11111111-1111-4111-8111-111111111111'
    final String otherTurn = '22222222-2222-4222-8222-222222222222'
    final String rev = '9cd69075e0ecd2f0c9082d30a99a8bdd2205cd80'

    void setup() {
        user = ['id', '-un'].execute().text.trim()
        def uid = ['id', '-u'].execute().text.trim()
        state = root.resolve('state').toFile()
        runs = root.resolve('runs').toFile()
        assert state.mkdir() && runs.mkdir()
        Files.setPosixFilePermissions(state.toPath(), PosixFilePermissions.fromString('rwx------'))
        def lock = state.toPath().resolve('one.lock')
        Files.createFile(lock, PosixFilePermissions.asFileAttribute(PosixFilePermissions.fromString('rw-------')))
        def runtime = Files.createDirectories(root.resolve('runtime').resolve(uid))
        Files.setPosixFilePermissions(runtime, PosixFilePermissions.fromString('rwx------'))
        podman = root.resolve('podman').toFile()
        podman.text = '''#!/bin/bash
set -e
[[ "$*" == '--remote=false container exists -- wtibot-synthetic-worker-11111111' ]]
cd -- "$(dirname -- "$0")"
echo called >> probes
[[ -f forged ]] && cat forged
exit "$(cat podman-result)"
'''
        assert podman.setExecutable(true)
        root.resolve('podman-result').toFile().text = '1'
        host = root.resolve('host').toFile()
        host.text = new File('host').text
            .replace('state=/var/lib/wtibot/tower-staging-synthetic', "state='${state.path}'")
            .replace('runs=/var/lib/wtibot/runs', "runs='${runs.path}'")
            .replace('runtime=/usr/bin/podman', "runtime='${podman.path}'")
            .replace('runtime_base=/run/user', "runtime_base='${runtime.parent}'")
            .replace('expected_user=wti-bot', "expected_user='${user}'")
        assert host.setExecutable(true)
    }

    Map call(List<String> args, String input = '') {
        def process = new ProcessBuilder([host.path] + args).start()
        process.outputStream.withWriter('UTF-8') { it.write(input) }
        def out = new StringBuffer()
        def err = new StringBuffer()
        process.consumeProcessOutput(out, err)
        assert process.waitFor(12, TimeUnit.SECONDS)
        process.waitForProcessOutput()
        [rc: process.exitValue(), text: out.toString().trim()]
    }

    Map inspect() { new JsonSlurper().parse(new File(state, 'attempt.json')) as Map }

    String hash(String text) {
        MessageDigest.getInstance('SHA-256').digest(text.getBytes('UTF-8')).encodeHex().toString()
    }

    // Test-only contract mirroring PR #1's stated strict rule; not a substitute for check-in.
    static final Set<String> RECEIPT_KEYS = ['closed', 'exitCode', 'revision', 'runId', 'turnId', 'workerId'] as Set
    boolean strictReceipt(String out, int status) {
        def lines = out.readLines()
        if (lines.size() != 1) return false
        def v
        try { v = new JsonSlurper().parseText(lines[0]) } catch (ignored) { return false }
        v instanceof Map && v.keySet() == RECEIPT_KEYS && v.closed == true &&
            v.exitCode instanceof Integer && v.exitCode == status &&
            v.revision == rev && v.runId == run && v.turnId == turn && v.workerId == worker
    }

    String writtenSnapshot() {
        assert call(['revision', worker, run]) == [rc: 0, text: rev]
        def reply = call(['snapshot', worker, run, turn, rev])
        assert reply.rc == 0
        reply.text
    }

    void admit() {
        def raw = writtenSnapshot()
        assert call(['admit', worker, run, turn, rev, hash(raw)], raw).rc == 0
    }

    void transcript(String s = 'synthetic-add done result=42\n') {
        def path = new File(runs, "${run}.${turn}.log").toPath()
        Files.write(path, s.getBytes('UTF-8'))
        Files.setPosixFilePermissions(path, PosixFilePermissions.fromString('rw-------'))
    }

    def 'a scoped exact receipt advances once and closes only after Podman proves absence'() {
        given:
        def raw = writtenSnapshot()
        def snapshot = new JsonSlurper().parseText(raw)
        assert snapshot.assignments*.questId == ['synthetic-add']
        assert snapshot.messages.empty && snapshot.waitingOnMe.empty
        assert inspect().phase == 'reserved' && !inspect().containsKey('lastSeen')

        when:
        def ack = call(['admit', worker, run, turn, rev, hash(raw)], raw)
        def ackValue = new JsonSlurper().parseText(ack.text)

        then:
        ack.rc == 0
        ackValue == [admitted:true, workerId:worker, runId:run, turnId:turn, revision:rev, snapshotSha256:hash(raw)]
        inspect().phase == 'admitted'
        inspect().lastSeen instanceof Number
        call(['admit', worker, run, turn, rev, hash(raw)], raw).rc != 0
        call(['clock-out', worker, run, otherTurn, rev, '10']).rc != 0

        when:
        transcript()
        root.resolve('forged').toFile().text =
            """{"closed":true,"exitCode":0,"revision":"$rev","runId":"$run","turnId":"$turn","workerId":"$worker"}\n"""
        def close = call(['clock-out', worker, run, turn, rev, '10'])

        then:
        close.rc == 0
        strictReceipt(close.text, 10)
        !strictReceipt(close.text, 0)
        inspect().workerId == worker && inspect().runnerExit == 10
        inspect().phase == 'closed' && inspect().cleanup == 'confirmed'
        root.resolve('probes').toFile().readLines() == ['called']
        call(['revision', worker, run]).rc != 0
        with(call(['clock-out', worker, run, turn, rev, '10'])) { rc != 0 && text == '' }
    }

    def 'bad digest and foreign assignment cannot authorize'() {
        given:
        def raw = writtenSnapshot()
        def foreign = raw.replace('"synthetic-add"', '"foreign-task"')

        expect:
        call(['admit', worker, run, turn, rev, 'a' * 64], raw).rc != 0
        call(['admit', worker, run, turn, rev, hash(foreign)], foreign).rc != 0
        call(['revision', worker, run]).rc != 0
        inspect().phase == 'reserved'
        !inspect().containsKey('lastSeen')
    }

    @Unroll
    def 'cleanup remains unresolved for #scenario'() {
        given:
        admit()
        if (line != null) transcript(line)
        root.resolve('podman-result').toFile().text = podmanRc

        when:
        def r = call(['clock-out', worker, run, turn, rev, exitCode])

        then:
        r.rc != 0
        r.text == ''
        !strictReceipt(r.text, exitCode as int)
        inspect().phase == 'unresolved' && inspect().cleanup == 'unknown'
        call(['revision', worker, run]).rc != 0
        call(['clock-out', worker, run, turn, rev, '10']).rc != 0

        where:
        scenario              | line                            | podmanRc | exitCode
        'existing container'  | 'synthetic-add done result=42\n' | '0'      | '10'
        'Podman error'        | 'synthetic-add done result=42\n' | '125'    | '10'
        'missing output'      | null                            | '1'      | '10'
        'wrong output'        | 'synthetic-add done result=41\n' | '1'      | '10'
        'unknown runner'      | 'synthetic-add done result=42\n' | '1'      | '74'
    }
}
