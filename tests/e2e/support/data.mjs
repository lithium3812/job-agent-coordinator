// Test data. Placeholders only: no real names, companies, addresses or
// calendar contents (see CLAUDE.md).
//
// All tests run at a fixed time, NOW (a Tuesday, 14:07 JST), so "today",
// "past slot" and "expired hold" mean the same thing on every run.

export const NOW = new Date("2027-01-12T14:07:00+09:00");
export const TODAY = "2027-01-12";
export const TOMORROW = "2027-01-13";
export const DAY_AFTER = "2027-01-14";

export const SEEKER = {
  id: "11111111-1111-4111-8111-111111111111",
  email: "seeker@example.com",
  display_name: "テスト求職者",
  availability_url: "/fixtures/availability.json",
};
export const AGENT_A = {
  id: "22222222-2222-4222-8222-222222222222",
  email: "agent-a@example.com",
  display_name: "エージェントA",
};
export const AGENT_B = {
  id: "33333333-3333-4333-8333-333333333333",
  email: "agent-b@example.com",
  display_name: "エージェントB",
};

// availability.json as the generator writes it (JST, HH:MM).
export const AVAILABILITY = {
  generated_at: "2027-01-12T12:29:00+09:00",
  days: [
    // Today: 10:00–12:00 has passed; 13:00–18:00 is under way (now 14:07).
    { date: TODAY, slots: [{ start: "10:00", end: "12:00" }, { start: "13:00", end: "18:00" }] },
    { date: TOMORROW, slots: [{ start: "10:00", end: "12:00" }, { start: "15:00", end: "19:00" }] },
    { date: DAY_AFTER, slots: [{ start: "13:00", end: "17:00" }] },
  ],
};

const hoursFromNow = (h) => new Date(NOW.getTime() + h * 60 * 60 * 1000).toISOString();

// A hold row as the holds table stores it.
export function hold(overrides) {
  return {
    id: overrides.id,
    seeker_id: SEEKER.id,
    agent_id: AGENT_A.id,
    date: TOMORROW,
    start_time: "10:00:00",
    end_time: "11:00:00",
    company: "会社A",
    memo: null,
    status: "held",
    expires_at: hoursFromNow(40),
    responded_at: null,
    decline_reason: null,
    ...overrides,
  };
}

export function record(overrides) {
  return {
    id: overrides.id,
    seeker_id: SEEKER.id,
    company: "会社C",
    role: "エンジニア",
    stage: "書類選考",
    status: "awaiting_result",
    next_at: null,
    memo: null,
    updated_at: hoursFromNow(-24),
    ...overrides,
  };
}

// Base tables: one seeker connected to two agents, no holds or records.
export function baseTables({ holds = [], records = [] } = {}) {
  return {
    seekers: [{ id: SEEKER.id, display_name: SEEKER.display_name, availability_url: SEEKER.availability_url }],
    agents: [
      { id: AGENT_A.id, display_name: AGENT_A.display_name },
      { id: AGENT_B.id, display_name: AGENT_B.display_name },
    ],
    seeker_agents: [
      { seeker_id: SEEKER.id, agent_id: AGENT_A.id },
      { seeker_id: SEEKER.id, agent_id: AGENT_B.id },
    ],
    holds,
    progress_records: records,
  };
}

export const userOf = (who) => ({ id: who.id, email: who.email });
