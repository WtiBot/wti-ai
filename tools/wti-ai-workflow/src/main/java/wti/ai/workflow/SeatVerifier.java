package wti.ai.workflow;

/**
 * Supplied by the embedding host. Check the enrolled, active seat against the
 * authenticated transport, verify the signature covering the seat, fresh nonce
 * and exact UTF-8 request, and atomically consume the nonce once. Deny on
 * expiry, revocation, replay or uncertainty. The caller never chooses a key.
 */
@FunctionalInterface
public interface SeatVerifier {
    boolean verifyAndConsume(String enrolledSeat, Proof proof, String request);

    /** Detached request proof. Never include the nonce or signature in diagnostics. */
    record Proof(String seatId, String nonce, String signature) {
        @Override public String toString() { return "Proof[redacted]"; }
    }
}
