import { describe, expect, it } from "vitest";
import { patchBlock, patchHeading } from "./patch";

describe("markdown target patching", () => {
  it("replaces a heading body without consuming its next peer", () => {
    expect(patchHeading("# A\nold\n# B\nkeep\n", "A", "replace", "new")).toBe(
      "# A\nnew\n# B\nkeep\n",
    );
  });

  it("preserves a block ID on replacement", () => {
    expect(patchBlock("before\n\nold ^item\nafter\n", "^item", "replace", "new")).toBe(
      "before\n\nnew ^item\nafter\n",
    );
  });
});
