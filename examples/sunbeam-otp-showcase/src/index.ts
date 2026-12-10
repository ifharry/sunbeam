import strictAssert from "node:assert/strict";
import {
  defineServer,
  GenServer,
  Application,
  PubSub,
  Cache,
  Task,
  Process,
  Cluster,
} from "sunbeam";

/**
 * Proof 10: First-class `sunbeam` BEAM/OTP ergonomics showcase!
 * Exercises `defineServer`, `handleContinue`, `timeout`, `PubSub`, `Cache`,
 * `Application.start`, `Task.parallel`, and `Task.race` with zero `otp:interop`.
 */

const Counter = defineServer({
  init: (start: number) => ({ ok: start, continue: "warm_up" }),
  continue: (_arg: string, state: number) => ({ noreply: state + 100 }),
  calls: {
    get: (state: number) => [state, state],
    inc: (state: number, by: number) => [state + by, state + by],
  },
  casts: {
    add: (state: number, by: number) => state + by,
    reset: () => 0,
  },
});

let timedOutCount = 0;
const TimeoutServer: GenServer<number, { type: "ping" }, never, string> = {
  init(start: number) {
    return { ok: start, timeout: 25 };
  },
  handleCall(_msg, _from, state) {
    return GenServer.reply(state, state);
  },
  handleInfo(info, state) {
    if (info === "timeout") {
      timedOutCount += 1;
      return GenServer.noreply(state + 1);
    }
    return GenServer.noreply(state);
  },
};

function main() {
  // 1. Application.start with supervised defineServer + Cache + TimeoutServer
  const app = Application.start({
    name: "sunbeam_showcase_app",
    strategy: "one_for_one",
    children: [
      Counter.childSpec(5, { name: "sb_counter" }),
      Cache.childSpec({ name: "sb_cache", ttlMs: 80, sweepIntervalMs: 30 }),
      GenServer.childSpec(TimeoutServer, 0, { name: "sb_timeout" }),
    ],
  });

  try {
    // 2. defineServer handleContinue (init 5 + continue 100 = 105) + direct typed calls/casts + .remote
    const c = Counter.connect("sb_counter");
    strictAssert.strictEqual(c.get(), 105, "handleContinue must run right after init");
    strictAssert.strictEqual(c.inc(7), 112);
    const viaRemote = Counter.remote("sb_counter", Cluster.self());
    strictAssert.strictEqual(viaRemote.inc(3), 115, "defineServer.remote must invoke calls on target node");
    c.add(5);
    Process.sleep(15);
    strictAssert.strictEqual(c.get(), 120);
    c.reset();
    strictAssert.strictEqual(c.get(), 0);

    // 3. GenServer timeout -> handleInfo("timeout") + Cluster.broadcastCall
    Process.sleep(60);
    strictAssert.ok(timedOutCount >= 1, "TimeoutServer must receive timeout in handleInfo");
    strictAssert.ok(GenServer.call("sb_timeout", { type: "ping" }) >= 1);
    const bcast = Cluster.broadcastCall<number>("sb_timeout", { type: "ping" });
    strictAssert.strictEqual(bcast.badNodes.length, 0);
    strictAssert.ok(bcast.replies[Cluster.self()] >= 1, "Cluster.broadcastCall must return reply from self node");

    // 4. Cache (TTL + fetch + stats)
    const cache = Cache.startLink<string, number>({ ttlMs: 60, sweepIntervalMs: 25 });
    let computeCalls = 0;
    const v1 = cache.fetch("answer", () => {
      computeCalls += 1;
      return 42;
    });
    const v2 = cache.fetch("answer", () => {
      computeCalls += 1;
      return 999;
    });
    strictAssert.strictEqual(v1, 42);
    strictAssert.strictEqual(v2, 42);
    strictAssert.strictEqual(computeCalls, 1, "Cache.fetch must cache computed value");
    strictAssert.strictEqual(cache.has("answer"), true);
    Process.sleep(90);
    strictAssert.strictEqual(cache.get("answer"), undefined, "Cache entry must expire after ttlMs");
    cache.stop();

    // 5. PubSub (topic subscribe / broadcast / receive on a subscriber BEAM process)
    let pubsubGot: any = null;
    const subPid = Process.spawn(() => {
      PubSub.subscribe("events:demo");
      pubsubGot = Process.receive(1000);
      PubSub.unsubscribe("events:demo");
    });
    // Wait briefly until subscriber joins topic
    for (let i = 0; i < 40; i++) {
      if (PubSub.subscribers("events:demo").length >= 1) break;
      Process.sleep(5);
    }
    strictAssert.ok(PubSub.subscribers("events:demo").length >= 1);
    PubSub.broadcast("events:demo", { topic: "events:demo", value: "hello-pubsub" });
    for (let i = 0; i < 40; i++) {
      if (!Process.alive(subPid)) break;
      Process.sleep(5);
    }
    strictAssert.strictEqual(pubsubGot?.value, "hello-pubsub");

    // 6. Task.parallel & Task.race
    const parallelRes = Task.parallel([() => 10 + 1, () => 20 + 2, () => 30 + 3]);
    strictAssert.deepStrictEqual(parallelRes, [11, 22, 33]);

    const raceRes = Task.race([
      () => {
        Process.sleep(60);
        return "slow";
      },
      () => "fast",
    ]);
    strictAssert.strictEqual(raceRes, "fast");

    console.log("PROOF 10 PASSED: sunbeam-otp-showcase (defineServer, handleContinue, timeout, Cache, PubSub, Application, Task.parallel/race)");
  } finally {
    app.stop();
  }
}

main();
