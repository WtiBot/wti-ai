package wti.ai.workflow;

import com.google.gson.*;
import java.util.Set;

import static wti.ai.workflow.OutcomeInput.*;

/** Read-only application checks. A positive preview cannot authorize a later write. */
public final class WorkflowValidation {
    private WorkflowValidation() {}

    /** Current phase from the host. Only ready and started attempts accept commands. */
    public enum Phase { READY, STARTED, COMPLETE, BLOCKED }

    /**
     * Resolve an authorized, current attempt for the enrolled seat. Use the
     * host's own admission, state and fresh observation. For Evidence, resolve
     * the receipt independently and include its verified evidence. Deny with
     * null when the host cannot establish any of these facts.
     */
    @FunctionalInterface
    public interface Lookup {
        Context resolve(String seat, String questId, String attemptId, String receiptId);
    }

    /** The attempt ID and phase must come from the same snapshot as the protected input. */
    public record Context(String attemptId, Phase phase, String protectedInput) {
        @Override public String toString() { return "Context[redacted]"; }
    }

    enum Action { Start, Evidence, Complete, Block }
    record Command(Action action, String questId, String attemptId, int generation,
                   int outcomeRev, String receiptId) {}

    static JsonObject tool() {
        return JsonParser.parseString("""
            {"name":"workflow_validate","description":"Validate one action without changing an assignment.",
             "annotations":{"readOnlyHint":true,"openWorldHint":false},
             "inputSchema":{"type":"object","additionalProperties":false,
              "required":["action","questId","attemptId","generation","outcomeRev"],
              "properties":{"action":{"enum":["Start","Evidence","Complete","Block"]},
               "questId":{"$ref":"#/$defs/id"},"attemptId":{"$ref":"#/$defs/id"},
               "receiptId":{"$ref":"#/$defs/id"},"reason":{"type":"string","minLength":1,"maxLength":1024},
               "generation":{"$ref":"#/$defs/rev"},"outcomeRev":{"$ref":"#/$defs/rev"}},
              "$defs":{"id":{"type":"string","pattern":"^[a-z0-9][a-z0-9._:-]{0,127}$"},
                       "rev":{"type":"integer","minimum":1,"maximum":2147483647}},
              "oneOf":[{"properties":{"action":{"enum":["Start","Complete"]}},
                        "not":{"anyOf":[{"required":["reason"]},{"required":["receiptId"]}]}},
                       {"properties":{"action":{"const":"Evidence"}},"required":["receiptId"],"not":{"required":["reason"]}},
                       {"properties":{"action":{"const":"Block"}},"required":["reason"],"not":{"required":["receiptId"]}}]}}
            """).getAsJsonObject();
    }

    static Command parseCommand(JsonObject args) {
        Action action = Action.valueOf(text(args.get("action")));
        require(Set.of("action", "questId", "attemptId", "generation", "outcomeRev", "receiptId", "reason")
                .containsAll(args.keySet()));
        require(args.has("receiptId") == (action == Action.Evidence));
        require(args.has("reason") == (action == Action.Block));
        if (action == Action.Block) {
            String reason = text(args.get("reason"));
            require(!reason.isBlank() && reason.codePointCount(0, reason.length()) <= 1024);
        }
        return new Command(action, id(args, "questId"), id(args, "attemptId"), positive(args, "generation"),
                positive(args, "outcomeRev"), action == Action.Evidence ? id(args, "receiptId") : null);
    }

    static JsonObject check(String seat, Command command, Lookup lookup) {
        Context ctx = lookup.resolve(seat, command.questId(), command.attemptId(), command.receiptId());
        require(ctx != null && command.attemptId().equals(ctx.attemptId()));
        JsonObject input = parse(ctx.protectedInput());
        if (command.action() == Action.Evidence) shape(input, "state", "observed", "admission", "evidence");
        else shape(input, "state", "observed", "admission");
        OutcomeInput data = new OutcomeInput(input);
        JsonObject turn = admission(input.get("admission"));
        require(seat.equals(id(turn, "workerId")) && command.questId().equals(id(turn, "questId"))
                && command.questId().equals(id(data.state, "questId")) && data.pinned(turn)
                && command.generation() == positive(data.contract, "generation")
                && command.generation() == positive(turn, "generation")
                && command.outcomeRev() == positive(turn, "outcomeRev"));
        if (!OutcomeV2.matches(data)) return report(false, "quarantined_unexpected_head");
        Phase expected = command.action() == Action.Start ? Phase.READY : Phase.STARTED;
        if (ctx.phase() != expected) return report(false, "wrong_phase");
        if (command.action() == Action.Complete && data.accepted.size() != data.criteria.size())
            return report(false, "pending_evidence");
        if (command.action() == Action.Evidence) {
            JsonObject evidence = object(input.get("evidence"));
            require(command.receiptId().equals(id(object(evidence.get("proof")), "receiptId")));
            String result = OutcomeV2.evaluate(input).get("result").getAsString();
            // A candidate row has only been checked. Never claim that the host persisted it.
            if ("recorded".equals(result)) return report(true, "valid");
            return report("already_recorded".equals(result), result);
        }
        return report(true, "valid");
    }

    private static JsonObject report(boolean valid, String status) {
        JsonObject response = new JsonObject();
        response.addProperty("valid", valid);
        response.addProperty("status", status);
        return response;
    }
}
