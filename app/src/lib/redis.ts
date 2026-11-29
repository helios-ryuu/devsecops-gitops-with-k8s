import net from "node:net";

type RespValue = string | number | null;

export interface RedisHealthResult {
  ok: boolean;
  latencyMs: number;
  error?: string;
}

export interface VisitCounterResult {
  count: number | null;
  connected: boolean;
  latencyMs: number;
  host: string;
  error?: string;
}

interface ExecuteOptions {
  timeoutMs?: number;
  retryOnStale?: boolean;
}

interface InFlightRequest {
  expected: number;
  replies: RespValue[];
  buffer: Buffer;
  timer: ReturnType<typeof setTimeout>;
  resolve: (replies: RespValue[]) => void;
  reject: (err: Error) => void;
}

interface AcquireResult {
  conn: PooledRedisConnection;
  reused: boolean;
}

interface PoolWaiter {
  deadline: number;
  timer: ReturnType<typeof setTimeout>;
  resolve: (res: AcquireResult) => void;
  reject: (err: Error) => void;
}

const DEFAULT_POOL_SIZE = 6;
const MIN_POOL_SIZE = 1;
const MAX_POOL_SIZE = 32;
const DEFAULT_IDLE_TIMEOUT_MS = 60_000;
const KEEPALIVE_INITIAL_DELAY_MS = 15_000;

function getRedisConfig() {
  const parsedPort = Number.parseInt(process.env.REDIS_PORT || "6379", 10);
  const parsedPoolSize = Number.parseInt(
    process.env.REDIS_POOL_SIZE || String(DEFAULT_POOL_SIZE),
    10
  );
  const poolSize = Number.isFinite(parsedPoolSize)
    ? Math.min(MAX_POOL_SIZE, Math.max(MIN_POOL_SIZE, parsedPoolSize))
    : DEFAULT_POOL_SIZE;

  return {
    host: process.env.REDIS_HOST || "127.0.0.1",
    port: Number.isFinite(parsedPort) && parsedPort > 0 ? parsedPort : 6379,
    password: process.env.REDIS_PASSWORD || "",
    poolSize,
    idleTimeoutMs: DEFAULT_IDLE_TIMEOUT_MS,
  };
}

function encodeCommand(args: string[]): Buffer {
  const chunks: Buffer[] = [Buffer.from(`*${args.length}\r\n`, "utf8")];
  for (const arg of args) {
    const byteLen = Buffer.byteLength(arg, "utf8");
    chunks.push(Buffer.from(`$${byteLen}\r\n`, "utf8"));
    chunks.push(Buffer.from(arg, "utf8"));
    chunks.push(Buffer.from("\r\n", "utf8"));
  }
  return Buffer.concat(chunks);
}

function tryParseValue(
  buf: Buffer,
  offset: number
): { value: RespValue; nextOffset: number } | null {
  if (offset >= buf.length) return null;
  const lineEnd = buf.indexOf("\r\n", offset);
  if (lineEnd === -1) return null;

  const prefix = String.fromCharCode(buf[offset]);
  const header = buf.toString("utf8", offset + 1, lineEnd);

  if (prefix === "+") {
    return { value: header, nextOffset: lineEnd + 2 };
  }
  if (prefix === ":") {
    return { value: Number.parseInt(header, 10), nextOffset: lineEnd + 2 };
  }
  if (prefix === "-") {
    throw new Error(header);
  }
  if (prefix === "$") {
    const len = Number.parseInt(header, 10);
    if (len === -1) {
      return { value: null, nextOffset: lineEnd + 2 };
    }
    const dataStart = lineEnd + 2;
    const dataEnd = dataStart + len;
    if (buf.length < dataEnd + 2) return null;
    const value = buf.toString("utf8", dataStart, dataEnd);
    return { value, nextOffset: dataEnd + 2 };
  }

  throw new Error(`Unsupported RESP prefix: ${prefix}`);
}

class PooledRedisConnection {
  private readonly socket: net.Socket;
  private readonly host: string;
  private readonly port: number;
  private readonly onDestroy: () => void;
  private alive = true;
  private inFlight: InFlightRequest | null = null;
  private idleTimer: ReturnType<typeof setTimeout> | null = null;
  private connectReject: ((err: Error) => void) | null = null;
  private connectTimer: ReturnType<typeof setTimeout> | null = null;

  private constructor(
    socket: net.Socket,
    host: string,
    port: number,
    onDestroy: () => void
  ) {
    this.socket = socket;
    this.host = host;
    this.port = port;
    this.onDestroy = onDestroy;

    this.socket.on("data", this.handleData);
    this.socket.on("error", this.handleError);
    this.socket.on("end", this.handleEnd);
    this.socket.on("close", this.handleClose);
  }

  static async connect(
    host: string,
    port: number,
    password: string,
    timeoutMs: number,
    onDestroy: () => void
  ): Promise<PooledRedisConnection> {
    if (timeoutMs <= 0) {
      throw new Error(`Redis connect timeout (${host}:${port})`);
    }

    const deadline = Date.now() + timeoutMs;
    const socket = net.createConnection({ host, port, family: 4 });
    socket.setNoDelay(true);
    socket.setKeepAlive(true, KEEPALIVE_INITIAL_DELAY_MS);

    const conn = new PooledRedisConnection(socket, host, port, onDestroy);

    try {
      await new Promise<void>((resolve, reject) => {
        const onConnect = () => {
          conn.clearConnectState();
          resolve();
        };

        conn.connectReject = (err: Error) => {
          socket.removeListener("connect", onConnect);
          conn.clearConnectState();
          reject(err);
        };

        conn.connectTimer = setTimeout(() => {
          socket.removeListener("connect", onConnect);
          const err = new Error(
            `Redis connect timeout after ${timeoutMs}ms (${host}:${port})`
          );
          conn.destroy(err);
        }, timeoutMs);

        socket.once("connect", onConnect);
      });

      if (password) {
        const authRemaining = deadline - Date.now();
        if (authRemaining <= 0) {
          throw new Error(
            `Redis AUTH timeout after ${timeoutMs}ms (${host}:${port})`
          );
        }
        await conn.send([["AUTH", password]], authRemaining);
      }

      return conn;
    } catch (err) {
      conn.destroy(err instanceof Error ? err : new Error(String(err)));
      throw err;
    }
  }

  private clearConnectState() {
    if (this.connectTimer) {
      clearTimeout(this.connectTimer);
      this.connectTimer = null;
    }
    this.connectReject = null;
  }

  isAlive(): boolean {
    return (
      this.alive &&
      !this.socket.destroyed &&
      this.socket.writable &&
      !this.socket.readableEnded
    );
  }

  armIdleTimer(ms: number, onIdleExpire: () => void) {
    this.clearIdleTimer();
    this.socket.unref();
    this.idleTimer = setTimeout(() => {
      this.idleTimer = null;
      onIdleExpire();
    }, ms);
    this.idleTimer.unref?.();
  }

  clearIdleTimer() {
    this.socket.ref();
    if (this.idleTimer) {
      clearTimeout(this.idleTimer);
      this.idleTimer = null;
    }
  }

  send(commands: string[][], timeoutMs: number): Promise<RespValue[]> {
    if (!this.isAlive()) {
      return Promise.reject(new Error("Redis connection is closed"));
    }
    if (this.inFlight) {
      return Promise.reject(new Error("Redis connection already has an active request"));
    }
    if (timeoutMs <= 0) {
      return Promise.reject(
        new Error(`Redis timeout after 0ms (${this.host}:${this.port})`)
      );
    }

    const payload = Buffer.concat(commands.map(encodeCommand));

    return new Promise<RespValue[]>((resolve, reject) => {
      const timer = setTimeout(() => {
        this.destroy(
          new Error(`Redis timeout after ${timeoutMs}ms (${this.host}:${this.port})`)
        );
      }, timeoutMs);

      this.inFlight = {
        expected: commands.length,
        replies: [],
        buffer: Buffer.alloc(0),
        timer,
        resolve,
        reject,
      };

      this.socket.write(payload, (err) => {
        if (err) {
          this.destroy(err);
        }
      });
    });
  }

  destroy(err?: Error) {
    if (!this.alive) return;
    this.alive = false;

    this.clearIdleTimer();

    const failure = err ?? new Error("Redis connection closed");

    if (this.connectReject) {
      const rejectConnect = this.connectReject;
      this.clearConnectState();
      rejectConnect(failure);
    }

    if (this.inFlight) {
      const pending = this.inFlight;
      this.inFlight = null;
      clearTimeout(pending.timer);
      pending.reject(failure);
    }

    this.socket.removeListener("data", this.handleData);
    this.socket.removeListener("error", this.handleError);
    this.socket.removeListener("end", this.handleEnd);
    this.socket.removeListener("close", this.handleClose);

    if (!this.socket.destroyed) {
      this.socket.destroy();
    }

    this.onDestroy();
  }

  private readonly handleData = (chunk: Buffer) => {
    const state = this.inFlight;
    if (!state) {
      this.destroy(new Error("Unexpected data received on idle Redis connection"));
      return;
    }

    state.buffer =
      state.buffer.length === 0 ? chunk : Buffer.concat([state.buffer, chunk]);

    let offset = 0;
    try {
      while (state.replies.length < state.expected) {
        const parsed = tryParseValue(state.buffer, offset);
        if (!parsed) break;
        state.replies.push(parsed.value);
        offset = parsed.nextOffset;
      }
    } catch (err) {
      this.destroy(err instanceof Error ? err : new Error(String(err)));
      return;
    }

    if (offset > 0) {
      state.buffer =
        offset === state.buffer.length
          ? Buffer.alloc(0)
          : state.buffer.subarray(offset);
    }

    if (state.replies.length === state.expected) {
      if (state.buffer.length > 0) {
        this.destroy(new Error("Trailing bytes after Redis response"));
        return;
      }
      clearTimeout(state.timer);
      this.inFlight = null;
      state.resolve(state.replies);
    }
  };

  private readonly handleError = (err: Error) => {
    this.destroy(err);
  };

  private readonly handleEnd = () => {
    this.destroy(new Error("Redis connection closed before receiving full reply"));
  };

  private readonly handleClose = () => {
    this.destroy(new Error("Redis connection closed"));
  };
}

class RedisSocketPool {
  private readonly host: string;
  private readonly port: number;
  private readonly password: string;
  private readonly maxSize: number;
  private readonly idleTimeoutMs: number;
  private readonly idle: PooledRedisConnection[] = [];
  private readonly waiters: PoolWaiter[] = [];
  private totalCount = 0;

  constructor(
    host: string,
    port: number,
    password: string,
    maxSize: number,
    idleTimeoutMs: number
  ) {
    this.host = host;
    this.port = port;
    this.password = password;
    this.maxSize = maxSize;
    this.idleTimeoutMs = idleTimeoutMs;
  }

  async acquire(timeoutMs: number): Promise<AcquireResult> {
    while (this.idle.length > 0) {
      const conn = this.idle.pop()!;
      conn.clearIdleTimer();
      if (conn.isAlive()) {
        return { conn, reused: true };
      }
      conn.destroy();
    }

    if (this.totalCount < this.maxSize) {
      return this.createFreshConnection(timeoutMs);
    }

    const deadline = Date.now() + timeoutMs;
    return new Promise<AcquireResult>((resolve, reject) => {
      const waiter: PoolWaiter = {
        deadline,
        timer: setTimeout(() => {
          const idx = this.waiters.indexOf(waiter);
          if (idx !== -1) this.waiters.splice(idx, 1);
          reject(
            new Error(
              `Redis pool acquire timeout after ${timeoutMs}ms (${this.host}:${this.port})`
            )
          );
        }, timeoutMs),
        resolve,
        reject,
      };
      this.waiters.push(waiter);
    });
  }

  release(conn: PooledRedisConnection) {
    if (!conn.isAlive()) {
      conn.destroy();
      return;
    }

    while (this.waiters.length > 0) {
      const waiter = this.waiters.shift()!;
      clearTimeout(waiter.timer);
      if (waiter.deadline <= Date.now()) {
        waiter.reject(
          new Error(`Redis pool acquire timeout (${this.host}:${this.port})`)
        );
        continue;
      }
      waiter.resolve({ conn, reused: true });
      return;
    }

    conn.armIdleTimer(this.idleTimeoutMs, () => {
      this.removeIdle(conn);
      conn.destroy();
    });
    this.idle.push(conn);
  }

  private removeIdle(conn: PooledRedisConnection) {
    const idx = this.idle.indexOf(conn);
    if (idx !== -1) {
      this.idle.splice(idx, 1);
    }
  }

  private async createFreshConnection(timeoutMs: number): Promise<AcquireResult> {
    this.totalCount++;
    let slotReleased = false;
    const releaseSlot = () => {
      if (slotReleased) return;
      slotReleased = true;
      this.totalCount = Math.max(0, this.totalCount - 1);
      this.drainWaiters();
    };

    try {
      const conn = await PooledRedisConnection.connect(
        this.host,
        this.port,
        this.password,
        timeoutMs,
        releaseSlot
      );
      return { conn, reused: false };
    } catch (err) {
      releaseSlot();
      throw err;
    }
  }

  private drainWaiters() {
    while (this.waiters.length > 0 && this.totalCount < this.maxSize) {
      const waiter = this.waiters.shift()!;
      clearTimeout(waiter.timer);
      const remaining = waiter.deadline - Date.now();
      if (remaining <= 0) {
        waiter.reject(
          new Error(`Redis pool acquire timeout (${this.host}:${this.port})`)
        );
        continue;
      }
      this.createFreshConnection(remaining).then(waiter.resolve, waiter.reject);
    }
  }
}

const globalForRedis = globalThis as typeof globalThis & {
  __nt548RedisPools?: Map<string, RedisSocketPool>;
};

function getRedisPool(): RedisSocketPool {
  const { host, port, password, poolSize, idleTimeoutMs } = getRedisConfig();
  const pools = (globalForRedis.__nt548RedisPools ??= new Map());
  const key = `${host}:${port}:${password}:${poolSize}`;

  let pool = pools.get(key);
  if (!pool) {
    pool = new RedisSocketPool(host, port, password, poolSize, idleTimeoutMs);
    pools.set(key, pool);
  }
  return pool;
}

async function executeRedisCommands(
  commands: string[][],
  options: ExecuteOptions = {}
): Promise<RespValue[]> {
  const timeoutMs = options.timeoutMs ?? 1500;
  const retryOnStale = options.retryOnStale ?? false;
  const deadline = Date.now() + timeoutMs;
  const pool = getRedisPool();

  for (let attempt = 0; attempt < 2; attempt++) {
    const acquireRemaining = deadline - Date.now();
    if (acquireRemaining <= 0) {
      throw new Error(`Redis timeout after ${timeoutMs}ms`);
    }

    const { conn, reused } = await pool.acquire(acquireRemaining);
    try {
      const sendRemaining = deadline - Date.now();
      return await conn.send(commands, sendRemaining);
    } catch (err) {
      conn.destroy(err instanceof Error ? err : new Error(String(err)));
      const code = (err as NodeJS.ErrnoException | undefined)?.code;
      const canRetry =
        attempt === 0 &&
        reused &&
        (retryOnStale || code === "EPIPE") &&
        deadline - Date.now() > 100;
      if (canRetry) continue;
      throw err;
    } finally {
      if (conn.isAlive()) {
        pool.release(conn);
      }
    }
  }

  throw new Error("Redis command execution failed after retry");
}

export async function pingRedis(): Promise<RedisHealthResult> {
  const start = Date.now();
  try {
    const [reply] = await executeRedisCommands([["PING"]], {
      retryOnStale: true,
    });
    return {
      ok: reply === "PONG",
      latencyMs: Date.now() - start,
    };
  } catch (err) {
    return {
      ok: false,
      latencyMs: Date.now() - start,
      error: err instanceof Error ? err.message : "Unknown Redis error",
    };
  }
}

export async function incrementVisitCounter(): Promise<VisitCounterResult> {
  const { host, port } = getRedisConfig();
  const start = Date.now();
  try {
    const [count] = await executeRedisCommands([["INCR", "nt548:visits"]], {
      retryOnStale: false,
    });
    return {
      count: typeof count === "number" ? count : Number(count),
      connected: true,
      latencyMs: Date.now() - start,
      host: `${host}:${port}`,
    };
  } catch (err) {
    return {
      count: null,
      connected: false,
      latencyMs: Date.now() - start,
      host: `${host}:${port}`,
      error: err instanceof Error ? err.message : "Unknown Redis error",
    };
  }
}
