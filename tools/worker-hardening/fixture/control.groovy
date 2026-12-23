import org.codehaus.groovy.control.MultipleCompilationErrorsException

assert GroovySystem.version == '4.0.26'
assert org.apache.ivy.Ivy.ivyVersion == '2.5.3'
assert new File(System.getenv('GRADLE_USER_HOME')).list().length == 0
assert new File(System.getenv('GRADLE_USER_HOME'), 'marker').createNewFile()
assert !new File(System.getenv('GRADLE_RO_DEP_CACHE')).canWrite()
assert new GroovyShell().evaluate('6 * 7') == 42
println 'PASS seeded Groovy and Ivy, fresh home'

try {
    new Socket().withCloseable { socket ->
        socket.connect(new InetSocketAddress('192.0.2.1', 443), 1500)
    }
    throw new AssertionError('unexpected network connection')
} catch (SocketException expected) {
    assert expected.message.contains('Network is unreachable')
}
println 'PASS no route'

try {
    new GroovyShell().parse("""
        @Grab('invalid.example.worker:absent-control:0.0.0')
        class AbsentControl {}
    """)
    throw new AssertionError('unexpected resolution')
} catch (MultipleCompilationErrorsException expected) {
    assert expected.message.contains('unresolved dependency: invalid.example.worker#absent-control;0.0.0')
}
println 'PASS absent @Grab denied'
