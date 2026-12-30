package wti.ai.workflow;

import java.io.*;
import java.nio.charset.StandardCharsets;

/** Discovery-only stdio adapter. No enrollment, network endpoints or secrets. */
public final class WorkflowCli {
    private WorkflowCli() {}

    public static void main(String[] args) {
        if (args.length != 0) System.exit(2);
        var session = WorkflowMcp.discovery();
        try (Reader in = new BufferedReader(new InputStreamReader(System.in, StandardCharsets.UTF_8.newDecoder()));
             Writer out = new BufferedWriter(new OutputStreamWriter(System.out, StandardCharsets.UTF_8))) {
            for (String line; (line = JsonFrame.next(in)) != null;) {
                String response = session.handle(line, null);
                if (response != null) {
                    out.write(response);
                    out.write('\n');
                    out.flush();
                }
            }
        } catch (IOException ignored) {
            System.exit(1);
        }
    }
}
