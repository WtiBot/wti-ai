package wti.ai.workflow;

import com.google.gson.*;
import java.io.IOException;
import java.util.Objects;
import java.util.Set;

/**
 * One sequential JSON-RPC session per authenticated transport and seat.
 * The host owns authorization, receipt resolution and all persistence.
 */
public final class WorkflowMcp {
    private static final int MAX_READY_ITEMS = 64;
    private static final String PROTOCOL = "2025-11-25";
    private static final Set<String> PROTOCOLS = Set.of("2025-06-18", PROTOCOL);
    private static final Gson JSON = new GsonBuilder().serializeNulls().create();
    private enum State { NEW, INITIALIZING, READY }
    private State state = State.NEW;
    private final String seat;
    private final SeatVerifier verifier;
    private final WorkflowValidation.Lookup lookup;
    private final WorkflowHost host;

    /** Explicit opt-in. Passing a host as a plain Lookup never grants additional tools. */
    public static WorkflowMcp withHost(String seat, SeatVerifier verifier, WorkflowHost host) {
        return new WorkflowMcp(seat, verifier, host, Objects.requireNonNull(host));
    }

    public WorkflowMcp(String enrolledSeat, SeatVerifier verifier, WorkflowValidation.Lookup lookup) {
        this(enrolledSeat, verifier, lookup, null);
    }

    private WorkflowMcp(String enrolledSeat, SeatVerifier verifier, WorkflowValidation.Lookup lookup, WorkflowHost host) {
        this.host = host;
        if (!OutcomeV2.identifier(enrolledSeat)) throw new IllegalArgumentException("Invalid seat");
        this.seat = enrolledSeat;
        this.verifier = Objects.requireNonNull(verifier);
        this.lookup = Objects.requireNonNull(lookup);
    }

    private WorkflowMcp() {
        seat = null;
        verifier = null;
        lookup = null;
        host = null;
    }

    static WorkflowMcp discovery() { return new WorkflowMcp(); }

    /**
     * Pass the original decoded frame without normalization. A null response
     * means notification. Only a verified request can change a bound session.
     */
    public String handle(String frame, SeatVerifier.Proof proof) {
        if (frame == null || frame.length() > JsonFrame.MAX_CHARS)
            return JSON.toJson(error(null, -32700, "Invalid frame"));
        JsonElement value;
        try {
            value = JsonFrame.parse(frame);
        } catch (IOException | IllegalArgumentException | IllegalStateException ex) {
            return JSON.toJson(error(null, -32700, "Invalid JSON"));
        }
        if (!value.isJsonObject()) return JSON.toJson(error(null, -32600, "Invalid request"));
        JsonObject request = value.getAsJsonObject();
        String method = string(request, "method");
        if (!"2.0".equals(string(request, "jsonrpc")) || method == null ||
                request.has("result") || request.has("error"))
            return JSON.toJson(error(null, -32600, "Invalid request"));
        JsonElement id = request.get("id");
        if (id != null && !validId(id)) return JSON.toJson(error(null, -32600, "Invalid request ID"));
        if (seat != null && !authorized(frame, proof))
            return id == null ? null : JSON.toJson(error(id, -32001, "Access denied"));
        JsonObject params = object(request, "params");
        boolean validParams = !request.has("params") || params != null;
        if (id == null) {
            if (validParams && "notifications/initialized".equals(method) && state == State.INITIALIZING)
                state = State.READY;
            return null;
        }
        return JSON.toJson(validParams ? dispatch(id, method, params) : error(id, -32602, "Invalid parameters"));
    }

    private boolean authorized(String frame, SeatVerifier.Proof proof) {
        if (proof == null || !seat.equals(proof.seatId()) || proof.nonce() == null || proof.nonce().isBlank()
                || proof.signature() == null || proof.signature().isBlank()) return false;
        try {
            return verifier.verifyAndConsume(seat, proof, frame);
        } catch (RuntimeException denied) {
            return false;
        }
    }

    private JsonObject dispatch(JsonElement id, String method, JsonObject params) {
        if ("ping".equals(method)) return result(id, new JsonObject());
        if ("initialize".equals(method)) {
            if (state != State.NEW) return error(id, -32600, "Already initialized");
            String asked = string(params, "protocolVersion");
            JsonObject client = object(params, "clientInfo");
            if (asked == null || object(params, "capabilities") == null ||
                    string(client, "name") == null || string(client, "version") == null)
                return error(id, -32602, "Invalid initialization");
            state = State.INITIALIZING;
            JsonObject initialized = literal("""
                    {"capabilities":{"tools":{"listChanged":false}},
                     "serverInfo":{"name":"wti-ai-workflow","version":"0.1.0"}}
                    """);
            initialized.addProperty("protocolVersion", PROTOCOLS.contains(asked) ? asked : PROTOCOL);
            return result(id, initialized);
        }
        if (state != State.READY) return error(id, -32002, "Not initialized");
        return switch (method) {
            case "tools/list" -> result(id, listTools());
            case "tools/call" -> call(id, params);
            default -> error(id, -32601, "Method not found");
        };
    }

    private JsonObject listTools() {
        JsonObject list = literal("""
                {"tools":[{"name":"orchestration_status","description":"Report session capabilities.",
                 "inputSchema":{"type":"object","properties":{},"additionalProperties":false},
                 "annotations":{"readOnlyHint":true,"openWorldHint":false}}]}
                """);
        JsonArray tools = list.getAsJsonArray("tools");
        if (seat != null) tools.add(WorkflowValidation.tool());
        if (host != null) {
            JsonObject apply = WorkflowValidation.tool();
            apply.addProperty("name", "workflow_apply");
            apply.addProperty("description", "Validate and commit one action for this seat.");
            apply.getAsJsonObject("annotations").addProperty("readOnlyHint", false);
            tools.add(apply);
            tools.add(literal("""
                    {"name":"workflow_list_ready","description":"List up to %d ready attempts for this seat. Returns truncated=true if more are available.",
                     "inputSchema":{"type":"object","properties":{},"additionalProperties":false},
                     "annotations":{"readOnlyHint":true,"openWorldHint":false}}
                    """.formatted(MAX_READY_ITEMS)));
        }
        return list;
    }

    private JsonObject call(JsonElement id, JsonObject params) {
        String name = string(params, "name");
        if (name == null || !Set.of("name", "arguments", "_meta").containsAll(params.keySet()))
            return error(id, -32602, "Invalid tool call");
        JsonObject args = object(params, "arguments");
        if (args == null && params.has("arguments")) return error(id, -32602, "Invalid arguments");
        if ("orchestration_status".equals(name) && (args == null || args.size() == 0)) {
            JsonObject status = new JsonObject();
            status.addProperty("workflowValidation", seat != null);
            return content(id, status);
        }
        if (host != null && "workflow_list_ready".equals(name)) {
            if (args != null && args.size() != 0) return error(id, -32602, "Invalid arguments");
            try {
                return content(id, readyItems());
            } catch (RuntimeException unavailable) {
                return error(id, -32001, "Workflow unavailable");
            }
        }
        boolean apply = host != null && "workflow_apply".equals(name);
        if (seat == null || (!apply && !"workflow_validate".equals(name)) || args == null)
            return error(id, -32602, "Invalid tool or arguments");
        WorkflowValidation.Command command;
        try {
            command = WorkflowValidation.parseCommand(args);
        } catch (IllegalArgumentException invalid) {
            return error(id, -32602, "Invalid arguments");
        }
        try {
            var snapshot = lookup.resolve(seat, command.questId(), command.attemptId(), command.receiptId());
            var decision = WorkflowValidation.check(seat, command, snapshot);
            JsonObject result = new JsonObject();
            result.addProperty("valid", decision.valid());
            result.addProperty("status", decision.status());
            if (apply && decision.valid()) {
                var receipt = host.commit(seat, command, snapshot);
                if (receipt == null || receipt.lastActivityAt() < 0)
                    return error(id, -32001, "Workflow unavailable");
                result.addProperty("committed", true);
                result.addProperty("lastActivityAt", receipt.lastActivityAt());
            }
            return content(id, result);
        } catch (RuntimeException unavailable) {
            return error(id, -32001, "Workflow unavailable");
        }
    }

    private JsonObject readyItems() {
        JsonArray items = new JsonArray();
        boolean truncated = false;
        for (var item : host.listReady(seat)) {
            // Reject the whole response on a scope mismatch. Never emit partial data.
            if (!seat.equals(item.seat()) || !OutcomeV2.identifier(item.questId())
                    || !OutcomeV2.identifier(item.attemptId()) || item.generation() < 1
                    || item.outcomeRev() < 1 || item.lastActivityAt() < 0)
                throw new IllegalStateException("Invalid ready item");
            // Validate the entire host result, but only allocate rows for the bounded response.
            if (items.size() == MAX_READY_ITEMS) {
                truncated = true;
                continue;
            }
            JsonObject row = new JsonObject();
            row.addProperty("questId", item.questId());
            row.addProperty("attemptId", item.attemptId());
            row.addProperty("generation", item.generation());
            row.addProperty("outcomeRev", item.outcomeRev());
            row.addProperty("lastActivityAt", item.lastActivityAt());
            items.add(row);
        }
        JsonObject result = new JsonObject();
        result.add("items", items);
        result.addProperty("truncated", truncated);
        return result;
    }

    private static JsonObject content(JsonElement id, JsonObject report) {
        JsonObject payload = literal("""
                {"content":[{"type":"text"}]}
                """);
        payload.getAsJsonArray("content").get(0).getAsJsonObject().addProperty("text", JSON.toJson(report));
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

    private static boolean validId(JsonElement id) {
        if (!id.isJsonPrimitive()) return false;
        JsonPrimitive atom = id.getAsJsonPrimitive();
        if (atom.isString()) return atom.getAsString().length() <= 256;
        return atom.isNumber() && atom.getAsBigDecimal().stripTrailingZeros().scale() <= 0;
    }
}
