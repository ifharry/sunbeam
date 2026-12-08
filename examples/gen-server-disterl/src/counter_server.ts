import * as tsGenServer from "otp:tsbeam_gen_server";
import * as erlang from "otp:erlang";
import * as interop from "otp:interop";

export interface CounterState {
  count: number;
  calls: number;
  casts: number;
  kv: Record<string, unknown>;
}

/**
 * Starts a genuine OTP `gen_server` implemented in TypeScript and registers it
 * under `{local, name}` so both local and remote BEAM nodes over disterl can
 * invoke it via standard `gen_server:call({name, node}, req)` / `cast`.
 */
export function startCounterServer(
  regName: string,
  initialCount = 0,
  onShutdown?: () => void
) {
  const callbacks = {
    init(startVal: number) {
      const state: CounterState = {
        count: typeof startVal === "number" ? startVal : 0,
        calls: 0,
        casts: 0,
        kv: {},
      };
      return { ok: state };
    },

    handleCall(request: any, _from: any, state: CounterState) {
      state.calls += 1;
      const op = Array.isArray(request) || interop.isTuple(request)
        ? String(request[0])
        : String(request);

      if (op === "get") {
        return { reply: state.count, state };
      }

      if (op === "increment") {
        const delta = Number(request[1] ?? 1);
        state.count += delta;
        return { reply: state.count, state };
      }

      if (op === "put") {
        const key = String(request[1]);
        const val = request[2];
        state.kv[key] = val;
        return { reply: interop.atom("ok"), state };
      }

      if (op === "get_kv") {
        const key = String(request[1]);
        return { reply: state.kv[key] ?? null, state };
      }

      if (op === "stats") {
        return {
          reply: {
            count: state.count,
            calls: state.calls,
            casts: state.casts,
            keys: Object.keys(state.kv).sort(),
            node: String(erlang.node()),
          },
          state,
        };
      }

      if (op === "shutdown") {
        if (onShutdown) {
          onShutdown();
        }
        return {
          stop: interop.atom("normal"),
          reply: interop.atom("bye"),
          state,
        };
      }

      return { reply: interop.tuple(interop.atom("error"), "unknown_call"), state };
    },

    handleCast(message: any, state: CounterState) {
      state.casts += 1;
      const op = Array.isArray(message) || interop.isTuple(message)
        ? String(message[0])
        : String(message);

      if (op === "add") {
        const delta = Number(message[1] ?? 1);
        state.count += delta;
      } else if (op === "reset") {
        state.count = 0;
      }

      return { noreply: state };
    },

    terminate(_reason: any, _state: CounterState) {
      return interop.atom("ok");
    },
  };

  return tsGenServer.start_link(
    interop.tuple(interop.atom("local"), interop.atom(regName)),
    callbacks,
    initialCount
  );
}
