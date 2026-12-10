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
 * Version 1 of StatefulCounter: `inc` adds `by` (1x multiplier).
 * Hot-reloaded to v2 (`counter_server.v2.ts`) with ZERO downtime and ZERO lost state!
 */
export class StatefulCounter implements GenServer<CounterState, CounterCall> {
  init(start: number) {
    return {
      ok: {
        count: typeof start === "number" ? start : 0,
        version: "v1",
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
            version: "v1",
            migrations: state.migrations,
            pid: String(Process.self()),
          },
          state,
        };

      case "inc": {
        const next: CounterState = {
          ...state,
          count: state.count + Number(msg.by ?? 1),
        };
        return {
          reply: {
            count: next.count,
            version: "v1",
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
        version: "v1",
        migrations: Number(state.migrations ?? 0) + 1,
      },
    };
  }
}

export default StatefulCounter;
