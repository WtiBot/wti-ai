package net.wti.ai.worker

import groovy.json.JsonOutput
import spock.lang.Specification
import spock.lang.TempDir
import spock.lang.Timeout

import java.nio.file.Files
import java.nio.file.Path
import java.nio.file.attribute.PosixFilePermissions
import java.util.concurrent.TimeUnit

/**
 * Drives a copy of the real {@code tools/worker-turn/container-runner} against a fake podman
 * (fixture {@code podman}). The copy has only its {@code root=''} and {@code trusted_uid=0} lines
 * rewritten: a temp root for /etc/wtibot, /var/lib/wtibot and /usr/bin/podman, and the test account
 * as a trusted owner. It checks the exit codes the gate relies on, and that a stop at any moment
 * (before the container starts, while its client is starting, while it runs, or with podman stuck)
 * leaves no container running or reports that it can't confirm that (74).
 */
@Timeout(value = 90, unit = TimeUnit.SECONDS)
class ContainerRunnerSpec extends Specification {
    @TempDir Path dir
    static final String WORKER = 'worker-one'
    static final String RUN = 'run-fixture'
    static final String QUEST = 'quest-one'
    static final String TURN = '41000000-0000-4000-8000-000000000001'
    static final String IMAGE = 'registry.example/worker@sha256:' + ('a' * 64)   // the reviewed, pinned digest

    def setup() {
        def source = new File('container-runner').text
        def copy = source.replaceFirst(/(?m)^root=''$/, "root='${file('root').path}'")
                         .replaceFirst(/(?m)^trusted_uid=0$/, "trusted_uid=${['id', '-u'].execute().text.trim()}")
        assert copy != source
        file('container-runner').text = copy
        mode('container-runner', 'rwx------')
        dirs 'root/etc/wtibot/workers', 'root/var/lib/wtibot/runs', 'root/var/lib/wtibot/locks', 'root/usr/bin', 'root/podman-state'
        def runtimeDir = file("root/run/user/${['id', '-u'].execute().text.trim()}")
        runtimeDir.mkdirs()
        Files.setPosixFilePermissions(runtimeDir.toPath(), PosixFilePermissions.fromString('rwx------'))
        file("root/var/lib/wtibot/locks/${WORKER}.runner.lock").text = ''
        mode("root/var/lib/wtibot/locks/${WORKER}.runner.lock", 'rw-r--r--')
        file("root/etc/wtibot/workers/${WORKER}.conf").text = 'IMAGE=' + IMAGE + '\n'
        mode("root/etc/wtibot/workers/${WORKER}.conf", 'rw-r--r--')
        file("root/var/lib/wtibot/runs/${RUN}.quest").text = QUEST + '\n'
        ['creds', 'work'].each {
            dirs "root/var/lib/wtibot/$it/$WORKER"
            mode("root/var/lib/wtibot/$it/$WORKER", 'rwx------')
        }
        file('root/usr/bin/podman').text = getClass().getResource('fixtures/podman').getText('UTF-8')
        mode('root/usr/bin/podman', 'rwx------')
    }

    def 'the worker result passes through and no container is left'() {
        when:
        def result = run()

        then:
        result.code == 10
        containers().isEmpty()
        calls().any { it.startsWith('run ') }
    }

    def 'the worker container gets the reviewed argv: no network, no pull, pinned digest, only its own mounts and env'() {
        given:
        if (networkSetting) file("root/etc/wtibot/workers/${WORKER}.conf") << networkSetting + '\n'
        def uid = ['id', '-u'].execute().text.trim()
        def gid = ['id', '-g'].execute().text.trim()
        def creds = file("root/var/lib/wtibot/creds/$WORKER").path
        def work = file("root/var/lib/wtibot/work/$WORKER").path

        when:
        def result = run()
        def argv = runArgv()
        def pairs = [argv, argv.drop(1)].transpose()

        then:
        result.code == 10
        calls().count { it.startsWith('run ') } == 1
        argv == ['run', '--rm', '-i',
                 '--name', "wtibot-$WORKER-${TURN.take(8)}",
                 '--userns=keep-id', '--user', "$uid:$gid", '--cap-drop=ALL', '--security-opt=no-new-privileges',
                 '--network=none', '--pull=never',
                 '--pids-limit=512', '--memory=4g', '--cpus=2',
                 '--read-only', '--tmpfs', '/tmp:rw,size=512m',
                 '-v', "$creds:/run/wtibot/creds:ro",
                 '-v', "$work:/work:rw", '-w', '/work',
                 '-e', "WTIBOT_WORKER=$WORKER", '-e', "WTIBOT_TURN=$TURN",
                 IMAGE]*.toString()
        argv.findAll { it.startsWith('--network') || it.startsWith('--net=') } == ['--network=none']
        argv.findAll { it.startsWith('--pull') } == ['--pull=never']
        argv.findAll { it.contains('@sha256:') } == [IMAGE]
        argv.last() == IMAGE
        pairs.findAll { it[0] == '-v' }*.get(1) == ["$creds:/run/wtibot/creds:ro", "$work:/work:rw"]*.toString()
        file("root/var/lib/wtibot/creds/$WORKER").list() as List == []
        argv.findAll { it.startsWith('--security-opt') } == ['--security-opt=no-new-privileges']
        !argv.any { it == '--privileged' || it.startsWith('--cap-add') || it.startsWith('--device') ||
                    it.startsWith('--mount') || it.startsWith('--volume') || it.startsWith('--env') ||
                    it.startsWith('--userns=host') || it.startsWith('--pid=') || it.startsWith('--ipc=') }
        pairs.findAll { it[0] == '-e' }*.get(1) == ["WTIBOT_WORKER=$WORKER", "WTIBOT_TURN=$TURN"]*.toString()

        where:
        networkSetting << [null, 'NETWORK=none']
    }

    def 'a stop before the container starts means it never starts (143)'() {
        given:
        marker 'signal-on-ps'

        when:
        def result = run()

        then:
        result.code == 143
        !calls().any { it.startsWith('run ') }
        containers().isEmpty()
    }

    def 'a stop that lands while the client is starting stops the container and confirms it gone (startup race)'() {
        given:
        marker 'signal-on-run'

        when:
        def result = run()

        then:
        result.code == 143
        calls().any { it.startsWith('stop ') }
        containers().isEmpty()
    }

    def 'a stop while the worker runs stops the container and confirms it gone'() {
        given:
        marker 'run-sleep'

        when:
        def process = start()
        waitFor { !containers().isEmpty() }
        process.destroy()   // TERM
        def result = finish(process)

        then:
        result.code == 143
        calls().any { it.startsWith('stop ') }
        containers().isEmpty()
    }

    def 'if podman cannot stop or remove the container, the runner says it is not confirmed gone (74)'() {
        given:
        marker 'run-sleep'
        marker 'stuck'

        when:
        def process = start()
        waitFor { !containers().isEmpty() }
        process.destroy()
        def result = finish(process)

        then:
        result.code == 74
        result.output.contains('could not confirm container')
        !containers().isEmpty()
    }

    def 'a container left from an earlier turn refuses the next one (73)'() {
        given:
        file("root/podman-state/containers/wtibot-${WORKER}-41000000").with { parentFile.mkdirs(); text = '' }

        when:
        def result = run()

        then:
        result.code == 73
        !calls().any { it.startsWith('run ') }
    }

    def 'a symlinked runner lock refuses (64) and its target is untouched'() {
        given:
        file('target').text = 'evidence\n'
        file("root/var/lib/wtibot/locks/${WORKER}.runner.lock").delete()
        Files.createSymbolicLink(file("root/var/lib/wtibot/locks/${WORKER}.runner.lock").toPath(), file('target').toPath())

        when:
        def result = run()

        then:
        result.code == 64
        file('target').text == 'evidence\n'
    }

    def 'a worker exit the launcher could misread is reported as 70'() {
        given:
        file('root/podman-state/run-exit').text = '75'

        when:
        def result = run()

        then:
        result.code == 70
    }

    def 'a snapshot that does not assign the run\'s quest is refused (65) and nothing starts'() {
        when:
        def result = finish(start('quest-other'))

        then:
        result.code == 65
        !calls().any { it.startsWith('run ') }
        containers().isEmpty()
    }

    def 'a podman that is a link or writable by others is refused (64) and never run'() {
        given:
        mode('root/usr/bin/podman', 'rwxrwxrwx')

        when:
        def result = run()

        then:
        result.code == 64
        calls().isEmpty()
    }

    def 'a client that dies and leaves its container running gets the container stopped (70) or reports 74'() {
        given:
        marker 'client-dies'
        if (stuck) marker 'stuck'

        when:
        def result = run()

        then:
        result.code == code
        result.output.contains('still there after its client exited 125')
        containers().isEmpty() == !stuck

        where:
        stuck || code
        false || 70
        true  || 74
    }

    def 'a turn id that is not a canonical UUID is refused (64) and nothing starts'() {
        when:
        def result = finish(start(QUEST, '4100000-00000-4000-8000-000000000001'))

        then:
        result.code == 64
        calls().isEmpty()
    }

    def 'podman runs with the account\'s own home and runtime folder, not inherited ones'() {
        given:
        def uid = ['id', '-u'].execute().text.trim()
        def home = ['getent', 'passwd', uid].execute().text.split(':')[5]

        when:
        def result = run()

        then:
        result.code == 10
        file('root/podman-state/env').readLines().toSet() == [home + ' ' + file("root/run/user/$uid").path].toSet()
    }

    def 'the worker\'s output goes to its per-turn log, never to the runner\'s own output'() {
        when:
        def result = run()

        then:
        result.code == 10
        !result.output.contains('worker transcript line')
        !result.output.contains('worker stderr line')
        file("root/var/lib/wtibot/runs/${RUN}.${TURN}.log").text.contains('worker transcript line')
        file("root/var/lib/wtibot/runs/${RUN}.${TURN}.log").text.contains('worker stderr line')
    }

    def 'the per-turn log is owner-only and keeps at most 4 MiB while the worker runs'() {
        given:
        file('root/podman-state/flood').createNewFile()

        when:
        def result = run()
        def log = file("root/var/lib/wtibot/runs/${RUN}.${TURN}.log")

        then:
        result.code == 10
        log.length() <= 4 * 1024 * 1024
        log.length() > 1024 * 1024
        Files.getPosixFilePermissions(log.toPath()) == PosixFilePermissions.fromString('rw-------')
    }

    def 'an existing per-turn log or link refuses (64) and podman never runs'() {
        given:
        Files.createSymbolicLink(file("root/var/lib/wtibot/runs/${RUN}.${TURN}.log").toPath(), file('elsewhere').toPath())

        when:
        def result = run()

        then:
        result.code == 64
        !calls().any { it.startsWith('run ') }
        !file('elsewhere').exists()
    }

    def 'a home folder others can write is refused (69) and podman is never called'() {
        given:
        def home = ['getent', 'passwd', ['id', '-u'].execute().text.trim()].execute().text.split(':')[5]
        def before = Files.getPosixFilePermissions(new File(home).toPath())
        Files.setPosixFilePermissions(new File(home).toPath(), before + [java.nio.file.attribute.PosixFilePermission.GROUP_WRITE])

        when:
        def result = run()

        then:
        result.code == 69
        calls().isEmpty()

        cleanup:
        Files.setPosixFilePermissions(new File(home).toPath(), before)
    }

    def 'a setuid podman is refused (64) and never run'() {
        given:
        ['chmod', 'u+s', file('root/usr/bin/podman').path].execute().waitFor()

        when:
        def result = run()

        then:
        result.code == 64
        calls().isEmpty()
    }

    def 'without its own 0700 runtime folder the runner refuses (69) and podman is never called'() {
        given:
        def runtimeDir = file("root/run/user/${['id', '-u'].execute().text.trim()}")
        Files.setPosixFilePermissions(runtimeDir.toPath(), PosixFilePermissions.fromString('rwxr-xr-x'))

        when:
        def result = run()

        then:
        result.code == 69
        calls().isEmpty()
    }

    private Map run() { finish(start()) }

    private Process start(String assigned = QUEST, String turn = TURN) {
        def snapshot = JsonOutput.toJson([version: 1, workerId: WORKER, runId: RUN, turnId: turn, revision: 'c' * 40,
            checkedAt: 0, messages: [], assignments: [[questId: assigned, ownerId: WORKER, summary: 's', state: 'ready']],
            waitingOnMe: []])
        def process = new ProcessBuilder('/usr/bin/env', '-i', 'PATH=/usr/bin:/bin', '/bin/bash', file('container-runner').path)
                .redirectErrorStream(true).redirectOutput(file('output')).start()
        file('root/podman-state/runner.pid').text = process.pid().toString()
        process.outputStream.withWriter { it << snapshot }
        process
    }

    private Map finish(Process process) {
        try {
            assert process.waitFor(60, TimeUnit.SECONDS): 'runner fixture timed out'
            return [code: process.exitValue(), output: file('output').getText('UTF-8')]
        } finally {
            if (process.isAlive()) {
                def children = process.toHandle().descendants().toList()
                process.destroyForcibly()
                children.reverseEach { it.destroyForcibly() }
            }
            // stop any fake container client still sleeping
            process.toHandle().descendants().each { it.destroyForcibly() }
        }
    }

    private static void waitFor(Closure<Boolean> condition) {
        def by = System.currentTimeMillis() + 10_000
        while (!condition()) {
            assert System.currentTimeMillis() < by: 'condition not met in time'
            sleep 50
        }
    }

    private List<String> containers() {
        def d = file('root/podman-state/containers')
        d.exists() ? (d.list() as List) : []
    }
    private List<String> calls() {
        def f = file('root/podman-state/calls')
        f.exists() ? f.readLines('UTF-8') : []
    }
    // run's exact argv as the fake podman recorded it (NUL-terminated, so no argument boundary is lost).
    private List<String> runArgv() {
        def f = file('root/podman-state/run-argv')
        f.exists() ? (new String(f.bytes, 'UTF-8').split('\u0000', -1) as List).dropRight(1) : []
    }
    private void marker(String name) { file("root/podman-state/$name").createNewFile() }
    private void dirs(String... names) { names.each { file(it).mkdirs() } }
    private File file(String name) { dir.resolve(name).toFile() }
    private void mode(String name, String perms) {
        Files.setPosixFilePermissions(file(name).toPath(), PosixFilePermissions.fromString(perms))
    }
}
