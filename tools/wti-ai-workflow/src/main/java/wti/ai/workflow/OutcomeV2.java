package wti.ai.workflow;

import com.google.gson.*;
import java.util.LinkedHashSet;
import java.util.regex.Pattern;

import static wti.ai.workflow.OutcomeInput.*;

/**
 * Pure outcome-v2 policy for protected host inputs. A recorded result proposes
 * a new state. Only the host may commit it after checking authorization and
 * generation in the same transaction. No worker claim is proof of completion.
 */
public final class OutcomeV2 {
    private static final Pattern IDENTIFIER = Pattern.compile("[a-z0-9][a-z0-9._:-]{0,127}");

    private OutcomeV2() {}

    static boolean identifier(String value) {
        return value != null && IDENTIFIER.matcher(value).matches();
    }

    /** Compare state with a fresh authoritative ref observation before admission. */
    public static String reconcile(String protectedInput) {
        JsonObject input = parse(protectedInput);
        shape(input, "state", "observed");
        OutcomeInput data = new OutcomeInput(input);
        return result(data, matches(data) ? "matched" : "quarantined_unexpected_head").toString();
    }

    /** Evaluate a verified receipt against the host's current admission and state. */
    public static String record(String protectedInput) {
        return evaluate(parse(protectedInput)).toString();
    }

    static JsonObject evaluate(JsonObject input) {
        shape(input, "state", "observed", "admission", "evidence");
        OutcomeInput data = new OutcomeInput(input);
        JsonObject turn = admission(input.get("admission"));
        JsonObject evidence = object(input.get("evidence"));
        shape(evidence, "admission", "proof");
        JsonObject evidenceTurn = admission(evidence.get("admission"));
        JsonObject row = proof(evidence.get("proof"));
        if (!matches(data)) return result(data, "quarantined_unexpected_head");
        JsonElement generation = data.contract.get("generation");
        if (!turn.equals(evidenceTurn) || !turn.get("questId").equals(data.state.get("questId"))
                || !data.pinned(turn) || !generation.equals(turn.get("generation"))
                || !generation.equals(row.get("generation"))) return result(data, "rejected_stale_admission");
        if (!data.pinned(row)) return result(data, "rejected_wrong_pin");
        if (!data.allowed(row)) return result(data, "rejected_wrong_criterion_or_kind");
        if (data.accepted.contains(row)) return result(data, "already_recorded");
        for (JsonElement item : data.accepted) {
            JsonObject prior = item.getAsJsonObject();
            if (prior.get("acceptanceId").equals(row.get("acceptanceId"))
                    || prior.get("receiptId").equals(row.get("receiptId")))
                return result(data, "rejected_conflicting_receipt");
        }
        data.accepted.add(row);
        return result(data, "recorded");
    }

    static boolean matches(OutcomeInput data) {
        return data.contract.get("expectedRef").equals(data.observed.get("ref"))
                && data.contract.get("expectedHead").equals(data.observed.get("head"));
    }

    private static JsonObject result(OutcomeInput data, String status) {
        var pending = new LinkedHashSet<>(data.criteria.keySet());
        for (JsonElement item : data.accepted) pending.remove(id(item.getAsJsonObject(), "acceptanceId"));
        JsonObject result = new JsonObject();
        result.addProperty("result", status);
        result.add("state", data.state);
        JsonArray ids = new JsonArray();
        pending.forEach(ids::add);
        result.add("pending", ids);
        if (status.equals("quarantined_unexpected_head")) {
            result.addProperty("parentStatus", "quarantined");
            result.add("observed", data.observed);
        } else {
            result.addProperty("parentStatus", pending.isEmpty() ? "complete" : "partial");
        }
        return result;
    }
}
