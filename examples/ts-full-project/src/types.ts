export interface Entity {
  readonly id: number;
  name: string;
}

export type Result<T, E = string> =
  | { ok: true; value: T }
  | { ok: false; error: E };

export type Pair<A, B> = [A, B];

export function ok<T>(value: T): Result<T, never> {
  return { ok: true, value };
}

export function err<E>(error: E): Result<never, E> {
  return { ok: false, error };
}

export function identity<T>(x: T): T {
  return x;
}

export function mapResult<T, U, E>(res: Result<T, E>, fn: (v: T) => U): Result<U, E> {
  if (res.ok) {
    return ok(fn(res.value));
  }
  return res;
}

export const defaultConfig = {
  retries: 3,
  mode: "beam",
} satisfies Record<string, string | number>;

export function unwrapNonNull<T>(val: T | null | undefined): T {
  return val!;
}

export function castAsString(val: unknown): string {
  return val as string;
}
