package wti.ai.workflow

import groovy.json.JsonOutput
import groovy.json.JsonSlurper

class Fixtures {
    static Map input() {
        def pins = [generation: 2, outcomeRev: 3, expectedRef: 'refs/heads/sample', expectedHead: 'a' * 40]
        def contract = pins + [acceptanceIds: [[id: 'unit', proofKinds: ['test']], [id: 'review', proofKinds: ['check']]]]
        def admission = pins + [workerId: 'seat-1', runId: 'run', questId: 'example',
                turnId: '11111111-1111-4111-8111-111111111111', revision: 'b' * 40, snapshotSha256: 'c' * 64]
        [state: [questId: 'example', contract: contract, accepted: []],
         observed: [ref: pins.expectedRef, head: pins.expectedHead], admission: admission,
         evidence: [admission: admission.clone(), proof: pins + [receiptId: 'r1', acceptanceId: 'unit', proofKind: 'test']]]
    }

    static Map decode(String json) { new JsonSlurper().parseText(json) as Map }
    static String json(Object value) { JsonOutput.toJson(value) }
}
