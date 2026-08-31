import type { CliData } from "obsidian";

export const BRIDGE_VERSION = "0.1.0";
export const API_VERSION = 1;

export type ErrorCode =
  | "NOT_FOUND"
  | "CONFLICT"
  | "RESTRICTED"
  | "UNSUPPORTED"
  | "INVALID_ARGS"
  | "INTERNAL";

export class BridgeError extends Error {
  constructor(
    readonly code: ErrorCode,
    message: string,
    readonly details?: unknown,
  ) {
    super(message);
    this.name = "BridgeError";
  }
}

export function ok(data: unknown): string {
  return JSON.stringify({ ok: true, data });
}

export function failure(error: unknown): string {
  const bridgeError =
    error instanceof BridgeError
      ? error
      : new BridgeError(
          "INTERNAL",
          error instanceof Error ? error.message : "Unexpected bridge failure",
        );
  return JSON.stringify({
    ok: false,
    error: {
      code: bridgeError.code,
      message: bridgeError.message,
      ...(bridgeError.details === undefined ? {} : { details: bridgeError.details }),
    },
  });
}

export function stringFlag(
  data: CliData,
  name: string,
  options: { required?: boolean; allowEmpty?: boolean } = {},
): string | undefined {
  const value = data[name];
  if (value === undefined) {
    if (options.required === true) {
      throw new BridgeError("INVALID_ARGS", `Missing required flag: ${name}`);
    }
    return undefined;
  }
  if (value.length === 0 && options.allowEmpty !== true) {
    throw new BridgeError("INVALID_ARGS", `Flag ${name} cannot be empty`);
  }
  return value;
}

export function booleanFlag(
  data: CliData,
  name: string,
  defaultValue = false,
): boolean {
  const value = data[name];
  if (value === undefined) return defaultValue;
  if (value === "true") return true;
  if (value === "false") return false;
  throw new BridgeError("INVALID_ARGS", `Flag ${name} must be true or false`);
}

export function integerFlag(
  data: CliData,
  name: string,
  defaultValue: number,
  minimum: number,
  maximum: number,
): number {
  const value = stringFlag(data, name);
  if (value === undefined) return defaultValue;
  if (!/^-?\d+$/.test(value)) {
    throw new BridgeError("INVALID_ARGS", `Flag ${name} must be an integer`);
  }
  const parsed = Number(value);
  if (!Number.isSafeInteger(parsed) || parsed < minimum || parsed > maximum) {
    throw new BridgeError(
      "INVALID_ARGS",
      `Flag ${name} must be between ${minimum} and ${maximum}`,
    );
  }
  return parsed;
}

export function enumFlag<const T extends readonly string[]>(
  data: CliData,
  name: string,
  values: T,
  defaultValue?: T[number],
): T[number] {
  const value = stringFlag(data, name);
  if (value === undefined && defaultValue !== undefined) return defaultValue;
  if (value !== undefined && values.includes(value)) return value as T[number];
  throw new BridgeError(
    "INVALID_ARGS",
    `Flag ${name} must be one of: ${values.join(", ")}`,
  );
}

export function parseJson<T>(value: string, flagName: string): T {
  try {
    return JSON.parse(value) as T;
  } catch {
    throw new BridgeError("INVALID_ARGS", `Flag ${flagName} must contain valid JSON`);
  }
}
