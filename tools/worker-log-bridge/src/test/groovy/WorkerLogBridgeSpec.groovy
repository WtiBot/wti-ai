import groovy.json.JsonOutput
import groovy.json.JsonSlurper
import spock.lang.Specification
import spock.lang.TempDir
import spock.lang.Unroll

import java.nio.file.Path
import java.security.MessageDigest
import java.util.concurrent.TimeUnit

class WorkerLogBridgeSpec extends Specification {
    @TempDir Path scratch
    File binding
    File reporter
    File fixture
    File entry = new File(System.getProperty('bridge.dir', '.'), 'emit').canonicalFile
    Map target = [boardKind: 'engineering', boardId: 'fixture-engineering', logId: 'fixture-log',
                  workerId: 'worker-1', enrollmentId: '11111111-1111-4111-8111-111111111111']
    Map receipt = target + [action: 'admission', confirmed: true,
        runId: '22222222-2222-4222-8222-222222222222', turnId: '33333333-3333-4333-8333-333333333333',
        revision: '17', snapshotSha256: 'a' * 64, exitCode: null, cleanup: null]

    String nativeRun = 'worker-1-20261223t141502z-0a1b2c3d'

    String expectedOp(Map r, String state) {
        // Mirrors the unchanged emit key: compact JSON array of plain ASCII fields, SHA-256, v8-shaped UUID.
        def key = '[' + ['wti-ai/dispatcher-log/v1', r.boardId, r.logId, r.workerId, r.enrollmentId,
                         r.runId, r.turnId, state].collect { '"' + it + '"' }.join(',') + ']'
        def d = MessageDigest.getInstance('SHA-256').digest(key.getBytes('UTF-8')).encodeHex().toString()
        "${d[0..7]}-${d[8..11]}-8${d[13..15]}-8${d[17..19]}-${d[20..31]}".toString()
    }

    void setup() {
        binding = scratch.resolve('binding.json').toFile()
        binding.text = JsonOutput.toJson(target)
        fixture = scratch.resolve('mode').toFile()
        fixture.text = 'ok'
        reporter = scratch.resolve('reporter').toFile()
        reporter.text = '''#!/usr/bin/env bash
set -euo pipefail
[[ ! -v WORKER_TEST_SECRET && ! -e /proc/$$/fd/9 ]]
cd -- "$(dirname -- "$0")"
printf x >> calls
mode=$(cat mode)
[[ $mode != fail ]] || { echo raw-stderr-do-not-expose >&2; exit 1; }
read -r init; read -r notify; read -r call
! read -r extra
jq -e '.id==1 and .method=="initialize" and .params.protocolVersion=="2024-11-05"' <<<"$init" >/dev/null
jq -e 'keys==["jsonrpc","method"] and .method=="notifications/initialized"' <<<"$notify" >/dev/null
jq -e '.id==2 and .method=="tools/call" and .params.name=="record_log_report"
       and (.params.arguments|keys)==["operationId","text"]' <<<"$call" >/dev/null
op=$(jq -er '.params.arguments.operationId' <<<"$call")
if [[ -e row-$op ]]; then
  [[ $(cat "row-$op") == "$call" ]]
else
  printf '%s\n' "$call" > "row-$op"
fi
[[ $mode != lost ]] || exit 0
[[ $mode != wrong ]] || op=44444444-4444-4444-8444-444444444444
printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2024-11-05"}}'
jq -cn --arg op "$op" --arg mode "$mode" '{jsonrpc:"2.0",id:2,result:{isError:false,content:[{type:"text",text:({operationId:$op,revision:(if $mode=="bad-revision" then 1 else "1" end),result:"recorded"}|tojson)}]}}'
if [[ $mode == extra ]]; then echo '{"ignored":true}'; fi
'''
        assert reporter.setExecutable(true)
    }

    Map invoke(Map input) {
        def p = new ProcessBuilder('bash', '-c',
            'exec 9</dev/null; exec "$@"', 'probe', entry.path, binding.path, reporter.path)
        p.environment().put('WORKER_TEST_SECRET', 'do-not-inherit')
        def child = p.start()
        child.outputStream.withWriter('UTF-8') { it.write(JsonOutput.toJson(input)) }
        def out = new StringBuffer()
        def err = new StringBuffer()
        child.consumeProcessOutput(out, err)
        assert child.waitFor(25, TimeUnit.SECONDS)
        child.waitForProcessOutput()
        [status: child.exitValue(), stdout: out.toString().trim(), stderr: err.toString().trim()]
    }

    List rows() {
        scratch.toFile().listFiles().findAll { it.name.startsWith('row-') }
            .collect { new JsonSlurper().parse(it).params.arguments }
    }

    Map closeReceipt(Map overrides = [:]) {
        receipt + [action: 'clock-out', snapshotSha256: null, exitCode: 0, cleanup: 'confirmed'] + overrides
    }

    def 'fixed target can record enrollment, scoped admission, and verified closure separately'() {
        when:
        def enroll = invoke(receipt + [action: 'enroll', runId: null, turnId: null, revision: null, snapshotSha256: null])
        def admit = invoke(receipt)
        def close = invoke(closeReceipt([exitCode: 10]))

        then:
        [enroll.status, admit.status, close.status] == [0, 0, 0]
        rows().size() == 3
        rows().every { it.text.startsWith('Bot(Dispatcher): ') }
        rows().any { it.text.contains('enrolled worker=worker-1') && !it.text.contains(' turn=') }
        rows().any { it.text.contains('admitted worker=worker-1') && it.text.contains("turn=${receipt.turnId}") }
        rows().any { it.text.contains('clocked-out worker=worker-1') && it.text.endsWith('workerExit=10') }
    }

    def 'same receipt replays exact UUID and text even after lost acknowledgement'() {
        when:
        fixture.text = 'lost'
        def lost = invoke(receipt)
        fixture.text = 'ok'
        def firstAck = invoke(receipt)
        def replay = invoke(receipt)

        then:
        lost.status == 75
        firstAck == replay
        firstAck.status == 0
        firstAck.stdout == 'recorded ' + rows()[0].operationId
        lost.stderr.endsWith(rows()[0].operationId)
        rows().size() == 1
        scratch.resolve('calls').toFile().text == 'xxx'
    }

    @Unroll
    def 'refuses #reason before invoking the reporter'() {
        expect:
        invoke(receipt + replacement).status == 64
        !scratch.resolve('calls').toFile().exists()

        where:
        reason                  | replacement
        'Personal board kind'   | [boardKind: 'personal']
        'another board'         | [boardId: 'other']
        'another log'           | [logId: 'other']
        'another worker'        | [workerId: 'other']
        'unknown enrollment'    | [enrollmentId: '44444444-4444-4444-8444-444444444444']
        'worker free text'      | [text: 'payload']
        'unconfirmed admission' | [confirmed: false]
        'missing snapshot'      | [snapshotSha256: null]
        'malformed turn'        | [turnId: 'fake']
        'unsupported expel'     | [action: 'expel']
        'failed clockout evidence with asserted clean outcome' | [action: 'clock-out', cleanup: 'confirmed', exitCode: 74, snapshotSha256: null]
    }

    def 'cleanup unknown or close unconfirmed reports unresolved, not clocked out'() {
        expect:
        invoke(closeReceipt([cleanup: 'unknown', exitCode: 74])).status == 0
        invoke(closeReceipt([confirmed: false, exitCode: 76])).status == 0
        rows().size() == 1
        rows()[0].text.contains('unresolved')
        !rows()[0].text.contains('clocked-out')
        invoke(closeReceipt()).status == 0
        rows().size() == 2
    }

    @Unroll
    def 'fails without raw output if reporter mode is #mode'() {
        given:
        fixture.text = mode

        expect:
        def result = invoke(receipt)
        result.status == 75
        result.stdout == ''
        result.stderr ==~ /reporter not confirmed: [a-f0-9-]{36}/

        where:
        mode << ['fail', 'wrong', 'extra', 'bad-revision']
    }

    def 'stock launcher run ID is accepted for the bound worker; UUID operation key is unchanged'() {
        when:
        def uuidAdmit = invoke(receipt)
        def stockAdmit = invoke(receipt + [runId: nativeRun])
        def stockClose = invoke(closeReceipt([runId: nativeRun]))

        then:
        uuidAdmit.status == 0
        uuidAdmit.stdout == 'recorded ' + expectedOp(receipt, 'admitted')
        stockAdmit.status == 0
        stockAdmit.stdout == 'recorded ' + expectedOp(receipt + [runId: nativeRun], 'admitted')
        stockAdmit.stdout != uuidAdmit.stdout
        stockClose.status == 0
        rows().size() == 3
        rows().count { it.text.contains(" run=${nativeRun} turn=${receipt.turnId} ") } == 2
    }

    def 'stock launcher run ID replays exact operation and text after lost acknowledgement'() {
        given:
        def stock = receipt + [runId: nativeRun]

        when:
        fixture.text = 'lost'
        def lost = invoke(stock)
        fixture.text = 'ok'
        def firstAck = invoke(stock)
        def replay = invoke(stock)

        then:
        lost.status == 75
        lost.stderr == 'reporter not confirmed: ' + expectedOp(stock, 'admitted')
        firstAck.status == 0
        firstAck == replay
        firstAck.stdout == 'recorded ' + expectedOp(stock, 'admitted')
        rows().size() == 1
        rows()[0].operationId == expectedOp(stock, 'admitted')
        rows()[0].text.contains(" run=${nativeRun} ")
        scratch.resolve('calls').toFile().text == 'xxx'
    }

    @Unroll
    def 'refuses run ID with #reason before invoking the reporter'() {
        expect:
        invoke(receipt + [runId: runId]).status == 64
        !scratch.resolve('calls').toFile().exists()

        where:
        reason                       | runId
        'another worker prefix'      | 'worker-2-20261223t141502z-0a1b2c3d'
        'bound worker not at start'  | 'x-worker-1-20261223t141502z-0a1b2c3d'
        'truncated worker prefix'    | 'worker-20261223t141502z-0a1b2c3d'
        'extended worker prefix'     | 'worker-1-1-20261223t141502z-0a1b2c3d'
        'no worker prefix'           | '20261223t141502z-0a1b2c3d'
        'worker-prefixed UUID'       | 'worker-1-22222222-2222-4222-8222-222222222222'
        'uppercase separators'       | 'worker-1-20261223T141502Z-0a1b2c3d'
        'uppercase hex'              | 'worker-1-20261223t141502z-0A1B2C3D'
        'short hex'                  | 'worker-1-20261223t141502z-0a1b2c3'
        'long hex'                   | 'worker-1-20261223t141502z-0a1b2c3d4'
        'trailing text'              | 'worker-1-20261223t141502z-0a1b2c3d-x'
        'trailing newline'           | 'worker-1-20261223t141502z-0a1b2c3d\n'
        'leading newline'            | '\nworker-1-20261223t141502z-0a1b2c3d'
        'embedded newline'           | 'worker-1-20261223t141502z\n-0a1b2c3d'
        'trailing space'             | 'worker-1-20261223t141502z-0a1b2c3d '
        'impossible month'           | 'worker-1-20261323t141502z-0a1b2c3d'
        'impossible hour'            | 'worker-1-20261223t241502z-0a1b2c3d'
        'missing time'               | 'worker-1-20261223-0a1b2c3d'
        'empty string'               | ''
        'non-string'                 | 20261223
    }

    private Map admittedSynthetic() {
        binding.text = JsonOutput.toJson(target + [workerId: 'synthetic-worker'])
        receipt + [workerId: 'synthetic-worker', runId: 'synthetic-worker-20261223t141502z-0a1b2c3d']
    }

    private Map observeProgress(Map admit, Map overrides = [:]) {
        def admission = scratch.resolve('verified-admission.json').toFile()
        admission.text = JsonOutput.toJson(admit)
        def observation = [type: 'synthetic.progress', workerId: admit.workerId, questId: 'synthetic-add',
            runId: admit.runId, turnId: admit.turnId, step: 1] + overrides
        def child = new ProcessBuilder(new File(entry.parentFile, 'synthetic-progress-receipt').path,
            admission.path).start()
        child.outputStream.withWriter('UTF-8') { it.write(JsonOutput.toJson(observation)) }
        def out = new StringBuffer()
        def err = new StringBuffer()
        child.consumeProcessOutput(out, err)
        assert child.waitFor(25, TimeUnit.SECONDS)
        child.waitForProcessOutput()
        [status: child.exitValue(), stdout: out.toString().trim(), stderr: err.toString().trim()]
    }

    def 'one fixed observed progress signal is reported before closure and duplicate replay adds no row'() {
        given:
        def admit = admittedSynthetic()
        def observation = observeProgress(admit)
        assert observation.status == 0
        def progress = new JsonSlurper().parseText(observation.stdout) as Map
        assert progress == (admit + [action: 'synthetic.progress'])

        when:
        def admission = invoke(admit)
        def report = invoke(progress)
        def beforeClose = rows()
        def repeated = invoke(progress)
        def close = invoke(admit + [action: 'clock-out', snapshotSha256: null, exitCode: 10, cleanup: 'confirmed'])

        then:
        [admission.status, report.status, close.status] == [0, 0, 0]
        repeated == report
        beforeClose.size() == 2
        beforeClose.any { it.text.contains('progress worker=synthetic-worker') &&
            it.text.endsWith(' step=synthetic-add subtotal=39') }
        !beforeClose.any { it.text.contains('clocked-out') }
        rows().size() == 3
        rows().count { it.text.contains(' step=synthetic-add subtotal=39') } == 1
        rows()*.operationId.toSet().size() == 3
    }

    @Unroll
    def 'observation join refuses mismatched or untrusted progress fields #overrides'() {
        when:
        def result = observeProgress(admittedSynthetic(), overrides)

        then:
        result.status == 64
        result.stdout.empty
        !result.stderr.contains('not-a-log-line')

        where:
        overrides << [[turnId: '22222222-2222-4222-8222-222222222222'],
                      [runId: 'synthetic-worker-20261223t141502z-ffffffff'],
                      [workerId: 'some-other-worker'], [questId: 'other'], [step: 2],
                      [type: 'worker.message'], [text: 'not-a-log-line']]
    }

    @Unroll
    def 'bridge refuses a progress report that is not explicitly scoped #overrides'() {
        expect:
        invoke(receipt + [action: 'synthetic.progress'] + overrides).status == 64
        rows().empty

        where:
        overrides << [[:], [confirmed: false], [cleanup: 'confirmed'],
                      [exitCode: 10], [snapshotSha256: null]]
    }
}
