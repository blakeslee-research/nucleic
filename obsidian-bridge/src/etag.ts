import { createHash } from "node:crypto";

/**
 * Stable content identity: bare lowercase SHA-256 hex, byte-identical to the host's
 * `ObsidianContentHash.etag`. The algorithm name travels in `ObsidianContentHash.algorithm`,
 * not in the etag itself — an `ifMatch` minted by either tier must compare equal on the other.
 */
export function contentEtag(content: string): string {
  return createHash("sha256").update(content, "utf8").digest("hex");
}

export function stableId(value: string): string {
  return createHash("sha256").update(value, "utf8").digest("hex").slice(0, 24);
}
