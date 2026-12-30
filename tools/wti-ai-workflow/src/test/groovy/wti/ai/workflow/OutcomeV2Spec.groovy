package wti.ai.workflow

import spock.lang.Specification
import static wti.ai.workflow.Fixtures.*

class OutcomeV2Spec extends Specification {
    private static Map oracle(Map payload, String operation) {
        def directory = new File(OutcomeV2Spec.getResource('/outcome-v2.jq').toURI()).parent
        def process = new ProcessBuilder('jq', '-c', '-L', directory, 'include "outcome-v2"; ' + operation).start()
        process.outputStream.withWriter('UTF-8') { it.write(json(payload)) }
        def result = process.inputStream.getText('UTF-8')
        assert process.waitFor() == 0 : process.errorStream.text
        decode(result)
    }

    def 'protected transition agrees with the original outcome-v2 policy for #expected'() {
        given:
        def p = input()
        change(p)

        when:
        def result = decode(OutcomeV2.record(json(p)))

        then:
        result.result == expected
        result == oracle(p, 'record_outcome')
        if (expected != 'recorded') assert result.state == p.state

        where:
        expected                           | change
        'recorded'                         | { sample -> }
        'already_recorded'                 | { sample -> sample.state.accepted << sample.evidence.proof }
        'rejected_conflicting_receipt'     | { sample -> sample.state.accepted << sample.evidence.proof + [receiptId:'r0'] }
        'rejected_conflicting_receipt'     | { sample -> sample.state.accepted << sample.evidence.proof + [acceptanceId:'review', proofKind:'check'] }
        'rejected_wrong_pin'               | { sample -> sample.evidence.proof.expectedHead = 'd' * 40 }
        'rejected_wrong_criterion_or_kind' | { sample -> sample.evidence.proof.proofKind = 'check' }
        'rejected_stale_admission'         | { sample -> sample.evidence.admission.workerId = 'other' }
        'rejected_stale_admission'         | { sample -> sample.evidence.admission.snapshotSha256 = 'e' * 64 }
        'rejected_stale_admission'         | { sample -> sample.evidence.proof.generation = 1 }
        'quarantined_unexpected_head'      | { sample -> sample.observed.head = 'f' * 40 }
    }

    def 'earlier accepted evidence survives handoff and a changed branch quarantines the result'() {
        given:
        def p = input()
        p.state.accepted << p.evidence.proof + [generation:1, receiptId:'r0', acceptanceId:'review', proofKind:'check']
        def result = decode(OutcomeV2.record(json(p)))
        def check = [state:result.state, observed:p.observed]

        expect:
        result.parentStatus == 'complete'
        result == oracle(p, 'record_outcome')
        decode(OutcomeV2.reconcile(json(check))) == oracle(check, 'reconcile_outcome')

        when:
        check.observed.ref = 'refs/heads/changed'

        then:
        decode(OutcomeV2.reconcile(json(check))) == oracle(check, 'reconcile_outcome')
        decode(OutcomeV2.reconcile(json(check))).parentStatus == 'quarantined'
    }

    def 'malformed protected data fails closed (#caseName)'() {
        given:
        def p = input()
        change(p)

        when:
        OutcomeV2.record(json(p))

        then:
        thrown(IllegalArgumentException)

        where:
        caseName          | change
        'empty criteria'  | { sample -> sample.state.contract.acceptanceIds = [] }
        'duplicate kind'  | { sample -> sample.state.contract.acceptanceIds[0].proofKinds << 'test' }
        'duplicate id'    | { sample -> sample.state.contract.acceptanceIds[1].id = 'unit' }
        'wrong type'      | { sample -> sample.evidence.proof.generation = '2' }
        'unbounded'       | { sample -> sample.admission.generation = 2147483648L }
        'zero sha'        | { sample -> sample.observed.head = '0' * 40 }
        'ref'             | { sample -> sample.observed.ref = 'refs/heads/x.lock' }
        'extra field'     | { sample -> sample.evidence.actor = 'fake' }
        'malformed id'    | { sample -> sample.admission.workerId = 'seat-1\n' }
        'future receipt'  | { sample -> sample.state.accepted << sample.evidence.proof + [generation:3] }
        'partial receipt' | { sample -> sample.state.accepted << [:] }
    }
}
