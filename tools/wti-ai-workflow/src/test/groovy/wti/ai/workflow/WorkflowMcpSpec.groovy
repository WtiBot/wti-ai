package wti.ai.workflow

import spock.lang.Specification
import java.util.concurrent.TimeUnit

import static wti.ai.workflow.Fixtures.*
import static wti.ai.workflow.WorkflowValidation.Phase.*

class WorkflowMcpSpec extends Specification {
    def host = input()
    def phase = STARTED
    def seen = [] as Set
    int calls
    int serial
    boolean revoked
    boolean unavailable

    // Synthetic host behavior only. The production verifier belongs to the embedding application.
    SeatVerifier verifier = { String seat, SeatVerifier.Proof proof, String raw ->
        if (unavailable) throw new IllegalStateException('private detail')
        !revoked && seat == 'seat-1' && proof.signature() == 'fixture:' + raw && seen.add(proof.nonce())
    } as SeatVerifier
    WorkflowValidation.Lookup lookup = { seat, quest, attempt, receipt ->
        calls++
        assert seat == 'seat-1'
        def snapshot = host.clone()
        if (receipt == null) snapshot.remove('evidence')
        new WorkflowValidation.Context('a1', phase, json(snapshot))
    } as WorkflowValidation.Lookup
    def session = new WorkflowMcp('seat-1', verifier, lookup)

    private static String rpc(String method, Map params = [:]) {
        json([jsonrpc:'2.0', method:method, params:params, id:1])
    }

    private static String initialize() {
        rpc('initialize', [protocolVersion:'2025-06-18', capabilities:[:], clientInfo:[name:'fixture',version:'1']])
    }

    private static String ready() { json([jsonrpc:'2.0',method:'notifications/initialized']) }

    private SeatVerifier.Proof signed(String raw) {
        new SeatVerifier.Proof('seat-1', 'n' + (++serial), 'fixture:' + raw)
    }

    private Map send(String raw) {
        def reply = session.handle(raw, signed(raw))
        reply == null ? null : decode(reply)
    }

    private void connect() {
        assert send(initialize()).result.protocolVersion == '2025-06-18'
        assert send(ready()) == null
    }

    private static String command(String action, Map extra = [:]) {
        rpc('tools/call', [name:'workflow_validate', arguments:
                [action:action, questId:'example', attemptId:'a1', generation:2, outcomeRev:3] + extra])
    }

    private Map decision(String action, Map extra = [:]) {
        decode(send(command(action, extra)).result.content.first().text)
    }

    def 'lifecycle requires verified initialization and never treats notifications as tool calls'() {
        expect:
        send(rpc('tools/list')).error.code == -32002
        send(initialize()).result.protocolVersion == '2025-06-18'
        session.handle(ready(), null) == null
        send(rpc('tools/list')).error.code == -32002
        send(ready()) == null
        send(rpc('tools/list')).result.tools*.name == ['orchestration_status','workflow_validate']
        send(initialize()).error.code == -32600
        send(rpc('unknown')).error.code == -32601
        send(json([jsonrpc:'2.0', method:'tools/call', params:decode(command('Complete')).params])) == null
        calls == 0
    }

    def 'missing, mismatched, replayed and revoked proofs cannot reach the host'() {
        given:
        connect()
        def raw = command('Block', [reason:'waiting'])
        def proof = signed(raw)

        expect:
        [null, new SeatVerifier.Proof('other', 'n', 'fixture:' + raw),
         new SeatVerifier.Proof('seat-1', '', 'fixture:' + raw),
         new SeatVerifier.Proof('seat-1', 'n', ''), signed(command('Complete'))].every {
            decode(session.handle(raw, it)).error.code == -32001
        }
        calls == 0
        decode(session.handle(raw, proof)).result
        decode(session.handle(raw, proof)).error.code == -32001
        !proof.toString().contains('waiting')

        when:
        revoked = true

        then:
        send(raw).error.code == -32001

        when:
        unavailable = true
        def response = send(raw)

        then:
        response.error == [code:-32001, message:'Access denied']
        calls == 1
    }

    def 'only host-backed transitions validate and previews cannot persist proofs'() {
        given:
        connect()
        phase = READY

        expect:
        decision('Start').valid
        !decision('Evidence', [receiptId:'r1']).valid
        !decision('Block', [reason:'waiting']).valid
        !decision('Complete').valid

        when:
        phase = STARTED

        then:
        !decision('Start').valid
        decision('Evidence', [receiptId:'r1']) == [valid:true, status:'valid']
        decision('Complete') == [valid:false,status:'pending_evidence']
        decision('Block', [reason:'waiting']).valid
        host.state.accepted.empty

        when:
        host.state = decode(OutcomeV2.record(json(host))).state

        then:
        decision('Evidence', [receiptId:'r1']).status == 'already_recorded'
        !decision('Complete').valid

        when:
        host.evidence.proof += [receiptId:'r2', acceptanceId:'review', proofKind:'check']
        host.state = decode(OutcomeV2.record(json(host))).state

        then:
        decision('Complete').valid

        when:
        host.observed.head = 'e' * 40

        then:
        decision('Complete') == [valid:false,status:'quarantined_unexpected_head']

        when:
        host.observed.head = 'a' * 40
        phase = COMPLETE

        then:
        !decision('Block', [reason:'waiting']).valid
        !decision('Complete').valid
    }

    def 'worker arguments cannot set authority or omit required fields for #action #extra'() {
        given:
        connect()

        expect:
        send(command(action, extra)).error.code == -32602
        calls == 0

        where:
        action     | extra
        'Start'    | [seatId:'other']
        'Start'    | [generation:0]
        'Start'    | [outcomeRev:1.5]
        'Start'    | [outcomeRev:'3']
        'Start'    | [attemptId:'']
        'Start'    | [receiptId:'r1']
        'Evidence' | [:]
        'Evidence' | [receiptId:'r1',proof:[:]]
        'Evidence' | [receiptId:'r1',reason:'waiting']
        'Complete' | [accepted:[]]
        'Complete' | [status:'complete']
        'Block'    | [:]
        'Block'    | [reason:'  ']
        'Block'    | [reason:'x' * 1025]
        'SignOff'  | [:]
    }

    def 'bind each command to the current host admission, attempt and receipt'() {
        given:
        connect()

        expect:
        [[generation:1], [outcomeRev:1], [attemptId:'a2'], [questId:'other'], [receiptId:'r2']].every {
            send(command('Evidence', [receiptId:'r1'] + it)).error.code == -32001
        }

        when:
        host.evidence.proof.proofKind = 'other'

        then:
        !decision('Evidence', [receiptId:'r1']).valid

        when:
        host.admission.workerId = 'seat-2'

        then:
        send(command('Complete')).error.code == -32001
    }

    def 'unavailable host state cannot produce a decision or leak diagnostics'() {
        given:
        session = new WorkflowMcp('seat-1', verifier, { seat, quest, attempt, receipt ->
            if (quest == 'missing') return null
            if (quest == 'corrupt') return new WorkflowValidation.Context(attempt, STARTED, 'bad data')
            throw new IllegalStateException('detail')
        } as WorkflowValidation.Lookup)
        connect()

        expect:
        ['missing','corrupt','error'].every {
            send(command('Complete', [questId:it])).error == [code:-32001, message:'Workflow unavailable']
        }
    }

    def 'only a valid request can initialize a session and a rejected proof leaves it fresh'() {
        given:
        def frame = initialize()

        expect:
        decode(session.handle(frame, null)).error.code == -32001
        send(rpc('initialize', [protocolVersion:'2025-06-18'])).error.code == -32602
        send(json([jsonrpc:'2.0', id:1.2, method:'ping'])).error.code == -32600
        send(json([jsonrpc:'2.0', id:1, method:'ping', result:[:]])).error.code == -32600
        send('{"jsonrpc":"2.0","method":"pi\tng","id":1}').error.code == -32700
        send(frame.replace('2025-06-18','unknown')).result.protocolVersion == '2025-11-25'
        send(json([jsonrpc:'2.0',method:'notifications/initialized',params:[]])) == null
        send(rpc('tools/list')).error.code == -32002
        send(ready()) == null
        send(rpc('tools/list')).result.tools.size() == 2
        calls == 0
    }

    def 'malformed JSON value #value returns a parse error before proof consumption'() {
        given:
        def raw = '{"jsonrpc":"2.0","id":1,"method":"ping","params":{"x":' + value + '}}'

        expect:
        send(raw).error.code == -32700
        seen.empty

        where:
        value << ['TRUE', 'False', 'NULL', 'truE', /"can\'t"/]
    }

    def 'lowercase literals, numeric exponents and valid quoted text still parse'() {
        given:
        def values = /[true,false,null,1.5E+2,"TRUE","can't","backslash\\'","quoted \"NULL\""]/
        def raw = '{"jsonrpc":"2.0","id":1,"method":"ping","params":{"x":' + values + '}}'

        expect:
        send(raw).result == [:]
    }

    def 'blocked attempts and stale proof admissions cannot be advanced'() {
        given:
        connect()
        host.evidence.admission.runId = 'old'

        expect:
        decision('Evidence', [receiptId:'r1']) == [valid:false, status:'rejected_stale_admission']

        when:
        phase = BLOCKED

        then:
        !decision('Start').valid
        !decision('Evidence', [receiptId:'r1']).valid
        !decision('Complete').valid
        !decision('Block', [reason:'waiting']).valid
    }

    def 'the discovery process bounds bad frames, recovers and exposes no host operations'() {
        given:
        def java = new File(System.getProperty('java.home'), 'bin/java').path
        def builder = new ProcessBuilder(java, '-Xmx48m', '-cp', System.getProperty('workflow.runtimeClasspath'),
                'wti.ai.workflow.WorkflowCli')
        builder.environment().clear()
        def child = builder.start()

        when:
        child.outputStream.withWriter('UTF-8') { sink ->
            [initialize(), ready(), rpc('tools/list'), '{"bad"', 'x' * 17000,
             '{"jsonrpc":"2.0","method":"ping","method":"ping","id":2}',
             '[' * 26 + '0' + ']' * 26, '{"jsonrpc":"2.0","method":"ping","id":1e2147483647}',
             command('Block', [reason:'do not reflect']), rpc('ping')].each { sink.write(it + '\n') }
        }

        then:
        child.waitFor(8, TimeUnit.SECONDS)
        child.exitValue() == 0
        child.errorStream.text == ''
        def output = child.inputStream.getText('UTF-8')
        !output.contains('do not reflect')
        def replies = output.readLines().collect { decode(it) }
        replies.size() == 9
        replies[1].result.tools*.name == ['orchestration_status']
        replies[2..6].every { it.error.code == -32700 && it.id == null }
        replies[7].error.code == -32602
        replies[8] == [jsonrpc:'2.0',id:1,result:[:]]

        cleanup:
        child?.destroyForcibly()
    }
}
