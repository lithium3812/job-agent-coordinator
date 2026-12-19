// Fake Supabase client for the Playwright UI tests. Served in place of
// web/supabase.js (see fixtures.mjs), so the app talks to an in-memory
// database and never to a real Supabase project.
//
// It implements only what web/app.js uses: auth (getSession,
// onAuthStateChange, signInWithOtp, signOut), from(table) with select / eq /
// in / or / order / maybeSingle / single / insert / update / delete, and the
// rpcs seeker_busy_blocks and respond_to_hold. Rows come from
// window.__FAKE_SEED__ (set by the test before the page loads).
//
// It does not reproduce RLS. The app filters by seeker and agent itself; the
// database rules are checked by supabase/tests/rls_multi_agent.sql.
//
// Test hooks on window.__fake:
//   db            the tables (arrays of rows)
//   writes        every insert / update / delete / write rpc the app sent
//   delayMs       delay before each response
//   pause()       hold every response from now on (requests still run, so
//                 the db and writes change at once) until resume(); lets a
//                 test look at 送信中… and submit again without racing a timer
//   resume()      release the held responses
//   emitAuth(ev)  fire an auth event for the current session (e.g. SIGNED_IN)
(function () {
  "use strict";

  const seed = window.__FAKE_SEED__ || {};
  const clone = (v) => JSON.parse(JSON.stringify(v));
  const db = {
    seekers: [], agents: [], seeker_agents: [], holds: [], progress_records: [],
    ...clone(seed.tables || {}),
  };
  let session = seed.user ? { user: clone(seed.user), access_token: "fake-token" } : null;
  const listeners = new Set();
  let idCounter = 0;
  let gate = null;
  let release = null;

  const fake = {
    db,
    writes: [],
    delayMs: seed.delayMs || 0,
    pause() {
      if (!gate) gate = new Promise((resolve) => { release = resolve; });
    },
    resume() {
      if (release) release();
      gate = null;
      release = null;
    },
    emitAuth(event, user) {
      const s = user === undefined ? session : user ? { user, access_token: "fake-token" } : null;
      if (user !== undefined) session = s;
      for (const cb of listeners) cb(event, s);
    },
  };
  window.__fake = fake;

  const newId = () => {
    idCounter += 1;
    return `00000000-0000-4000-8000-${String(idCounter).padStart(12, "0")}`;
  };
  const respond = (value) => {
    const copy = clone(value);
    return (gate || Promise.resolve()).then(() =>
      new Promise((resolve) => setTimeout(() => resolve(copy), fake.delayMs)));
  };

  // Today in JST, as the database's current_date would be in the app's checks.
  const todayJst = () => new Intl.DateTimeFormat("en-CA", {
    timeZone: "Asia/Tokyo", year: "numeric", month: "2-digit", day: "2-digit",
  }).format(new Date());

  // A hold that takes its time: confirmed, or held and not yet expired.
  const blocking = (h) =>
    h.status === "confirmed" || (h.status === "held" && new Date(h.expires_at).getTime() > Date.now());
  const toMin = (t) => {
    const [h, m] = String(t).split(":").map(Number);
    return h * 60 + m;
  };
  const overlaps = (a, b) =>
    a.date === b.date && toMin(a.start_time) < toMin(b.end_time) && toMin(b.start_time) < toMin(a.end_time);

  // ---------------------------------------------------------------- filters

  const compare = (a, b) => {
    if (a === b) return 0;
    const ta = Date.parse(a);
    const tb = Date.parse(b);
    // Timestamps compare as instants; dates and plain strings as strings.
    if (/T/.test(String(a)) && /T/.test(String(b)) && !Number.isNaN(ta) && !Number.isNaN(tb)) return ta - tb;
    return String(a) < String(b) ? -1 : 1;
  };
  const OPS = {
    eq: (v, x) => String(v) === String(x),
    gt: (v, x) => v != null && compare(v, x) > 0,
    gte: (v, x) => v != null && compare(v, x) >= 0,
    lt: (v, x) => v != null && compare(v, x) < 0,
    lte: (v, x) => v != null && compare(v, x) <= 0,
  };

  // PostgREST or=(and(col.op.value,...),...) as written by holdsVisibleFilter.
  function parseOr(text) {
    const groups = [];
    let depth = 0;
    let current = "";
    for (const ch of text) {
      if (ch === "(") depth += 1;
      if (ch === ")") depth -= 1;
      if (ch === "," && depth === 0) {
        groups.push(current);
        current = "";
      } else current += ch;
    }
    if (current) groups.push(current);
    return groups.map((g) => {
      const m = /^and\((.*)\)$/.exec(g.trim());
      const parts = m ? m[1].match(/[^,"]+(?:"[^"]*")?/g) : [g.trim()];
      return parts.map((p) => {
        const [col, op, ...rest] = p.split(".");
        const value = rest.join(".").replace(/^"|"$/g, "");
        if (!OPS[op]) throw new Error(`fake supabase: unsupported filter ${p}`);
        return (row) => OPS[op](row[col], value);
      });
    });
  }

  // ------------------------------------------------------------ query builder

  class Query {
    constructor(table) {
      this.table = table;
      this.action = "select";
      this.columns = null;
      this.returning = false;
      this.filters = [];
      this.orders = [];
      this.mode = "many";
      this.payload = null;
    }
    select(columns) {
      if (this.action === "select") this.columns = columns || "*";
      else {
        this.returning = true;
        this.columns = columns || "*";
      }
      return this;
    }
    insert(payload) { this.action = "insert"; this.payload = payload; return this; }
    update(payload) { this.action = "update"; this.payload = payload; return this; }
    delete() { this.action = "delete"; return this; }
    eq(col, value) { this.filters.push((r) => OPS.eq(r[col], value)); return this; }
    in(col, values) { this.filters.push((r) => values.map(String).includes(String(r[col]))); return this; }
    or(text) {
      const groups = parseOr(text);
      this.filters.push((r) => groups.some((conds) => conds.every((c) => c(r))));
      return this;
    }
    order(col, opts = {}) { this.orders.push({ col, asc: opts.ascending !== false }); return this; }
    maybeSingle() { this.mode = "maybe"; return this; }
    single() { this.mode = "single"; return this; }
    then(onFulfilled, onRejected) {
      let result;
      try {
        result = this.run();
      } catch (err) {
        result = { data: null, error: { message: String(err.message || err) } };
      }
      return respond(result).then(onFulfilled, onRejected);
    }

    rows() {
      const table = db[this.table];
      if (!table) throw new Error(`fake supabase: unknown table ${this.table}`);
      return table;
    }
    matching() {
      return this.rows().filter((r) => this.filters.every((f) => f(r)));
    }
    project(rows) {
      const cols = this.columns && this.columns !== "*"
        ? this.columns.split(",").map((c) => c.trim()).filter(Boolean)
        : null;
      return rows.map((r) => (cols ? Object.fromEntries(cols.map((c) => [c, r[c] ?? null])) : { ...r }));
    }
    shape(rows) {
      if (this.mode === "many") return { data: rows, error: null };
      if (rows.length > 1) return { data: null, error: { code: "PGRST116", message: "multiple rows" } };
      if (this.mode === "single" && rows.length === 0) {
        return { data: null, error: { code: "PGRST116", message: "no rows" } };
      }
      return { data: rows[0] ?? null, error: null };
    }
    run() {
      const now = new Date();
      if (this.action === "select") {
        const rows = [...this.matching()];
        for (const { col, asc } of [...this.orders].reverse()) {
          rows.sort((a, b) => (asc ? 1 : -1) * compare(a[col] ?? "", b[col] ?? ""));
        }
        return this.shape(this.project(rows));
      }
      if (this.action === "insert") {
        const list = Array.isArray(this.payload) ? this.payload : [this.payload];
        const created = [];
        for (const item of list) {
          const row = { id: newId(), ...clone(item) };
          if (this.table === "holds") {
            row.status = "held";
            row.expires_at = new Date(now.getTime() + 48 * 60 * 60 * 1000).toISOString();
            row.responded_at = null;
            row.decline_reason = null;
            row.start_time = String(row.start_time).slice(0, 5) + ":00";
            row.end_time = String(row.end_time).slice(0, 5) + ":00";
            // holds_no_overlap: an exclusion constraint in the real schema.
            const clash = db.holds.find((h) => h.seeker_id === row.seeker_id && blocking(h) && overlaps(h, row));
            if (clash) return { data: null, error: { code: "23P01", message: "conflicting key value violates exclusion constraint" } };
          }
          if (this.table === "progress_records") row.updated_at = now.toISOString();
          created.push(row);
        }
        db[this.table].push(...created);
        fake.writes.push({ table: this.table, action: "insert", rows: clone(created) });
        return this.returning ? this.shape(this.project(created)) : { data: null, error: null };
      }
      if (this.action === "update") {
        const rows = this.matching();
        for (const r of rows) {
          Object.assign(r, clone(this.payload));
          if (this.table === "progress_records") r.updated_at = now.toISOString();
        }
        fake.writes.push({ table: this.table, action: "update", rows: clone(rows) });
        return this.returning ? this.shape(this.project(rows)) : { data: null, error: null };
      }
      if (this.action === "delete") {
        const rows = this.matching();
        db[this.table] = this.rows().filter((r) => !rows.includes(r));
        fake.writes.push({ table: this.table, action: "delete", rows: clone(rows) });
        return this.returning ? this.shape(this.project(rows)) : { data: null, error: null };
      }
      throw new Error(`fake supabase: unsupported action ${this.action}`);
    }
  }

  // -------------------------------------------------------------------- rpc

  function rpc(name, args) {
    const now = new Date();
    if (name === "seeker_busy_blocks") {
      // Other agents' held (unexpired) and confirmed (today or later) holds,
      // as date and times only.
      const me = session?.user?.id;
      const today = todayJst();
      const data = db.holds
        .filter((h) => h.seeker_id === args.target_seeker && h.agent_id !== me)
        .filter((h) => (h.status === "held" && blocking(h)) || (h.status === "confirmed" && h.date >= today))
        .map((h) => ({ date: h.date, start_time: h.start_time, end_time: h.end_time }));
      return { data, error: null };
    }
    if (name === "respond_to_hold") {
      const hold = db.holds.find((h) => h.id === args.p_hold_id);
      if (!hold || hold.status !== "held" || !blocking(hold)) {
        return { data: null, error: { code: "P0001", message: "hold cannot be answered" } };
      }
      hold.status = args.p_decision;
      hold.responded_at = now.toISOString();
      hold.decline_reason = args.p_decision === "declined" ? args.p_reason ?? null : null;
      fake.writes.push({ table: "holds", action: "rpc:respond_to_hold", rows: [clone(hold)] });
      return { data: null, error: null };
    }
    return { data: null, error: { message: `fake supabase: unknown rpc ${name}` } };
  }

  // ------------------------------------------------------------------ client

  function createClient() {
    return {
      auth: {
        getSession: () => respond({ data: { session }, error: null }),
        onAuthStateChange(cb) {
          listeners.add(cb);
          return { data: { subscription: { unsubscribe: () => listeners.delete(cb) } } };
        },
        signInWithOtp(params) {
          fake.writes.push({ table: "auth", action: "signInWithOtp", rows: [{ email: params?.email }] });
          return respond({ data: {}, error: null });
        },
        signOut() {
          session = null;
          return respond({ error: null });
        },
      },
      from: (table) => new Query(table),
      rpc: (name, args) => ({
        then(onFulfilled, onRejected) {
          let result;
          try {
            result = rpc(name, args || {});
          } catch (err) {
            result = { data: null, error: { message: String(err.message || err) } };
          }
          return respond(result).then(onFulfilled, onRejected);
        },
      }),
    };
  }

  window.supabase = { createClient };
})();
