/* SPDX-License-Identifier: EPL-2.0 */
import groovy.json.JsonOutput
import groovy.json.JsonSlurper
import spock.lang.Requires
import spock.lang.Specification
import spock.lang.TempDir

import java.nio.file.Path
import java.nio.file.Files
import java.nio.file.attribute.PosixFilePermissions
import java.time.Instant

class WorkerTurnCheckInSpec extends Specification {
    @TempDir Path dir
    static final String WORKER = 'worker-one'
    static final String RUN = 'run-fixture'
    static final String REV_A = 'a' * 40
    static final String REV_B = 'b' * 40
    static final String TURN_A = '41000000-0000-4000-8000-000000000001'
    static final String TURN_B = '41000000-0000-4000-8000-000000000002'
    static final String TURN_BLOCK = '41000000-0000-4000-8000-000000000003'

    def setup() {
        script 'host', '''
          #!/bin/bash
          set -euo pipefail
          d=$(dirname "$0")
          case "$1" in
            snapshot)
              cat "$d/snapshot.json"
              ;;
            admit)
              snapshot=$(cat)
              digest=$(printf '%s' "$snapshot" | sha256sum | cut -d ' ' -f 1)
              test "$digest" = "$6"
              [[ ! -e "$d/reject-admit" ]]
              test "$(jq -c . "$d/snapshot.json")" = "$snapshot"
              # The fixture's successful compare/admit is the only lastSeen writer.
              printf '%s %s\\n' "$4" "$5" >> "$d/admitted"
              jq -n --arg w "$2" --arg r "$3" --arg t "$4" --arg rev "$5" --arg hash "$6" \\
                  '{workerId:$w,runId:$r,turnId:$t,revision:$rev,snapshotSha256:$hash,admitted:true}'
              ;;
            clock-out)
              [[ ! -e "$d/reject-close" ]]
              printf '%s %s\\n' "$4" "$6" >> "$d/closed"
              ;;
            *) exit 2;;
          esac
        '''
        script 'runner', '''
          #!/bin/bash
          set -euo pipefail
          d=$(dirname "$0")
          [[ ! -v HOST_FIXTURE_SECRET && ! -v WTI_TEST_LOG_MCP && ! -e /proc/$$/fd/3 ]]
          jq -c . >> "$d/delivered"
          if [[ -e "$d/deadline" ]]; then exec sleep 8; fi
        '''
        script 'observer', '''
          #!/bin/bash
          set -euo pipefail
          d=$(dirname "$0")
          IFS= read -r report
          printf '%s %s\\n' "$1" "$report" >> "$d/observed"
          [[ ! -e "$d/reject-report" ]]
        '''
        file('do-not-inherit').text = 'fixture-only descriptor'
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
        notClosed.code == 75
        notClosed.output.contains('clock-out was not confirmed')
        lines('admitted').size() == 2
        lines('closed') == ["$TURN_A 124"]
        lines('observed').size() == 2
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

    @Requires({ System.getenv('WTI_TEST_LOG_MCP') })
    def 'one short observation per A, B and blocked attempt through the actual local MCP reporter and a fake HTTPS transport'() {
        given:
        file('fixture-ca').text = ''
        file('synthetic-token').text = ('0' * 63) + '1\n'
        assert file('synthetic-token').setReadable(false, false)
        assert file('synthetic-token').setReadable(true, true)
        assert file('synthetic-token').setWritable(false, false)
        assert file('synthetic-token').setWritable(true, true)
        script 'curl', '''
          #!/bin/bash
          set -euo pipefail
          d=$(dirname "$0")
          [[ "${!#}" == https://127.0.0.1:43111/model/note-report-log ]]
          mapfile -t wire
          [[ "${#wire[@]}" -eq 8 && "${wire[4]}" == 0 && "${#wire[7]}" -lt 160 ]]
          printf '%s\\t%s\\n' "${wire[5]}" "${wire[7]}" >> "$d/mcp-observed"
          printf '9\\n200\\n%s\\n\\nLQ-MCP' "${wire[5]}"
        '''
        script 'mcp-observer', '''
          #!/bin/bash
          set -euo pipefail
          d=$(dirname "$0")
          IFS= read -r report
          export PATH="$d:/usr/bin:/bin"
          result=$(
            {
              printf '%s\\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05"}}' \\
                  '{"jsonrpc":"2.0","method":"notifications/initialized"}'
              jq -cn --arg op "$1" --arg msg "$report" \\
                '{jsonrpc:"2.0",id:2,method:"tools/call",params:{name:"record_log_report",arguments:{operationId:$op,text:$msg}}}'
            } | "$WTI_TEST_LOG_MCP" https://127.0.0.1:43111 "$d/fixture-ca" fixture-owner fixture-namespace \\
                    fixture-root fixture-member 42000000-0000-4000-8000-000000000001 3<"$d/synthetic-token"
          )
          jq -se --arg op "$1" 'length == 2 and (.[1].result | .isError == false and
              (.content[0].text|fromjson|.operationId == $op and .revision == "9"))' <<<"$result" >/dev/null
        '''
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

    private Map launch(String turn, String revision, String observer = 'observer', String limit = '5') {
        def source = new File('check-in').absolutePath
        def command = ['/bin/bash', '-c', 'exec 3<"$1"; shift; exec "$@"', 'fixture', file('do-not-inherit').path,
                       source, file('host').path, file('runner').path, file(observer).path,
                       WORKER, RUN, turn, revision, '30', limit]
        def start = new ProcessBuilder(command).redirectErrorStream(true)
        start.environment().put('HOST_FIXTURE_SECRET', 'fixture-only secret')
        def process = start.start()
        assert process.waitFor(15, java.util.concurrent.TimeUnit.SECONDS)
        [code: process.exitValue(), output: process.inputStream.getText('UTF-8')]
    }

    private Map snap(String turn, String revision, String quest, String message) {
        [version: 1, workerId: WORKER, runId: RUN, turnId: turn, revision: revision,
         checkedAt: Instant.now().epochSecond,
         messages: [[id: 'm-' + quest, recipientId: WORKER, body: message]],
         assignments: [[questId: quest, ownerId: WORKER, summary: 'Fixture assignment', state: 'ready']],
         waitingOnMe: [[questId: quest, ownerId: WORKER, waitingAgentId: 'worker-two']]]
    }

    private void snapshot(String turn, String revision, String quest, String message) { store(snap(turn, revision, quest, message)) }
    private void store(Map snapshot) { file('snapshot.json').text = JsonOutput.toJson(snapshot) }
    private List delivered() { lines('delivered').collect { new JsonSlurper().parseText(it) } }
    private List<String> lines(String name) { file(name).exists() ? file(name).readLines('UTF-8') : [] }
    private File file(String name) { dir.resolve(name).toFile() }
    private void script(String name, String source) {
        file(name).text = source.stripIndent().trim() + '\n'
        Files.setPosixFilePermissions(file(name).toPath(), PosixFilePermissions.fromString('rwx------'))
    }
}
