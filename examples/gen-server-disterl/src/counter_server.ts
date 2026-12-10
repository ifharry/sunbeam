import { GenServer, Cluster } from "sunbeam";

export interface CounterState {
  count: number;
  calls: number;
  casts: number;
  kv: Record<string, unknown>;
}

export type CounterCall =
  | { type: "get" }
  | { type: "increment"; by?: number }
  | { type: "put"; key: string; value: unknown }
  | { type: "get_kv"; key: string }
  | { type: "stats" }
  | { type: "shutdown" };

export type CounterCast =
  | { type: "add"; by?: number }
  | { type: "reset" };

/**
 * First-class TypeScript OTP `GenServer` — zero `otp:interop` boilerplate!
 * Implements `GenServer<CounterState, CounterCall, CounterCast>` directly.
 */
export class CounterServer implements GenServer<CounterState, CounterCall, CounterCast> {
  private onShutdown?: () => void;

  constructor(onShutdown?: () => void) {
    this.onShutdown = onShutdown;
  }

  init(startVal: number) {
    const state: CounterState = {
      count: typeof startVal === "number" ? startVal : 0,
      calls: 0,
      casts: 0,
      kv: {},
    };
    return { ok: state };
  }

  handleCall(msg: CounterCall, _from: unknown, state: CounterState) {
    state.calls += 1;

    switch (msg.type) {
      case "get":
        return { reply: state.count, state };

      case "increment":
        state.count += Number(msg.by ?? 1);
        return { reply: state.count, state };

      case "put":
        state.kv[msg.key] = msg.value;
        return { reply: "ok", state };

      case "get_kv":
        return { reply: state.kv[msg.key] ?? null, state };

      case "stats":
        return {
          reply: {
            count: state.count,
            calls: state.calls,
            casts: state.casts,
            keys: Object.keys(state.kv).sort(),
            node: Cluster.self(),
          },
          state,
        };

      case "shutdown":
        if (this.onShutdown) {
          this.onShutdown();
        }
        return { stop: "normal", reply: "bye", state };
    }
  }

  handleCast(msg: CounterCast, state: CounterState) {
    state.casts += 1;

    if (msg.type === "add") {
      state.count += Number(msg.by ?? 1);
    } else if (msg.type === "reset") {
      state.count = 0;
    }

    return { noreply: state };
  }
}

export function startCounterServer(
  name: string,
  initialCount = 0,
  onShutdown?: () => void,
) {
  return GenServer.startLink(new CounterServer(onShutdown), initialCount, { name });
}
