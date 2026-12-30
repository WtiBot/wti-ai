package wti.ai.workflow

import spock.lang.Specification

import static wti.ai.workflow.Fixtures.*
import static wti.ai.workflow.WorkflowValidation.Phase.*

class WorkflowHostSpec extends Specification {
    private static final long TIME = 1700000000123L
    private static final Map ACTION = [questId: 'example', attemptId: 'a1', generation: 2, outcomeRev: 3]
    private final WorkflowHost host = Mock()
    private final SeatVerifier verifier = { seat, proof, raw ->
        seat == 'seat-1' && proof.signature() == 'signed:' + raw
    } as SeatVerifier
    private WorkflowMcp session = WorkflowMcp.withHost('seat-1', verifier, host)

    def setup() {
        initialize()
    }

    private void initialize() {
        assert send('initialize', [protocolVersion:'2025-11-25', capabilities:[:],
                                   clientInfo:[name:'fixture',version:'1']]).result
        assert send('notifications/initialized', [:], false) == null
    }

    private Map send(String method, Map params = [:], boolean request = true, boolean verified = true) {
        def frame = json([jsonrpc:'2.0', method:method, params:params] + (request ? [id:1] : [:]))
        def proof = new SeatVerifier.Proof('seat-1', 'synthetic', verified ? 'signed:' + frame : 'invalid')
        def response = session.handle(frame, proof)
        response == null ? null : decode(response)
    }

    private Map call(String name, Map args = [:]) {
        send('tools/call', [name:name, arguments:args])
    }

    private static Map report(Map reply) {
        decode(reply.result.content.first().text)
    }

    private static WorkflowValidation.Context snapshot(phase, Map data, boolean evidence = false) {
        if (!evidence) data.remove('evidence')
        new WorkflowValidation.Context('a1', phase, json(data))
    }

    def 'enabling the host is explicit even when the lookup implements both interfaces'() {
        given:
        def tools = send('tools/list').result.tools

        expect:
        tools*.name == ['orchestration_status','workflow_validate','workflow_apply','workflow_list_ready']
        tools[2].inputSchema == tools[1].inputSchema
        !tools[2].annotations.readOnlyHint
        tools[3].annotations.readOnlyHint

        when:
        session = new WorkflowMcp('seat-1', verifier, host)
        initialize()

        then:
        send('tools/list').result.tools*.name == ['orchestration_status','workflow_validate']
        call('workflow_apply', ACTION + [action:'Start']).error.code == -32602
        call('workflow_list_ready').error.code == -32602
        0 * host._
    }

    def 'verified #action uses the exact checked context and reports the confirmed host timestamp'() {
        given:
        def data = input()
        if (action == 'Complete') {
            data.state.accepted = [data.evidence.proof, data.evidence.proof +
                    [receiptId:'r2',acceptanceId:'review',proofKind:'check']]
        }
        def ctx = snapshot(phase, data, action == 'Evidence')
        def args = ACTION + [action:action] + extra

        when:
        def result = call('workflow_apply', args)

        then:
        1 * host.resolve('seat-1', 'example', 'a1', extra.receiptId) >> ctx
        then:
        1 * host.commit('seat-1', { command ->
            command.action().name() == action
            command.questId() == 'example'
            command.attemptId() == 'a1'
            command.generation() == 2
            command.outcomeRev() == 3
            command.receiptId() == extra.receiptId
            command.reason() == extra.reason
        }, { it.is(ctx) }) >> new WorkflowHost.Receipt(TIME)
        0 * host._
        report(result) == [valid:true, status:'valid', committed:true, lastActivityAt:TIME]

        where:
        action     | phase   | extra
        'Start'    | READY   | [:]
        'Block'    | STARTED | [reason:'waiting for input']
        'Evidence' | STARTED | [receiptId:'r1']
        'Complete' | STARTED | [:]
    }

    def 'applying the same verified receipt twice preserves the outcome and original activity'() {
        given:
        def data = input()
        def args = ACTION + [action:'Evidence', receiptId:'r1']
        long activity = TIME - 1
        host.resolve('seat-1', 'example', 'a1', 'r1') >> { snapshot(STARTED, data, true) }
        host.commit('seat-1', _, _) >> { seat, command, checked ->
            assert command.receiptId() == 'r1'
            assert command.outcomeRev() == data.state.contract.outcomeRev
            def decision = decode(OutcomeV2.record(checked.protectedInput()))
            if (decision.result == 'recorded') {
                data.state = decision.state
                activity++
            } else {
                assert decision.result == 'already_recorded'
            }
            new WorkflowHost.Receipt(activity)
        }

        when:
        def first = report(call('workflow_apply', args))
        def accepted = json(data.state)
        def retry = report(call('workflow_apply', args))

        then:
        first == [valid:true, status:'valid', committed:true, lastActivityAt:TIME]
        retry == [valid:true, status:'already_recorded', committed:true, lastActivityAt:TIME]
        json(data.state) == accepted
        data.state.contract.outcomeRev == ACTION.outcomeRev
        data.state.accepted*.receiptId == ['r1']
        activity == TIME
    }

    def 'invalid requests, caller-selected scope, notifications and denied proofs never reach the host'() {
        given:
        def args = [name:'workflow_apply', arguments:ACTION + [action:'Start']]

        when:
        def denied = send('tools/call', args, true, false)
        def notification = send('tools/call', args, false)
        def timestamp = call('workflow_apply', args.arguments + [lastActivityAt:TIME])
        def wrongSeat = call('workflow_list_ready', [seat:'other'])
        def deniedList = send('tools/call', [name:'workflow_list_ready'], true, false)

        then:
        denied.error.code == -32001
        deniedList.error.code == -32001
        notification == null
        timestamp.error.code == -32602
        wrongSeat.error.code == -32602
        0 * host._
    }

    def 'preview, pending proof, quarantine and stale admission cannot invoke commit'() {
        given:
        def moved = input()
        moved.observed.head = 'd' * 40
        def start = ACTION + [action:'Start']

        when:
        def valid = call('workflow_validate', start)
        def pending = call('workflow_apply', ACTION + [action:'Complete'])
        def quarantined = call('workflow_apply', start)
        def stale = call('workflow_apply', start + [generation:1])

        then:
        4 * host.resolve('seat-1','example','a1',null) >>> [snapshot(READY,input()), snapshot(STARTED,input()),
                                                            snapshot(READY,moved), snapshot(READY,input())]
        0 * host._
        report(valid) == [valid:true,status:'valid']
        report(pending) == [valid:false,status:'pending_evidence']
        report(quarantined) == [valid:false,status:'quarantined_unexpected_head']
        stale.error.code == -32001
    }

    def 'commit failure #failure never becomes a persistence claim or an automatic retry'() {
        when:
        def result = call('workflow_apply', ACTION + [action:'Start'])

        then:
        1 * host.resolve(*_) >> snapshot(READY,input())
        1 * host.commit(*_) >> {
            if (failure == 'throw') throw new IllegalStateException('host detail')
            failure == 'missing' ? null : new WorkflowHost.Receipt(-1)
        }
        0 * host._
        result == [jsonrpc:'2.0',id:1,error:[code:-32001,message:'Workflow unavailable']]

        where:
        failure << ['throw','missing','invalid timestamp']
    }

    def 'ready list projects only permitted item fields and preserves the host clock'() {
        when:
        def result = call('workflow_list_ready')

        then:
        1 * host.listReady('seat-1') >> [new WorkflowHost.ReadyItem('seat-1','example','a1',2,3,TIME)]
        0 * host._
        report(result) == [items:[ACTION + [lastActivityAt:TIME]], truncated:false]
    }

    def 'ready results preserve host order and report truncation for #count attempts'() {
        given:
        def rows = (0..<count).collect { new WorkflowHost.ReadyItem('seat-1','example','a' + it,2,3,TIME) }

        when:
        def result = report(call('workflow_list_ready'))

        then:
        1 * host.listReady('seat-1') >> rows
        result.items*.attemptId == rows.take(64).collect { it.attemptId() }
        result.truncated == truncated

        where:
        count | truncated
        0     | false
        64    | false
        65    | true
    }

    def 'a scope mismatch beyond the response limit still refuses the whole list'() {
        given:
        def rows = (0..<64).collect { new WorkflowHost.ReadyItem('seat-1','example','a' + it,2,3,TIME) }
        rows << new WorkflowHost.ReadyItem('other','hidden','a64',2,3,TIME)

        when:
        def result = call('workflow_list_ready')

        then:
        1 * host.listReady('seat-1') >> rows
        result == [jsonrpc:'2.0',id:1,error:[code:-32001,message:'Workflow unavailable']]
    }

    def 'a malformed or out-of-scope item fails the entire list'() {
        when:
        def result = call('workflow_list_ready')

        then:
        1 * host.listReady('seat-1') >> [new WorkflowHost.ReadyItem('seat-1','first','a1',2,3,TIME),
                                       new WorkflowHost.ReadyItem(seat,'hidden','a2',2,3,at)]
        0 * host._
        result == [jsonrpc:'2.0',id:1,error:[code:-32001,message:'Workflow unavailable']]

        where:
        seat     | at
        'other'  | TIME
        'seat-1' | -1L
    }
}
