package wti.ai.workflow;

import com.google.gson.*;
import java.io.IOException;
import java.util.*;
import java.util.regex.Pattern;

/** Validated protected host input. JSON nodes are owned by a single evaluation. */
final class OutcomeInput {
    private static final Pattern HEX40 = Pattern.compile("[a-f0-9]{40}");
    private static final Pattern DIGEST = Pattern.compile("[a-f0-9]{64}");
    private static final Pattern TURN = Pattern.compile("[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}");
    private static final Pattern PART = Pattern.compile("[a-zA-Z0-9_-][a-zA-Z0-9._-]*");
    final JsonObject state, contract, observed;
    final Map<String, Set<String>> criteria = new LinkedHashMap<>();
    final JsonArray accepted;

    static JsonObject parse(String json) {
        // The host can supply up to 128 criteria with 16 proof kinds each.
        require(json != null && json.length() <= 1_048_576);
        try {
            return object(JsonFrame.parse(json));
        } catch (IOException | RuntimeException invalid) {
            throw new IllegalArgumentException("Invalid protected outcome input");
        }
    }

    OutcomeInput(JsonObject input) {
        state = object(input.get("state"));
        observed = object(input.get("observed"));
        shape(observed, "ref", "head");
        ref(observed, "ref");
        revision(observed, "head");
        shape(state, "questId", "contract", "accepted");
        id(state, "questId");
        contract = object(state.get("contract"));
        shape(contract, "outcomeRev", "generation", "expectedRef", "expectedHead", "acceptanceIds");
        pins(contract);
        for (JsonElement item : array(contract.get("acceptanceIds"), 1, 128)) {
            JsonObject entry = object(item);
            shape(entry, "id", "proofKinds");
            Set<String> kinds = new HashSet<>();
            for (JsonElement value : array(entry.get("proofKinds"), 1, 16)) {
                String kind = text(value);
                require(OutcomeV2.identifier(kind) && kinds.add(kind));
            }
            require(criteria.put(id(entry, "id"), kinds) == null);
        }
        accepted = array(state.get("accepted"), 0, criteria.size());
        Set<String> ids = new HashSet<>(), receipts = new HashSet<>();
        for (JsonElement item : accepted) {
            JsonObject row = proof(item);
            require(pinned(row) && allowed(row) && positive(row, "generation") <= positive(contract, "generation"));
            require(ids.add(id(row, "acceptanceId")) && receipts.add(id(row, "receiptId")));
        }
    }

    boolean pinned(JsonObject row) {
        return contract.get("outcomeRev").equals(row.get("outcomeRev"))
                && contract.get("expectedRef").equals(row.get("expectedRef"))
                && contract.get("expectedHead").equals(row.get("expectedHead"));
    }

    boolean allowed(JsonObject row) {
        return criteria.getOrDefault(id(row, "acceptanceId"), Set.of()).contains(id(row, "proofKind"));
    }

    static JsonObject admission(JsonElement value) {
        JsonObject turn = object(value);
        shape(turn, "workerId", "runId", "turnId", "revision", "snapshotSha256", "questId",
                "generation", "outcomeRev", "expectedRef", "expectedHead");
        for (String key : List.of("workerId", "runId", "questId")) id(turn, key);
        require(TURN.matcher(text(turn.get("turnId"))).matches());
        require(DIGEST.matcher(text(turn.get("snapshotSha256"))).matches());
        revision(turn, "revision");
        pins(turn);
        return turn;
    }

    static JsonObject proof(JsonElement value) {
        JsonObject row = object(value);
        shape(row, "outcomeRev", "generation", "expectedRef", "expectedHead", "acceptanceId", "proofKind", "receiptId");
        pins(row);
        for (String key : List.of("acceptanceId", "proofKind", "receiptId")) id(row, key);
        return row;
    }

    private static void pins(JsonObject value) {
        positive(value, "outcomeRev");
        positive(value, "generation");
        revision(value, "expectedHead");
        ref(value, "expectedRef");
    }

    static int positive(JsonObject row, String key) {
        JsonElement value = row.get(key);
        require(value != null && value.isJsonPrimitive() && value.getAsJsonPrimitive().isNumber());
        try {
            int number = value.getAsBigDecimal().intValueExact();
            require(number > 0);
            return number;
        } catch (ArithmeticException invalid) {
            throw new IllegalArgumentException("Invalid positive integer");
        }
    }

    private static void revision(JsonObject row, String key) {
        String sha = text(row.get(key));
        require(HEX40.matcher(sha).matches() && !sha.equals("0".repeat(40)));
    }

    private static void ref(JsonObject row, String key) {
        String ref = text(row.get(key));
        require(ref.length() <= 255 && ref.startsWith("refs/heads/") && !ref.contains("..") && !ref.endsWith("."));
        for (String part : ref.split("/", -1)) require(PART.matcher(part).matches() && !part.endsWith(".lock"));
    }

    static String id(JsonObject row, String key) {
        String value = text(row.get(key));
        require(OutcomeV2.identifier(value));
        return value;
    }

    static String text(JsonElement value) {
        require(value != null && value.isJsonPrimitive() && value.getAsJsonPrimitive().isString());
        return value.getAsString();
    }

    static JsonObject object(JsonElement value) {
        require(value != null && value.isJsonObject());
        return value.getAsJsonObject();
    }

    private static JsonArray array(JsonElement value, int min, int max) {
        require(value != null && value.isJsonArray());
        JsonArray array = value.getAsJsonArray();
        require(array.size() >= min && array.size() <= max);
        return array;
    }

    static void shape(JsonObject value, String... keys) {
        require(value.keySet().equals(Set.of(keys)));
    }

    static void require(boolean condition) {
        if (!condition) throw new IllegalArgumentException("Invalid protected outcome input");
    }
}
