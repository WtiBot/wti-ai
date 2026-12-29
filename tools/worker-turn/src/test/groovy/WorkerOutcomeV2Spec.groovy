/* SPDX-License-Identifier: EPL-2.0 */
import groovy.json.JsonOutput
import groovy.json.JsonSlurper
import spock.lang.Specification
import spock.lang.TempDir

import java.nio.file.Files
import java.nio.file.Path
import java.nio.file.attribute.PosixFilePermissions
import java.time.Instant
import java.util.concurrent.TimeUnit

class WorkerOutcomeV2Spec extends Specification {
    @TempDir Path dir
    static final String WORKER = 'worker-one'
    static final String RUN = 'run-fixture'
    static final String REVISION = 'a' * 40
    static final String HEAD = 'b' * 40
    static final String OTHER_HEAD = 'c' * 40
    static final String REF = 'refs/heads/sys/date-schedule'
    static final String QUEST = 'schedule'
    static final String TURN_1 = '41000000-0000-4000-8000-000000000001'
    static final String TURN_2 = '41000000-0000-4000-8000-000000000002'

    def setup() {
        file('module-dir').text = new File('.').absolutePath + '\n'
        script('fixture', getClass().getResource('/outcome-host-fixture.sh').text)
        script('host', '''
#!/bin/bash
set -eu
d=$(dirname -- "$0")
if [[ $1 == admit ]]; then printf '%s\\n' "$4" >> "$d/attempts"; fi
if [[ $1 == record-outcome && -f "$d/drop-reply" ]]; then
    "$d/fixture" "$@" >/dev/null
    exit 75
fi
exec "$d/fixture" "$@"
'''.trim())
        script('runner', '#!/bin/bash\ncat > "$(dirname "$0")/runner-input"\n')
        store('state', [questId: QUEST, contract: contract(1), accepted: []])
        store('observed', [ref: REF, head: HEAD])
        snapshot(TURN_1)
    }

    def 'real check-in and host preserve desktop acceptance across reassignment but need an independently verified phone receipt'() {
        given:
        def first = launch(TURN_1)

        expect:
        first.code == 0
        read('runner-input').assignments[0].outcome == contract(1)
        file('closed').text.trim() == '0'
        read('state').accepted.empty  // a green clock-out does not complete anything

        when:
        receipt('desktop-receipt', 'desktop', 'visible-desktop')
        def desktop = record('desktop-receipt')
        def replay = record('desktop-receipt')
        receipt('previous-turn', 'phone', 'signed-device')
        def next = read('state')
        next.contract.generation = 2
        store('state', next)
        snapshot(TURN_2)
        def second = launch(TURN_2)
        def stale = record('previous-turn')
        receipt('phone-receipt', 'phone', 'signed-device')
        def phone = record('phone-receipt')

        then:
        desktop.result == 'recorded'
        desktop.parentStatus == 'partial'
        desktop.pending == ['phone']
        replay.result == 'already_recorded'
        replay.state == desktop.state
        second.code == 0
        stale.result == 'rejected_stale_admission'
        stale.pending == ['phone']
        phone.result == 'recorded'
        phone.parentStatus == 'complete'
        phone.pending.empty
        read('state').accepted*.receiptId == ['desktop-receipt', 'phone-receipt']
    }

    def 'rejects #fault without changing persistent outcome state'() {
        given:
        assert launch(TURN_1).code == 0
        def before = file('state').bytes
        def evidence = receipt('tested', 'phone', 'signed-device')
        switch (fault) {
            case 'desktop proof for phone': evidence.proof.proofKind = 'visible-desktop'; break
            case 'wrong criterion': evidence.proof.acceptanceId = 'other'; break
            case 'wrong revision': evidence.proof.outcomeRev = 6; break
            case 'wrong head': evidence.proof.expectedHead = OTHER_HEAD; break
            case 'wrong ref': evidence.proof.expectedRef = 'refs/heads/other'; break
            case 'stale generation': evidence.proof.generation = 2; break
            case 'other admitted worker': evidence.admission.workerId = 'worker-other'; break
            case 'other run': evidence.admission.runId = 'another'; break
            case 'wrong admission revision': evidence.admission.revision = OTHER_HEAD; break
            case 'wrong snapshot digest': evidence.admission.snapshotSha256 = '0' * 64; break
            case 'other quest': evidence.admission.questId = 'child'; break
            case 'wrong turn': evidence.admission.turnId = TURN_2; break
        }
        store('receipt-tested', evidence)

        when:
        def r = record('tested')

        then:
        r.result == expected
        r.parentStatus == 'partial'
        file('state').bytes == before

        where:
        fault                     | expected
        'desktop proof for phone' | 'rejected_wrong_criterion_or_kind'
        'wrong criterion'         | 'rejected_wrong_criterion_or_kind'
        'wrong revision'          | 'rejected_wrong_pin'
        'wrong head'              | 'rejected_wrong_pin'
        'wrong ref'               | 'rejected_wrong_pin'
        'stale generation'        | 'rejected_stale_admission'
        'other admitted worker'   | 'rejected_stale_admission'
        'other run'               | 'rejected_stale_admission'
        'wrong admission revision' | 'rejected_stale_admission'
        'wrong snapshot digest'   | 'rejected_stale_admission'
        'other quest'             | 'rejected_stale_admission'
        'wrong turn'              | 'rejected_stale_admission'
    }

    def 'a pushed head the worker never reported is quarantined before a successor can run'() {
        given:
        assert launch(TURN_1).code == 0
        file('runner-input').delete()
        def before = file('state').bytes
        store('observed', [ref: REF, head: OTHER_HEAD])
        snapshot(TURN_2)

        when:
        def quarantine = new JsonSlurper().parseText(exec([host, 'reconcile']).output)
        def second = launch(TURN_2)

        then:
        quarantine.result == 'quarantined_unexpected_head'
        quarantine.parentStatus == 'quarantined'
        quarantine.state.contract.expectedHead == HEAD
        quarantine.observed.head == OTHER_HEAD
        second.code == 75
        second.output.contains('check-in unavailable')
        !file('runner-input').exists()
        file('state').bytes == before
        read('admitted').turnId == TURN_1
    }

    def 'v2 is an exact operator opt-in and rejects #fault before admission'() {
        given:
        def s = read('snapshot')
        switch (fault) {
            case 'legacy downgrade': s.version = 1; s.assignments[0].remove('outcome'); break
            case 'duplicate acceptance ID': s.assignments[0].outcome.acceptanceIds << s.assignments[0].outcome.acceptanceIds[0]; break
            case 'missing generation': s.assignments[0].outcome.remove('generation'); break
            case 'unsafe ref': s.assignments[0].outcome.expectedRef = 'refs/heads/a/../b'; break
            case 'empty proof kinds': s.assignments[0].outcome.acceptanceIds[0].proofKinds = []; break
            case 'extra outcome field': s.assignments[0].outcome.done = true; break
        }
        store('snapshot', s)

        when:
        def r = launch(TURN_1, enabled)

        then:
        r.code == 75
        !file('attempts').exists()
        !file('admitted').exists()
        !file('runner-input').exists()

        where:
        fault                     | enabled
        'not opted in'            | false
        'legacy downgrade'        | true
        'duplicate acceptance ID' | true
        'missing generation'      | true
        'unsafe ref'              | true
        'empty proof kinds'       | true
        'extra outcome field'     | true
    }

    def 'v2 stops #fault before even attempting admission'() {
        given:
        def s = read('snapshot')
        switch (fault) {
            case 'zero revision':
                s.revision = '0' * 40
                break
            case 'quest ID ending in LF':
                s.assignments[0].questId = QUEST + '\n'
                break
            case 'array as waiting quest ID':
                s.waitingOnMe = [[questId: [QUEST], ownerId: WORKER, waitingAgentId: 'another']]
                break
            case 'empty array as waiting quest ID':
                s.waitingOnMe = [[questId: [], ownerId: WORKER, waitingAgentId: 'another']]
                break
            case 'unassigned waiting quest ID':
                s.waitingOnMe = [[questId: 'sched', ownerId: WORKER, waitingAgentId: 'another']]
                break
            case 'waiting agent ID ending in LF':
                s.waitingOnMe = [[questId: QUEST, ownerId: WORKER, waitingAgentId: 'another\n']]
                break
            case 'message ID ending in LF':
                s.messages = [[id: 'msg-1\n', recipientId: WORKER, body: 'a message']]
                break
        }
        store('snapshot', s)

        when:
        def turn = launch(TURN_1, true, s.revision)

        then:
        verifyAll {
            !file('attempts').exists()
            !file('admitted').exists()
            !file('runner-input').exists()
            !file('closed').exists()
            turn.code == 75
            turn.output.contains('check-in stale, incomplete, or out of scope')
        }

        where:
        fault << ['zero revision', 'quest ID ending in LF', 'array as waiting quest ID',
                  'empty array as waiting quest ID', 'unassigned waiting quest ID',
                  'waiting agent ID ending in LF', 'message ID ending in LF']
    }

    def 'v2 forwards a valid exact scalar waiting quest and the original snapshot bytes'() {
        given:
        def s = read('snapshot')
        s.waitingOnMe = [[questId: QUEST, ownerId: WORKER, waitingAgentId: 'another']]
        store('snapshot', s)

        when:
        def turn = launch(TURN_1)

        then:
        turn.code == 0
        file('attempts').text.trim() == TURN_1
        read('admitted').questId == QUEST
        read('runner-input').waitingOnMe == s.waitingOnMe
        file('runner-input').text == file('snapshot').text + '\n'
        file('closed').text.trim() == '0'
    }

    def 'an outcome reply lost after persistence survives fresh host invocations and exact replay'() {
        given:
        assert launch(TURN_1).code == 0
        receipt('desk', 'desktop', 'visible-desktop')
        file('drop-reply').createNewFile()

        when:
        def lost = exec([host, 'record-outcome', 'desk'])
        assert file('drop-reply').delete()
        def recovered = new JsonSlurper().parseText(exec([host, 'reconcile']).output)
        def retry = record('desk')

        then:
        lost.code == 75
        lost.output.empty
        recovered.result == 'matched'
        recovered.parentStatus == 'partial'
        recovered.pending == ['phone']
        retry.result == 'already_recorded'
        retry.state == recovered.state
        read('state').accepted*.receiptId == ['desk']
    }

    def 'the second proof cannot reuse #conflict'() {
        given:
        assert launch(TURN_1).code == 0
        receipt('desk', 'desktop', 'visible-desktop')
        assert record('desk').result == 'recorded'
        def before = file('state').bytes
        receipt(id, criterion, kind)

        when:
        def rejected = record(id)

        then:
        rejected.result == 'rejected_conflicting_receipt'
        rejected.pending == ['phone']
        rejected.parentStatus == 'partial'
        file('state').bytes == before

        where:
        conflict       | id      | criterion | kind
        'receipt ID'   | 'desk'  | 'phone'   | 'signed-device'
        'criterion ID' | 'other' | 'desktop' | 'visible-desktop'
    }

    def 'a changed ref at the same head quarantines an otherwise complete outcome'() {
        given:
        assert launch(TURN_1).code == 0
        receipt('desk', 'desktop', 'visible-desktop')
        assert record('desk').result == 'recorded'
        receipt('phone', 'phone', 'signed-device')
        assert record('phone').parentStatus == 'complete'
        def before = file('state').bytes
        store('observed', [ref: 'refs/heads/other', head: HEAD])

        when:
        def recovered = new JsonSlurper().parseText(exec([host, 'reconcile']).output)
        def retry = record('phone')

        then:
        [recovered, retry].every {
            it.result == 'quarantined_unexpected_head' && it.parentStatus == 'quarantined'
        }
        file('state').bytes == before
    }

    def 'a fresh host reads a partial result after the proof process dies between commit and reply'() {
        given:
        def next = read('state')
        next.contract.acceptanceIds << [id: 'progress', proofKinds: ['concurrent-update']]
        store('state', next)
        snapshot(TURN_1)
        assert launch(TURN_1).code == 0
        receipt('desktop', 'desktop', 'visible-desktop')

        // Only the disposable fixture gains a pause. The tested policy and adapter stay intact.
        def commit = 'mv -- "$temp" "$d/state"'
        def original = file('fixture').text
        assert original.count(commit) == 1
        script('paused-host', original.replace(commit, commit + '''
            printf 'committed' > "$d/committed"
            read -r resume
        '''))
        def child = new ProcessBuilder(file('paused-host').path, 'record-outcome', 'desktop').start()

        when:
        new spock.util.concurrent.PollingConditions(timeout: 5, delay: 0.05).eventually {
            assert file('committed').exists()
        }
        assert child.isAlive()
        child.destroyForcibly()
        assert child.waitFor(5, TimeUnit.SECONDS)
        def fresh = new JsonSlurper().parseText(exec([host, 'reconcile']).output)
        def replay = record('desktop')
        def reassigned = read('state')
        reassigned.contract.generation = 2
        store('state', reassigned)
        snapshot(TURN_2)
        def successor = launch(TURN_2)
        def resumed = new JsonSlurper().parseText(exec([host, 'reconcile']).output)
        def stale = record('desktop')

        then:
        child.exitValue() != 0
        successor.code == 0
        replay.result == 'already_recorded'
        stale.result == 'rejected_stale_admission'
        [fresh, replay, resumed, stale].every {
            it.parentStatus == 'partial' && it.pending == ['phone', 'progress'] &&
                it.state.accepted*.receiptId == ['desktop']
        }
        read('state').accepted*.receiptId == ['desktop']

        cleanup:
        if (child?.isAlive()) child.destroyForcibly()
    }

    private Map contract(int gen) {
        [outcomeRev: 7, generation: gen, expectedRef: REF, expectedHead: HEAD,
         acceptanceIds: [[id: 'desktop', proofKinds: ['visible-desktop']],
                         [id: 'phone', proofKinds: ['signed-device']]]]
    }

    private void snapshot(String turn) {
        store('snapshot', [version: 2, workerId: WORKER, runId: RUN, turnId: turn, revision: REVISION,
            checkedAt: Instant.now().epochSecond, messages: [], waitingOnMe: [],
            assignments: [[questId: QUEST, ownerId: WORKER, summary: 'date scheduling', state: 'ready',
                           outcome: read('state').contract]]])
    }

    private Map receipt(String receiptId, String criterion, String kind) {
        def admitted = read('admitted')
        def evidence = [admission: admitted, proof: [acceptanceId: criterion, proofKind: kind, receiptId: receiptId,
             outcomeRev: 7, generation: admitted.generation, expectedRef: REF, expectedHead: HEAD]]
        store('receipt-' + receiptId, evidence)
        evidence
    }

    private Map record(String receiptId) {
        def r = exec([host, 'record-outcome', receiptId])
        assert r.code == 0 : r.output
        new JsonSlurper().parseText(r.output) as Map
    }

    private Map launch(String turn, boolean enabled = true, String revision = REVISION) {
        List argv = [new File('check-in').absolutePath, host, file('runner').path, '-',
                     WORKER, RUN, turn, revision, '30', '5']
        if (enabled) argv << '--outcome-v2'
        exec(argv)
    }

    private static Map exec(List args) {
        def process = new ProcessBuilder(args).redirectErrorStream(true).start()
        assert process.waitFor(12, TimeUnit.SECONDS)
        [code: process.exitValue(), output: process.inputStream.getText('UTF-8')]
    }
    private String getHost() { file('host').path }
    private Object read(String name) { new JsonSlurper().parse(file(name)) }
    private void store(String name, Object value) { file(name).text = JsonOutput.toJson(value) }
    private File file(String name) { dir.resolve(name).toFile() }
    private void script(String name, String content) {
        file(name).text = content
        Files.setPosixFilePermissions(file(name).toPath(), PosixFilePermissions.fromString('rwx------'))
    }
}
