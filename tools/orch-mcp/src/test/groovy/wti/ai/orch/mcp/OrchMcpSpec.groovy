package wti.ai.orch.mcp

import groovy.json.JsonOutput
import groovy.json.JsonSlurper
import spock.lang.Specification
import spock.lang.TempDir
import java.nio.file.Files
import java.nio.file.Path
import java.util.concurrent.TimeUnit

class OrchMcpSpec extends Specification {
    @TempDir Path emptyHome

    def 'actual stdio process exposes only a synthetic status tool'() {
        when:
        def run = exchange(start() + [
            rpc('tools/list', 'list-1'),
            rpc('tools/call', 7, [name: 'orchestration_status', arguments: [repo: 'WtiBot/wti-ai']]),
            rpc('tools/call', 8, [name: 'orchestration_status'])
        ])

        then:
        run.err == ''
        run.frames*.id == [1, 'list-1', 7, 8]
        run.frames[0].result.protocolVersion == '2025-11-25'
        run.frames[0].result.capabilities == [tools: [listChanged: false]]
        run.frames[1].result.tools*.name == ['orchestration_status']
        run.frames[1].result.tools[0].inputSchema.additionalProperties == false
        [7, 8].every { n ->
            new JsonSlurper().parseText(run.frames.find { it.id == n }.result.content[0].text) ==
                [mode: 'synthetic', credentialInput: false, repositoryAccess: false,
                 queueAvailable: false, logAvailable: false, dispatchAvailable: false]
        }
    }

    def 'MCP lifecycle gates tools until initialized and negotiates listed protocol versions'() {
        when:
        def run = exchange([
            rpc('tools/list', 'early'),
            start('2025-06-18')[0],
            rpc('tools/list', 'mid'),
            start()[1],
            rpc('ping', 2),
            rpc('tools/list', 'late')
        ])

        then:
        run.frames*.id == ['early', 1, 'mid', 2, 'late']
        run.frames[0].error.code == -32002
        run.frames[1].result.protocolVersion == '2025-06-18'
        run.frames[2].error.code == -32002
        run.frames[3].result == [:]
        run.frames[4].result.tools.size() == 1
    }

    def 'unsupported negotiation offers server-supported version without reflecting the request'() {
        expect:
        exchange(start('unexpected-version-secret')).frames[0].result.protocolVersion == '2025-11-25'
        !exchange(start('unexpected-version-secret')).out.contains('unexpected-version-secret')
    }

    def 'unknown and privileged actions are rejected using fixed diagnostics'() {
        given:
        def names = ['merge', 'approve', 'close', 'push', 'inbox_post', 'log_report', 'task_claim', 'task_finish',
                     'request_build', 'request_review', 'launch', 'check_in', 'pr_status']
        def calls = names.withIndex().collect { name, index ->
            rpc('tools/call', 10 + index, [name: name, arguments: [token: 'fixture-secret']])
        }

        when:
        def run = exchange(start() + calls + [rpc('merge', 99, [token: 'fixture-secret'])])

        then:
        run.frames.drop(1).take(names.size())*.error*.code.every { it == -32602 }
        run.frames.last().error.code == -32601
        !(run.out + run.err).contains('fixture-secret')
    }

    def 'foreign or ambiguous repository names fail closed without echoing inputs'() {
        given:
        def repos = ['Other/wti-ai', 'WtiBot/unlisted', 'wtibot/wti-ai', 'WtiBot/wti-ai ',
                     'https://github.com/WtiBot/wti-ai', 'WtiBot/wti-ai/../wti', 'WtiBot/fixture-secret', null, 1]

        when:
        def run = exchange(start() + repos.withIndex().collect { repo, i ->
            rpc('tools/call', 10 + i, [name: 'orchestration_status', arguments: [repo: repo]])
        })

        then:
        run.frames.drop(1).size() == repos.size()
        run.frames.drop(1)*.error*.code.every { it == -32602 }
        !(run.out + run.err).contains('fixture-secret')
    }

    def 'protected paths and token fields are refused without opening or echoing the fixture'() {
        given:
        Path protectedFile = Files.createDirectories(emptyHome.resolve('.summon')).resolve('fixture-token')
        Files.writeString(protectedFile, 'fixture-token-content-must-not-be-echoed')
        def badInputs = [[path: protectedFile.toString()], [repo: '.summon/fixture-token'],
                         [tokenFile: protectedFile.toString()], [token: 'inline-fixture-secret']]

        when:
        def run = exchange(start() + badInputs.withIndex().collect { args, i ->
            rpc('tools/call', 10 + i, [name: 'orchestration_status', arguments: args])
        }, [], [GH_TOKEN: 'process-env-fixture-secret'])

        then:
        run.frames.drop(1)*.error*.code.every { it == -32602 }
        !['fixture-token', 'inline-fixture-secret', 'process-env-fixture-secret'].any {
            (run.out + run.err).contains(it)
        }
        Files.readString(protectedFile) == 'fixture-token-content-must-not-be-echoed'
    }

    def 'malformed or oversized input stays bounded and the connection accepts the next valid frame'() {
        when:
        def run = exchange(start() + [
            '{"broken-fixture-secret"',
            '{"jsonrpc":"2.0","method":"ping","method":"merge","id":12}',
            '{"jsonrpc":"2.0","method":"ping","id":1e2147483647}',
            ('[' * 27) + '1' + (']' * 27),
            'x' * 17_000,
            rpc('ping', 6)
        ])

        then:
        run.frames.drop(1).take(5)*.error*.code == [-32700, -32700, -32700, -32700, -32700]
        run.frames.drop(1).take(5)*.id == [null, null, null, null, null]
        run.frames.last() == [jsonrpc: '2.0', id: 6, result: [:]]
        !(run.out + run.err).contains('broken-fixture-secret')
    }

    def 'positional credential or token path is not supported even at startup'() {
        when:
        def run = exchange([], ['--token-file=/fixture-credential-must-not-echo'], [:], 2)

        then:
        run.out == ''
        run.err == ''
    }

    private List<String> start(String version = '2025-11-25') {
        [rpc('initialize', 1, [protocolVersion: version, capabilities: [:], clientInfo: [name: 'fixture', version: '1']]),
         JsonOutput.toJson([jsonrpc: '2.0', method: 'notifications/initialized'])]
    }

    private static String rpc(String method, Object id, Map params = [:]) {
        JsonOutput.toJson([jsonrpc: '2.0', id: id, method: method, params: params])
    }

    private Map exchange(List<String> frames, List<String> args = [], Map env = [:], int exit = 0) {
        def stdout = Files.createTempFile(emptyHome, 'stdout', '.txt').toFile()
        def stderr = Files.createTempFile(emptyHome, 'stderr', '.txt').toFile()
        def java = Path.of(System.getProperty('java.home'), 'bin', 'java').toString()
        def command = [java, '-cp', System.getProperty('orchMcp.runtimeClasspath'), 'wti.ai.orch.mcp.OrchMcp'] + args
        def process = new ProcessBuilder(command).directory(emptyHome.toFile()).redirectOutput(stdout).redirectError(stderr)
        process.environment().clear()
        process.environment().put('HOME', emptyHome.toString())
        process.environment().putAll(env)
        def child = process.start()
        try {
            child.outputStream.withWriter('UTF-8') { sink -> frames.each { sink.write(it); sink.write('\n') } }
            assert child.waitFor(5, TimeUnit.SECONDS)
            assert child.exitValue() == exit
            def out = stdout.getText('UTF-8')
            [out: out, err: stderr.getText('UTF-8'), frames: out.readLines().collect { new JsonSlurper().parseText(it) }]
        } finally {
            child.destroyForcibly()
        }
    }
}
