package wti.ai.orch.mcp;

import com.google.gson.*;
import java.io.*;
import java.nio.charset.StandardCharsets;
import java.util.Set;

/** Discovery skeleton only. There is no token input or filesystem, network, queue, or provider adapter. */
public final class OrchMcp {
    private static final String PROTOCOL = "2025-11-25";
    private static final Set<String> PROTOCOLS = Set.of("2025-06-18", PROTOCOL);
    private static final Gson JSON = new GsonBuilder().serializeNulls().create();
    private static final String STATUS = "orchestration_status";
    // This is fixture policy, never a GitHub permission. Later code derives grants from enrolled seats.
    private static final Set<String> REPOSITORIES =
            Set.of("WtiBot/wti-ai", "WtiBot/orch-fixture-product", "WtiBot/orch-fixture-history");
    private enum State { NEW, INITIALIZING, READY }
    private State state = State.NEW;

    public static void main(String[] args) {
        if (args.length != 0) System.exit(2); // no path, token, seat or configuration accepted in Step 1
        try {
            new OrchMcp().serve(new BufferedReader(new InputStreamReader(System.in, StandardCharsets.UTF_8.newDecoder())),
                    new BufferedWriter(new OutputStreamWriter(System.out, StandardCharsets.UTF_8)));
        } catch (IOException ignored) {
            System.exit(1); // never print exception contents or rejected arguments
        }
    }

    private void serve(Reader in, Writer out) throws IOException {
        for (String line; (line = JsonFrame.next(in)) != null; ) {
            JsonObject response = dispatch(line);
            if (response != null) {
                out.write(JSON.toJson(response));
                out.write('\n');
                out.flush();
            }
        }
    }

    private JsonObject dispatch(String line) {
        if (line.length() > JsonFrame.MAX_CHARS) return error(null, -32700, "Invalid frame");
        JsonElement frame;
        try {
            frame = JsonFrame.parse(line);
        } catch (IOException | IllegalArgumentException | IllegalStateException ex) {
            return error(null, -32700, "Invalid JSON");
        }
        if (!frame.isJsonObject()) return error(null, -32600, "Invalid request");
        JsonObject request = frame.getAsJsonObject();
        String method = string(request, "method");
        if (!"2.0".equals(string(request, "jsonrpc")) || method == null) {
            return error(null, -32600, "Invalid request");
        }
        if (!request.has("id")) {
            if ("notifications/initialized".equals(method) && state == State.INITIALIZING) state = State.READY;
            return null;
        }
        JsonElement id = request.get("id");
        if (!validId(id)) return error(null, -32600, "Invalid request ID");
        JsonObject params = object(request, "params");
        if (request.has("params") && params == null) return error(id, -32602, "Invalid parameters");
        if ("ping".equals(method)) return result(id, new JsonObject());
        if ("initialize".equals(method)) {
            if (state != State.NEW) return error(id, -32600, "Already initialized");
            String asked = string(params, "protocolVersion");
            if (asked == null || object(params, "capabilities") == null || object(params, "clientInfo") == null) {
                return error(id, -32602, "Invalid initialization");
            }
            state = State.INITIALIZING;
            JsonObject initialized = literal("""
                    {"capabilities":{"tools":{"listChanged":false}},
                     "serverInfo":{"name":"wti-orch-mcp","version":"0.1.0"}}
                    """);
            initialized.addProperty("protocolVersion", PROTOCOLS.contains(asked) ? asked : PROTOCOL);
            return result(id, initialized);
        }
        if (state != State.READY) return error(id, -32002, "Not initialized");
        return switch (method) {
            case "tools/list" -> result(id, literal("""
                    {"tools":[{"name":"orchestration_status",
                         "description":"Reports synthetic-only capability and validates an optional fixture repo name; never accesses GitHub.",
                         "inputSchema":{"type":"object","properties":{"repo":{"type":"string"}},"additionalProperties":false},
                         "annotations":{"readOnlyHint":true,"openWorldHint":false}}]}
                    """));
            case "tools/call" -> call(id, params);
            default -> error(id, -32601, "Method not found");
        };
    }

    private JsonObject call(JsonElement id, JsonObject params) {
        if (!STATUS.equals(string(params, "name"))) return error(id, -32602, "Unknown tool");
        JsonObject arguments = object(params, "arguments");
        if (params.has("arguments") && arguments == null) return error(id, -32602, "Invalid arguments");
        if (arguments != null) {
            // All file arguments are rejected, including paths under .summon and any token file.
            if (!Set.of("repo").containsAll(arguments.keySet())) {
                return error(id, -32602, "Only a fixture repository name is accepted; no paths");
            }
            if (arguments.has("repo") && !REPOSITORIES.contains(stringOrEmpty(arguments, "repo"))) {
                return error(id, -32602, "Repository is not in the fixture allowlist");
            }
        }
        JsonObject report = literal("""
                {"mode":"synthetic","credentialInput":false,"repositoryAccess":false,
                 "queueAvailable":false,"logAvailable":false,"dispatchAvailable":false}
                """);
        JsonObject payload = new JsonObject();
        JsonObject text = new JsonObject();
        text.addProperty("type", "text");
        text.addProperty("text", JSON.toJson(report));
        JsonArray content = new JsonArray();
        content.add(text);
        payload.add("content", content);
        return result(id, payload);
    }

    private static JsonObject envelope(JsonElement id) {
        JsonObject response = new JsonObject();
        response.addProperty("jsonrpc", "2.0");
        response.add("id", id == null ? JsonNull.INSTANCE : id);
        return response;
    }

    private static JsonObject result(JsonElement id, JsonObject payload) {
        JsonObject response = envelope(id);
        response.add("result", payload);
        return response;
    }

    private static JsonObject error(JsonElement id, int code, String description) {
        JsonObject response = envelope(id);
        JsonObject error = new JsonObject();
        error.addProperty("code", code);
        error.addProperty("message", description);
        response.add("error", error);
        return response;
    }

    private static JsonObject literal(String json) {
        return JsonParser.parseString(json).getAsJsonObject();
    }

    private static JsonObject object(JsonObject object, String key) {
        JsonElement value = object == null ? null : object.get(key);
        return value != null && value.isJsonObject() ? value.getAsJsonObject() : null;
    }

    private static String string(JsonObject object, String key) {
        JsonElement value = object == null ? null : object.get(key);
        return value != null && value.isJsonPrimitive() && value.getAsJsonPrimitive().isString()
                ? value.getAsString() : null;
    }

    private static String stringOrEmpty(JsonObject object, String key) {
        String text = string(object, key);
        return text == null ? "" : text;
    }

    private static boolean validId(JsonElement id) {
        if (!id.isJsonPrimitive()) return false;
        JsonPrimitive atom = id.getAsJsonPrimitive();
        if (atom.isString()) return atom.getAsString().length() <= 256;
        return atom.isNumber() && atom.getAsBigDecimal().stripTrailingZeros().scale() <= 0;
    }
}
