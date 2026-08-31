import { BridgeError } from "../protocol";

export type PatchOperation = "replace" | "append" | "prepend" | "delete";

function linesWithOffsets(content: string): Array<{ text: string; start: number; end: number }> {
  const lines: Array<{ text: string; start: number; end: number }> = [];
  let start = 0;
  for (const match of content.matchAll(/.*(?:\n|$)/g)) {
    const raw = match[0];
    if (raw.length === 0) continue;
    const text = raw.endsWith("\n") ? raw.slice(0, -1) : raw;
    lines.push({ text, start, end: start + raw.length });
    start += raw.length;
  }
  return lines;
}

function combine(original: string, start: number, end: number, replacement: string): string {
  return original.slice(0, start) + replacement + original.slice(end);
}

export function patchHeading(
  original: string,
  heading: string,
  operation: PatchOperation,
  content: string,
): string {
  const lines = linesWithOffsets(original);
  const wanted = heading.trim().replace(/^#+\s*/, "");
  const index = lines.findIndex((line) => {
    const match = /^(#{1,6})\s+(.+?)\s*#*\s*$/.exec(line.text);
    return match?.[2]?.trim() === wanted;
  });
  const headingLine = lines[index];
  if (index < 0 || headingLine === undefined) {
    throw new BridgeError("NOT_FOUND", `Heading not found: ${heading}`);
  }
  const level = /^(#{1,6})\s/.exec(headingLine.text)?.[1]?.length ?? 6;
  let sectionEnd = original.length;
  for (let candidateIndex = index + 1; candidateIndex < lines.length; candidateIndex += 1) {
    const candidate = lines[candidateIndex];
    if (candidate === undefined) continue;
    const nextLevel = /^(#{1,6})\s/.exec(candidate.text)?.[1]?.length;
    if (nextLevel !== undefined && nextLevel <= level) {
      sectionEnd = candidate.start;
      break;
    }
  }
  if (operation === "delete") return combine(original, headingLine.start, sectionEnd, "");
  const bodyStart = headingLine.end;
  const currentBody = original.slice(bodyStart, sectionEnd);
  const normalized = content.length === 0 || content.endsWith("\n") ? content : `${content}\n`;
  if (operation === "replace") return combine(original, bodyStart, sectionEnd, normalized);
  if (operation === "prepend") return combine(original, bodyStart, sectionEnd, normalized + currentBody);
  return combine(original, bodyStart, sectionEnd, currentBody + normalized);
}

export function patchBlock(
  original: string,
  rawBlockId: string,
  operation: PatchOperation,
  content: string,
): string {
  const id = rawBlockId.replace(/^\^/, "").trim();
  if (!/^[A-Za-z0-9-]+$/.test(id)) {
    throw new BridgeError("INVALID_ARGS", "Invalid block ID");
  }
  const lines = linesWithOffsets(original);
  const idExpression = new RegExp(`(?:^|\\s)\\^${id.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")}\\s*$`);
  const idIndex = lines.findIndex((line) => idExpression.test(line.text));
  const idLine = lines[idIndex];
  if (idIndex < 0 || idLine === undefined) {
    throw new BridgeError("NOT_FOUND", `Block not found: ^${id}`);
  }
  let firstIndex = idIndex;
  while (firstIndex > 0) {
    const previous = lines[firstIndex - 1];
    if (previous === undefined || previous.text.trim() === "" || /^#{1,6}\s/.test(previous.text)) break;
    firstIndex -= 1;
  }
  const firstLine = lines[firstIndex];
  if (firstLine === undefined) throw new BridgeError("INTERNAL", "Could not resolve block range");
  const start = firstLine.start;
  const end = idLine.end;
  if (operation === "delete") return combine(original, start, end, "");
  const current = original.slice(start, end).replace(idExpression, "").trimEnd();
  const updated =
    operation === "replace"
      ? content
      : operation === "prepend"
        ? `${content}${content.endsWith("\n") ? "" : "\n"}${current}`
        : `${current}${current.endsWith("\n") ? "" : "\n"}${content}`;
  const replacement = `${updated.trimEnd()} ^${id}\n`;
  return combine(original, start, end, replacement);
}
