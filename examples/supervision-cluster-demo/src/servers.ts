import { GenServer } from "sunbeam";

export type CounterCall =
  | { type: "get" }
  | { type: "inc"; by?: number }
  | { type: "shutdown" };

export type CounterCast = { type: "add"; by: number };

/**
 * Class-based GenServer implementing `GenServer<number, CounterCall, CounterCast>`.
 */
export class Counter implements GenServer<number, CounterCall, CounterCast> {
  init(start: number) {
    return { ok: typeof start === "number" ? start : 0 };
  }

  handleCall(msg: CounterCall, _from: unknown, state: number) {
    switch (msg.type) {
      case "get":
        return { reply: state, state };
      case "inc": {
        const next = state + Number(msg.by ?? 1);
        return { reply: next, state: next };
      }
      case "shutdown":
        return { stop: "normal", reply: "bye", state };
    }
  }

  handleCast(msg: CounterCast, state: number) {
    return { noreply: state + Number(msg.by ?? 0) };
  }
}

export type AuditCall =
  | { type: "record"; entry: string }
  | { type: "list" };

/**
 * Plain-object GenServer implementing `GenServer<string[], AuditCall>`.
 */
export const AuditLog: GenServer<string[], AuditCall> = {
  init(initial: string[]) {
    return { ok: Array.isArray(initial) ? [...initial] : [] };
  },

  handleCall(msg: AuditCall, _from: unknown, state: string[]) {
    if (msg.type === "record") {
      const next = [...state, msg.entry];
      return { reply: next.length, state: next };
    }
    return { reply: [...state], state };
  },
};
