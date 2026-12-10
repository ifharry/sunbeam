/**
 * TypeScript declarations for `sunbeam` — First-Class BEAM/OTP Standard Library.
 *
 * Automatically scaffolded by `sb init` (`sunbeam init`) for full type-checking
 * and IntelliSense across `"sunbeam"` and all `"sunbeam/*"` modules.
 */

declare module "sunbeam/gen_server" {
  /** Opaque BEAM process identifier. */
  export interface Pid {
    readonly __sunbeam_pid: unique symbol;
  }

  /** Opaque caller reference passed to `handleCall` and `GenServer.reply(from, value)`. */
  export interface GenServerFrom {
    readonly __sunbeam_from: unique symbol;
  }

  /** Optional OTP GenServer transition controls (`continue`, `timeout`, `hibernate`). */
  export interface GenServerActionOptions {
    /** Schedule `handleContinue(arg, state)` immediately after this transition. */
    continue?: unknown;
    /** Deliver `"timeout"` to `handleInfo` after `timeout` ms of inactivity. */
    timeout?: number;
    /** Hibernate the BEAM process to minimize idle heap memory. */
    hibernate?: boolean;
  }

  /** Return values accepted by `GenServer.init`. */
  export type GenServerInitResult<State> =
    | ({ ok: State } & GenServerActionOptions)
    | { stop: unknown }
    | { ignore: true }
    | State;

  /** Return values accepted by `GenServer.handleCall`. */
  export type GenServerCallResult<Reply, State> =
    | ({ reply: Reply; state: State } & GenServerActionOptions)
    | [Reply, State]
    | ({ noreply: State } & GenServerActionOptions)
    | ({ noreply: true; state: State } & GenServerActionOptions)
    | { stop: unknown; reply: Reply; state: State }
    | { stop: unknown; state: State };

  /** Return values accepted by `GenServer.handleCast`, `handleInfo`, and `handleContinue`. */
  export type GenServerCastResult<State> =
    | ({ noreply: State } & GenServerActionOptions)
    | { stop: unknown; state: State }
    | State;

  /** Return values accepted by `GenServer.codeChange` during hot code reload. */
  export type GenServerCodeChangeResult<State> = { ok: State } | State;

  /**
   * First-class OTP GenServer callback interface.
   *
   * Implement via a TypeScript class (`class Counter implements GenServer<State, Call, Cast>`)
   * or a plain object (`const Counter: GenServer<State, Call, Cast> = { ... }`).
   */
  export interface GenServer<
    State = any,
    Call = any,
    Cast = any,
    Info = any,
    Reply = any,
  > {
    init(arg: any): GenServerInitResult<State>;
    handleCall?(
      msg: Call,
      from: GenServerFrom,
      state: State,
    ): GenServerCallResult<Reply, State>;
    handleCast?(msg: Cast, state: State): GenServerCastResult<State>;
    handleInfo?(msg: Info, state: State): GenServerCastResult<State>;
    handleContinue?(arg: any, state: State): GenServerCastResult<State>;
    codeChange?(
      oldVsn: unknown,
      state: State,
      extra: unknown,
    ): GenServerCodeChangeResult<State>;
    terminate?(reason: unknown, state: State): void;
  }

  /** A GenServer implementation: class constructor, handler object, or factory function. */
  export type GenServerHandler<
    State = any,
    Call = any,
    Cast = any,
    Info = any,
    Reply = any,
  > =
    | (new () => GenServer<State, Call, Cast, Info, Reply>)
    | GenServer<State, Call, Cast, Info, Reply>
    | (() => GenServer<State, Call, Cast, Info, Reply>);

  /** Options for starting a GenServer. */
  export interface GenServerStartOptions {
    /** Register locally under this string name (converted to an Erlang atom internally). */
    name?: string;
    /** Register globally across the distributed BEAM cluster via OTP `global`. */
    global?: string;
    /** Startup timeout in milliseconds (default: 5000). */
    timeout?: number;
    /** Optional supervision child ID (used by `GenServer.childSpec`). */
    id?: string;
    /** Restart strategy for supervision (`"permanent" | "transient" | "temporary"`). */
    restart?: "permanent" | "transient" | "temporary";
    /** Shutdown timeout in milliseconds or `"brutal_kill"` / `"infinity"`. */
    shutdown?: number | "brutal_kill" | "infinity";
  }

  /** Target address for `GenServer.call`, `GenServer.cast`, and `GenServer.stop`. */
  export type GenServerTarget<Call = any, Cast = any> =
    | GenServerRef<Call, Cast>
    | Pid
    | string
    | { name: string; node?: string }
    | { global: string };

  /** Live reference to a running OTP GenServer. */
  export interface GenServerRef<Call = any, Cast = any> {
    readonly pid: Pid;
    readonly name: string | null;
    call<Reply = any>(msg: Call, timeoutMs?: number): Reply;
    cast(msg: Cast): void;
    stop(reason?: string, timeoutMs?: number): void;
    alive(): boolean;
  }

  /** OTP Supervisor child specification object. */
  export interface ChildSpec {
    id: string;
    start: (...args: any[]) => any;
    restart?: "permanent" | "transient" | "temporary";
    shutdown?: number | "brutal_kill" | "infinity";
    type?: "worker" | "supervisor";
  }

  export interface GenServerModule {
    startLink<State = any, Call = any, Cast = any, Info = any, Reply = any>(
      handler: GenServerHandler<State, Call, Cast, Info, Reply>,
      initArg?: any,
      opts?: GenServerStartOptions,
    ): GenServerRef<Call, Cast>;

    start<State = any, Call = any, Cast = any, Info = any, Reply = any>(
      handler: GenServerHandler<State, Call, Cast, Info, Reply>,
      initArg?: any,
      opts?: GenServerStartOptions,
    ): GenServerRef<Call, Cast>;

    call<Reply = any, Call = any>(
      target: GenServerTarget<Call, any>,
      msg: Call,
      timeoutMs?: number,
    ): Reply;

    cast<Cast = any>(target: GenServerTarget<any, Cast>, msg: Cast): void;

    stop(
      target: GenServerTarget<any, any>,
      reason?: string,
      timeoutMs?: number,
    ): void;

    whereis<Call = any, Cast = any>(
      nameOrGlobal: string | { name: string; node?: string } | { global: string },
    ): GenServerRef<Call, Cast> | null;

    /**
     * Either send an asynchronous reply to a `GenServerFrom` caller handle, OR build a
     * `{ reply, state }` callback return value.
     */
    reply(from: GenServerFrom, value: unknown): void;
    reply<Reply, State>(
      reply: Reply,
      state: State,
      opts?: GenServerActionOptions,
    ): { reply: Reply; state: State } & GenServerActionOptions;

    /** Build a `{ noreply: state }` callback return value. */
    noreply<State>(
      state: State,
      opts?: GenServerActionOptions,
    ): { noreply: State } & GenServerActionOptions;

    /** Build a `{ stop, state, reply? }` callback return value. */
    stopResult<State>(reason: unknown, state: State): { stop: unknown; state: State };
    stopResult<Reply, State>(
      reason: unknown,
      state: State,
      reply: Reply,
    ): { stop: unknown; reply: Reply; state: State };

    childSpec<State = any, Call = any, Cast = any, Info = any, Reply = any>(
      handler: GenServerHandler<State, Call, Cast, Info, Reply>,
      initArg?: any,
      opts?: GenServerStartOptions,
    ): ChildSpec;
  }

  /** Map of synchronous call methods in `defineServer`. */
  export type DefinedCallHandlers<State> = Record<
    string,
    (state: State, ...args: any[]) => GenServerCallResult<any, State>
  >;

  /** Map of asynchronous cast methods in `defineServer`. */
  export type DefinedCastHandlers<State> = Record<
    string,
    (state: State, ...args: any[]) => GenServerCastResult<State>
  >;

  type ExtractCallReply<F> = F extends (...args: any[]) => readonly [infer R, any]
    ? R
    : F extends (...args: any[]) => { reply: infer R; state: any }
      ? R
      : any;

  type TailParams<F> = F extends (state: any, ...args: infer A) => any ? A : never[];

  /** Specification object passed to `defineServer(...)`. */
  export interface DefineServerSpec<
    State,
    InitArg = any,
    Calls extends DefinedCallHandlers<State> = {},
    Casts extends DefinedCastHandlers<State> = {},
  > {
    init: (arg: InitArg) => GenServerInitResult<State>;
    calls?: Calls;
    casts?: Casts;
    info?: (msg: any, state: State) => GenServerCastResult<State>;
    continue?: (arg: any, state: State) => GenServerCastResult<State>;
    codeChange?: (oldVsn: unknown, state: State, extra: unknown) => GenServerCodeChangeResult<State>;
    terminate?: (reason: unknown, state: State) => void;
  }

  /** Strongly-typed server handle returned by `DefinedServer.startLink` / `connect` / `remote`. */
  export type DefinedServerHandle<
    Calls extends DefinedCallHandlers<any>,
    Casts extends DefinedCastHandlers<any>,
  > = GenServerRef<any, any> & {
    readonly [K in keyof Calls]: (...args: TailParams<Calls[K]>) => ExtractCallReply<Calls[K]>;
  } & {
    readonly [K in keyof Casts]: (...args: TailParams<Casts[K]>) => void;
  };

  /** Typed server definition returned by `defineServer(...)`. */
  export interface DefinedServer<
    InitArg,
    Calls extends DefinedCallHandlers<any>,
    Casts extends DefinedCastHandlers<any>,
  > {
    startLink(
      arg: InitArg,
      opts?: GenServerStartOptions,
    ): DefinedServerHandle<Calls, Casts>;
    start(
      arg: InitArg,
      opts?: GenServerStartOptions,
    ): DefinedServerHandle<Calls, Casts>;
    childSpec(arg: InitArg, opts?: GenServerStartOptions): ChildSpec;
    connect(
      target: GenServerTarget<any, any>,
    ): DefinedServerHandle<Calls, Casts>;
    remote(
      name: string,
      node: string,
    ): DefinedServerHandle<Calls, Casts>;
  }

  /**
   * Define a strongly-typed OTP GenServer with direct method calls and zero message-switch
   * boilerplate.
   */
  export function defineServer<
    State,
    InitArg = any,
    Calls extends DefinedCallHandlers<State> = {},
    Casts extends DefinedCastHandlers<State> = {},
  >(
    spec: DefineServerSpec<State, InitArg, Calls, Casts>,
  ): DefinedServer<InitArg, Calls, Casts>;

  export const GenServer: GenServerModule;
  export default GenServer;
}

declare module "sunbeam/supervisor" {
  import type { ChildSpec, Pid } from "sunbeam/gen_server";

  export type SupervisorStrategy =
    | "one_for_one"
    | "one_for_all"
    | "rest_for_one";

  export interface SupervisorOptions {
    strategy?: SupervisorStrategy;
    maxRestarts?: number;
    maxSeconds?: number;
    name?: string;
    children: ChildSpec[];
  }

  export interface SupervisorChildInfo {
    id: string;
    pid: Pid | null;
    type: "worker" | "supervisor";
    restart: string;
  }

  export interface SupervisorCounts {
    specs: number;
    active: number;
    supervisors: number;
    workers: number;
  }

  export interface SupervisorRef {
    readonly pid: Pid;
    readonly name: string | null;
    whichChildren(): SupervisorChildInfo[];
    countChildren(): SupervisorCounts;
    startChild(childSpec: ChildSpec): Pid;
    restartChild(id: string): Pid;
    terminateChild(id: string): void;
    deleteChild(id: string): void;
    stop(reason?: string): void;
    alive(): boolean;
  }

  export interface DynamicSupervisorOptions {
    name?: string;
    maxRestarts?: number;
    maxSeconds?: number;
    maxChildren?: number | "infinity";
  }

  export interface DynamicSupervisorRef {
    readonly pid: Pid;
    readonly name: string | null;
    startChild(childSpec: ChildSpec): Pid;
    terminateChild(pidOrRefOrId: Pid | { pid: Pid } | string): void;
    whichChildren(): SupervisorChildInfo[];
    countChildren(): SupervisorCounts;
    stop(reason?: string): void;
    alive(): boolean;
  }

  export interface SupervisorModule {
    startLink(opts: SupervisorOptions): SupervisorRef;
    start(opts: SupervisorOptions): SupervisorRef;
    childSpec(opts: SupervisorOptions & { id?: string }): ChildSpec;
  }

  export interface DynamicSupervisorModule {
    startLink(opts?: DynamicSupervisorOptions): DynamicSupervisorRef;
    start(opts?: DynamicSupervisorOptions): DynamicSupervisorRef;
    childSpec(opts?: DynamicSupervisorOptions & { id?: string }): ChildSpec;
  }

  export const Supervisor: SupervisorModule;
  export const DynamicSupervisor: DynamicSupervisorModule;
  export default Supervisor;
}

declare module "sunbeam/agent" {
  import type { ChildSpec, Pid } from "sunbeam/gen_server";

  export interface AgentOptions {
    name?: string;
    global?: string;
    id?: string;
    restart?: "permanent" | "transient" | "temporary";
  }

  export interface AgentRef<T = any> {
    readonly pid: Pid;
    readonly name: string | null;
    get<R = T>(fn: (state: T) => R, timeoutMs?: number): R;
    update(fn: (state: T) => T, timeoutMs?: number): void;
    getAndUpdate<R>(fn: (state: T) => [R, T] | { value: R; state: T }, timeoutMs?: number): R;
    cast(fn: (state: T) => T): void;
    stop(reason?: string): void;
    alive(): boolean;
  }

  export interface AgentModule {
    startLink<T>(initFn: () => T, opts?: AgentOptions): AgentRef<T>;
    start<T>(initFn: () => T, opts?: AgentOptions): AgentRef<T>;
    childSpec<T>(initFn: () => T, opts?: AgentOptions): ChildSpec;
    get<T, R = T>(agent: AgentRef<T> | string, fn: (state: T) => R, timeoutMs?: number): R;
    update<T>(agent: AgentRef<T> | string, fn: (state: T) => T, timeoutMs?: number): void;
    getAndUpdate<T, R>(
      agent: AgentRef<T> | string,
      fn: (state: T) => [R, T] | { value: R; state: T },
      timeoutMs?: number,
    ): R;
    stop(agent: AgentRef<any> | string, reason?: string): void;
  }

  export const Agent: AgentModule;
  export default Agent;
}

declare module "sunbeam/task" {
  import type { ChildSpec, Pid } from "sunbeam/gen_server";

  export interface TaskRef<T = any> {
    readonly pid: Pid;
    await(timeoutMs?: number): T;
    yield(timeoutMs?: number): { ok: T } | { exit: unknown } | null;
    shutdown(timeoutMs?: number): { ok: T } | { exit: unknown } | null;
  }

  export interface AsyncStreamOptions {
    maxConcurrency?: number;
    timeout?: number;
    ordered?: boolean;
  }

  export interface TaskModule {
    async<T>(fn: () => T): TaskRef<T>;
    start(fn: () => void): Pid;
    startLink(fn: () => void): Pid;
    childSpec(fn: () => void, opts?: { id?: string; restart?: "permanent" | "transient" | "temporary" }): ChildSpec;
    await<T>(task: TaskRef<T>, timeoutMs?: number): T;
    awaitMany<T>(tasks: TaskRef<T>[], timeoutMs?: number): T[];
    yield<T>(task: TaskRef<T>, timeoutMs?: number): { ok: T } | { exit: unknown } | null;
    shutdown<T>(task: TaskRef<T>, timeoutMs?: number): { ok: T } | { exit: unknown } | null;
    asyncStream<T, R>(
      items: Iterable<T> | T[],
      fn: (item: T) => R,
      opts?: AsyncStreamOptions,
    ): R[];
    /** Run all functions in parallel BEAM processes and return their results in order. */
    parallel<T>(fns: (() => T)[], timeoutMs?: number): T[];
    /** Run all functions in parallel BEAM processes and return the first completed result. */
    race<T>(fns: (() => T)[], timeoutMs?: number): T;
  }

  export const Task: TaskModule;
  export default Task;
}

declare module "sunbeam/ets" {
  export type EtsTableType = "set" | "ordered_set" | "bag" | "duplicate_bag";
  export type EtsAccess = "public" | "protected" | "private";

  export interface EtsOptions {
    name?: string;
    type?: EtsTableType;
    access?: EtsAccess;
    readConcurrency?: boolean;
    writeConcurrency?: boolean | "auto";
  }

  export interface EtsTable<K = any, V = any> {
    readonly name: string | null;
    readonly size: number;
    get(key: K): V | undefined;
    set(key: K, value: V): void;
    put(key: K, value: V): void;
    has(key: K): boolean;
    delete(key: K): boolean;
    entries(): [K, V][];
    keys(): K[];
    values(): V[];
    clear(): void;
    drop(): void;
    updateCounter(key: K, incr: number, defaultVal?: number): number;
  }

  export interface EtsModule {
    new<K = any, V = any>(opts?: EtsOptions): EtsTable<K, V>;
    create<K = any, V = any>(opts?: EtsOptions): EtsTable<K, V>;
    open<K = any, V = any>(name: string): EtsTable<K, V> | null;
  }

  export const ETS: EtsModule;
  export default ETS;
}

declare module "sunbeam/registry" {
  import type { ChildSpec, Pid } from "sunbeam/gen_server";

  export interface RegistryOptions {
    name: string;
    keys?: "unique" | "duplicate";
    id?: string;
  }

  export interface RegistryEntry<V = any> {
    pid: Pid;
    value: V;
  }

  export interface RegistryRef<K = any, V = any> {
    readonly pid: Pid;
    readonly name: string;
    register(key: K, value?: V): void;
    unregister(key: K): void;
    lookup(key: K): RegistryEntry<V>[];
    keys(pid?: Pid): K[];
    dispatch(key: K, fn: (entries: RegistryEntry<V>[]) => void): void;
    count(): number;
    stop(): void;
  }

  export interface RegistryModule {
    startLink<K = any, V = any>(opts: RegistryOptions): RegistryRef<K, V>;
    childSpec(opts: RegistryOptions): ChildSpec;
    register<K = any, V = any>(name: string, key: K, value?: V): void;
    unregister<K = any>(name: string, key: K): void;
    lookup<K = any, V = any>(name: string, key: K): RegistryEntry<V>[];
    dispatch<K = any, V = any>(
      name: string,
      key: K,
      fn: (entries: RegistryEntry<V>[]) => void,
    ): void;
  }

  export const Registry: RegistryModule;
  export default Registry;
}

declare module "sunbeam/process" {
  import type { GenServerRef, Pid } from "sunbeam/gen_server";

  export interface MonitorRef {
    readonly __sunbeam_monitor_ref: unique symbol;
  }

  export type ProcessTarget =
    | Pid
    | GenServerRef<any, any>
    | string
    | { name: string; node?: string };

  export interface ProcessModule {
    self(): Pid;
    spawn(fn: () => void): Pid;
    spawnLink(fn: () => void): Pid;
    send(target: ProcessTarget, msg: unknown): void;
    receive<T = any>(timeoutMs?: number): T | undefined;
    monitor(pid: Pid | GenServerRef<any, any>): MonitorRef;
    demonitor(ref: MonitorRef): void;
    link(pid: Pid | GenServerRef<any, any>): void;
    unlink(pid: Pid | GenServerRef<any, any>): void;
    register(name: string, pid?: Pid): void;
    unregister(name: string): void;
    whereis(name: string): Pid | null;
    alive(pid: Pid | GenServerRef<any, any>): boolean;
    exit(pid: Pid | GenServerRef<any, any>, reason?: string): void;
    sleep(ms: number): void;
    flag(flag: string, value: unknown): unknown;
    info(pid?: Pid): Record<string, unknown> | null;
  }

  export const Process: ProcessModule;
  export default Process;
}

declare module "sunbeam/cluster" {
  import type { ChildSpec, GenServerRef, Pid } from "sunbeam/gen_server";

  export interface EpmdStrategyOptions {
    hosts: string[];
    pollingInterval?: number;
  }

  export interface LocalEpmdStrategyOptions {
    prefix?: string;
    pollingInterval?: number;
  }

  export interface GossipStrategyOptions {
    port?: number;
    multicastAddr?: string;
    secret?: string;
    broadcastOnly?: boolean;
    pollingInterval?: number;
  }

  export interface DnsStrategyOptions {
    query: string;
    nodeBasename: string;
    pollingInterval?: number;
  }

  export interface ClusterStrategyConfig {
    readonly strategy: "epmd" | "local_epmd" | "gossip" | "dns";
    readonly config: Record<string, unknown>;
  }

  export interface ClusterStartOptions {
    topologies: Record<string, ClusterStrategyConfig>;
    name?: string;
    id?: string;
  }

  export interface ClusterRef {
    readonly pid: Pid;
    readonly name: string | null;
    stop(): void;
    alive(): boolean;
  }

  export interface BroadcastCallResult<Reply = any> {
    replies: Record<string, Reply>;
    badNodes: string[];
  }

  export interface ClusterStrategyFactory {
    Epmd(opts: EpmdStrategyOptions): ClusterStrategyConfig;
    LocalEpmd(opts?: LocalEpmdStrategyOptions): ClusterStrategyConfig;
    Gossip(opts?: GossipStrategyOptions): ClusterStrategyConfig;
    Dns(opts: DnsStrategyOptions): ClusterStrategyConfig;
  }

  export interface ClusterModule {
    readonly Strategy: ClusterStrategyFactory;
    startLink(opts: ClusterStartOptions): ClusterRef;
    childSpec(opts: ClusterStartOptions): ChildSpec;
    self(): string;
    nodes(): string[];
    isDistributed(): boolean;
    connect(nodeName: string): boolean;
    disconnect(nodeName: string): boolean;
    onNodeUp(cb: (nodeName: string) => void): () => void;
    onNodeDown(cb: (nodeName: string) => void): () => void;
    callGlobal<Reply = any>(name: string, msg: unknown, timeoutMs?: number): Reply;
    castGlobal(name: string, msg: unknown): void;
    /** Call a registered GenServer `name` across all nodes in the cluster (including self). */
    broadcastCall<Reply = any>(
      name: string,
      msg: unknown,
      timeoutMs?: number,
    ): BroadcastCallResult<Reply>;
    pgJoin(group: string, pidOrRef?: Pid | GenServerRef<any, any>): void;
    pgLeave(group: string, pidOrRef?: Pid | GenServerRef<any, any>): void;
    pgMembers(group: string): Pid[];
    pgLocalMembers(group: string): Pid[];
    pgBroadcast(group: string, msg: unknown): void;
    rpc<R = any>(node: string, mod: string, fun: string, args?: unknown[]): R;
  }

  export const Cluster: ClusterModule;
  export default Cluster;
}

declare module "sunbeam/hot_reload" {
  export interface HotReloadUpgradeOptions {
    oldVsn?: unknown;
    extra?: unknown;
    file?: string;
  }

  export interface HotReloadResult {
    upgradedModules: string[];
    upgradedServers: number;
  }

  export interface HotReloadModule {
    upgradeModule(
      modName: string,
      beamBytes: Uint8Array | Buffer,
      opts?: HotReloadUpgradeOptions,
    ): HotReloadResult;
    upgradeFromDir(dirPath: string, opts?: HotReloadUpgradeOptions): HotReloadResult;
  }

  export const HotReload: HotReloadModule;
  export default HotReload;
}

declare module "sunbeam/pubsub" {
  import type { GenServerRef, Pid } from "sunbeam/gen_server";

  export interface PubSubModule {
    /** Subscribe a process (default: `Process.self()`) to a cluster-wide topic. */
    subscribe(topic: string, pidOrRef?: Pid | GenServerRef<any, any>): void;
    /** Unsubscribe a process (default: `Process.self()`) from a topic. */
    unsubscribe(topic: string, pidOrRef?: Pid | GenServerRef<any, any>): void;
    /** Broadcast `msg` to all subscribers of `topic` across the cluster. */
    broadcast(topic: string, msg: unknown): void;
    /** Broadcast `msg` to all subscribers of `topic` except `fromPid`. */
    broadcastFrom(
      fromPid: Pid | GenServerRef<any, any>,
      topic: string,
      msg: unknown,
    ): void;
    /** List all cluster-wide subscriber PIDs for `topic`. */
    subscribers(topic: string): Pid[];
  }

  export const PubSub: PubSubModule;
  export default PubSub;
}

declare module "sunbeam/cache" {
  import type { ChildSpec, Pid } from "sunbeam/gen_server";

  export interface CacheOptions {
    name?: string;
    /** Default entry TTL in milliseconds (optional; omit for no default expiry). */
    ttlMs?: number;
    /** Background expiration sweep interval in milliseconds (default: 5000). */
    sweepIntervalMs?: number;
    id?: string;
    restart?: "permanent" | "transient" | "temporary";
  }

  export interface CacheStats {
    size: number;
    hits: number;
    misses: number;
    evictions: number;
  }

  export interface CacheRef<K = any, V = any> {
    readonly pid: Pid;
    readonly name: string | null;
    get(key: K): V | undefined;
    set(key: K, value: V, ttlMs?: number): void;
    /** Return cached value for `key`, or compute, store, and return `computeFn()`. */
    fetch(key: K, computeFn: () => V, ttlMs?: number): V;
    has(key: K): boolean;
    delete(key: K): boolean;
    clear(): void;
    size(): number;
    stats(): CacheStats;
    stop(reason?: string): void;
  }

  export interface CacheModule {
    startLink<K = any, V = any>(opts?: CacheOptions): CacheRef<K, V>;
    start<K = any, V = any>(opts?: CacheOptions): CacheRef<K, V>;
    childSpec(opts?: CacheOptions): ChildSpec;
    get<K = any, V = any>(cache: CacheRef<K, V> | string, key: K): V | undefined;
    set<K = any, V = any>(
      cache: CacheRef<K, V> | string,
      key: K,
      value: V,
      ttlMs?: number,
    ): void;
    fetch<K = any, V = any>(
      cache: CacheRef<K, V> | string,
      key: K,
      computeFn: () => V,
      ttlMs?: number,
    ): V;
    has<K = any>(cache: CacheRef<K, any> | string, key: K): boolean;
    delete<K = any>(cache: CacheRef<K, any> | string, key: K): boolean;
    clear(cache: CacheRef<any, any> | string): void;
    size(cache: CacheRef<any, any> | string): number;
    stats(cache: CacheRef<any, any> | string): CacheStats;
    stop(cache: CacheRef<any, any> | string, reason?: string): void;
  }

  export const Cache: CacheModule;
  export default Cache;
}

declare module "sunbeam/application" {
  import type { ClusterStartOptions } from "sunbeam/cluster";
  import type { ChildSpec } from "sunbeam/gen_server";
  import type { SupervisorRef, SupervisorStrategy } from "sunbeam/supervisor";

  export interface ApplicationStartOptions {
    name?: string;
    strategy?: SupervisorStrategy;
    maxRestarts?: number;
    maxSeconds?: number;
    /** Optional cluster topologies — automatically supervised ahead of `children`. */
    cluster?: ClusterStartOptions["topologies"] | ClusterStartOptions;
    children: ChildSpec[];
  }

  export interface ApplicationRef {
    readonly supervisor: SupervisorRef;
    stop(reason?: string): void;
  }

  export interface ApplicationModule {
    start(opts: ApplicationStartOptions): ApplicationRef;
    stop(app: ApplicationRef | SupervisorRef | string, reason?: string): void;
  }

  export const Application: ApplicationModule;
  export default Application;
}

declare module "sunbeam" {
  export {
    GenServer,
    defineServer,
    type Pid,
    type GenServerFrom,
    type GenServerActionOptions,
    type GenServerInitResult,
    type GenServerCallResult,
    type GenServerCastResult,
    type GenServerCodeChangeResult,
    type GenServerHandler,
    type GenServerStartOptions,
    type GenServerTarget,
    type GenServerRef,
    type ChildSpec,
    type GenServerModule,
    type DefinedCallHandlers,
    type DefinedCastHandlers,
    type DefineServerSpec,
    type DefinedServerHandle,
    type DefinedServer,
  } from "sunbeam/gen_server";

  export {
    Supervisor,
    DynamicSupervisor,
    type SupervisorStrategy,
    type SupervisorOptions,
    type SupervisorChildInfo,
    type SupervisorCounts,
    type SupervisorRef,
    type DynamicSupervisorOptions,
    type DynamicSupervisorRef,
    type SupervisorModule,
    type DynamicSupervisorModule,
  } from "sunbeam/supervisor";

  export {
    Agent,
    type AgentOptions,
    type AgentRef,
    type AgentModule,
  } from "sunbeam/agent";

  export {
    Task,
    type TaskRef,
    type AsyncStreamOptions,
    type TaskModule,
  } from "sunbeam/task";

  export {
    ETS,
    type EtsTableType,
    type EtsAccess,
    type EtsOptions,
    type EtsTable,
    type EtsModule,
  } from "sunbeam/ets";

  export {
    Registry,
    type RegistryOptions,
    type RegistryEntry,
    type RegistryRef,
    type RegistryModule,
  } from "sunbeam/registry";

  export {
    Process,
    type MonitorRef,
    type ProcessTarget,
    type ProcessModule,
  } from "sunbeam/process";

  export {
    Cluster,
    type EpmdStrategyOptions,
    type LocalEpmdStrategyOptions,
    type GossipStrategyOptions,
    type DnsStrategyOptions,
    type ClusterStrategyConfig,
    type ClusterStartOptions,
    type ClusterRef,
    type BroadcastCallResult,
    type ClusterStrategyFactory,
    type ClusterModule,
  } from "sunbeam/cluster";

  export {
    HotReload,
    type HotReloadUpgradeOptions,
    type HotReloadResult,
    type HotReloadModule,
  } from "sunbeam/hot_reload";

  export {
    PubSub,
    type PubSubModule,
  } from "sunbeam/pubsub";

  export {
    Cache,
    type CacheOptions,
    type CacheStats,
    type CacheRef,
    type CacheModule,
  } from "sunbeam/cache";

  export {
    Application,
    type ApplicationStartOptions,
    type ApplicationRef,
    type ApplicationModule,
  } from "sunbeam/application";
}
