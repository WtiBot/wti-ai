package wti.ai.workflow;

import java.util.List;

/**
 * Application boundary for an explicitly enabled workflow session. All calls
 * receive the verified seat, never a caller-selected owner. Implementations
 * own authorization, storage and the clock. Timestamps are epoch milliseconds.
 */
public interface WorkflowHost extends WorkflowValidation.Lookup {
    /**
     * Compare the validated snapshot with current authorized state and apply
     * the command in one transaction. Recheck scope, admission, phase, pins,
     * generation and evidence. Deduplicate retries. Return a receipt only
     * after confirmation, or null on conflict, denial or uncertain outcome.
     */
    Receipt commit(String seat, WorkflowValidation.Command command, WorkflowValidation.Context expected);

    /** Return only this seat's permitted ready attempts. A missing result means unavailable. */
    List<ReadyItem> listReady(String seat);

    /** Activity time recorded by the host for this committed action. */
    record Receipt(long lastActivityAt) {}

    /** The seat is checked again before projecting the item into the caller's result. */
    record ReadyItem(String seat, String questId, String attemptId, int generation,
                     int outcomeRev, long lastActivityAt) {}
}
