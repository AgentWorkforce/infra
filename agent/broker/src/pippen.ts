/** Pippen's sandbox credentials belong to its authenticated caller's lease.
 * This descriptor intentionally has no native AssumeRole fallback, secret
 * reader or credential issuance function. Activate an adapter only after the
 * broker's Pippen client identity and requester-to-lease binding are proven.
 */
export const pippenLeaseSupport = Object.freeze({
  profile: "aa-sbx",
  account: "380254366376",
  route: "pippen-lease",
  status: "requires-pippen-lease-binding",
  nativeBrokerFallback: false,
  lifetimeSeconds: Object.freeze({ minimum: 900, maximum: 3600, cappedByLease: true }),
  reason: "Pippen owns the boundary-capped session role and deletes it on lease cleanup; a persistent broker target is not supported.",
  guide: "agent/broker/PIPPEN.md",
});
