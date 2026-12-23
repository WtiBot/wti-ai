import groovy.json.JsonOutput
import groovy.json.JsonSlurper
import spock.lang.Specification
import spock.lang.TempDir
import spock.lang.Unroll

import java.nio.file.Path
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
}
