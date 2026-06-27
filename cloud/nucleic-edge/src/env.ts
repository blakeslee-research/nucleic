// Bindings + secrets for the nucleic-edge Worker. See docs/CLOUD_INFRA.md and
// cloud/nucleic-edge/README.md for how each is provisioned.

export interface Env {
  // --- Phase A: DAU ---
  NUCLEIC_DAU: AnalyticsEngineDataset;

  // --- Phase B: relay ---
  ROOMS: DurableObjectNamespace;
  /** Revocation list: key `revoked:<deviceId>` present ⇒ that device's tokens are dead. */
  NUCLEIC_RELAY_TOKENS: KVNamespace;
  /** `<deviceId>` → JSON `{ token, env }` — the phone's APNS token, for relay-triggered wakes. */
  NUCLEIC_PUSH_TOKENS: KVNamespace;

  // Secrets (wrangler secret put)
  /** HMAC key the Worker signs/verifies relay tokens with. */
  RELAY_TOKEN_SECRET?: string;
  /** Bearer the host presents to mint membership tokens, revoke, or trigger an out-of-band push. */
  RELAY_ADMIN_SECRET?: string;

  // --- Phase C: APNS ---
  /** PKCS#8 PEM of the APNS auth key (.p8). */
  APNS_KEY_P8?: string;
  APNS_KEY_ID?: string;
  APNS_TEAM_ID?: string;
  /** APNS topic = the iOS bundle id, `xyz.blakeslee.nucleic.remote`. */
  APNS_TOPIC?: string;
  /** `sandbox` (default) | `production`. */
  APNS_ENV?: string;
}
