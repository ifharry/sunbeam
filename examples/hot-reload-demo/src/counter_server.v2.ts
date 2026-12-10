import { GenServer, Process } from "sunbeam";

export interface CounterState {
  count: number;
  version: string;
  migrations: number;
}

export type CounterCall =
  | { type: "info" }
  | { type: "inc"; by: number }
  | { type: "shutdown" };

/**
 * Version 2 of StatefulCounter:
 * - `codeChange` migrates the live v1 state in-place (preserving `count` and bumping `migrations`).
 * - `inc` now adds `by * 10` (10x multiplier) and reports `version: "v2"`.
 */
export class StatefulCounter implements GenServer<CounterState, CounterCall> {
  init(start: number) {
    return {
      ok: {
        count: typeof start === "number" ? start : 0,
        version: "v2",
        migrations: 0,
      },
    };
  }

  handleCall(msg: CounterCall, _from: unknown, state: CounterState) {
    switch (msg.type) {
      case "info":
        return {
          reply: {
            count: state.count,
            version: "v2",
            migrations: state.migrations,
            pid: String(Process.self()),
          },
          state,
        };

      case "inc": {
        const next: CounterState = {
          ...state,
          count: state.count + Number(msg.by ?? 1) * 10,
        };
        return {
          reply: {
            count: next.count,
            version: "v2",
            migrations: next.migrations,
          },
          state: next,
        };
      }

      case "shutdown":
        return { stop: "normal", reply: "bye", state };
    }
  }

  codeChange(_oldVsn: unknown, state: CounterState, _extra: unknown) {
    return {
      ok: {
        count: state.count,
        version: "v2",
        migrations: Number(state.migrations ?? 0) + 1,
      },
    };
  }
}

export default StatefulCounter;
