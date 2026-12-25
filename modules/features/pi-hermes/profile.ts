import { reviewPreferences } from "./memory.ts";
import { DatabaseSync } from "node:sqlite";
import { homedir } from "node:os";
import { join } from "node:path";
import { randomUUID } from "node:crypto";
import type { HttpRequest, HttpResponse } from "@earendil-works/pi-roam/v1/server";

export const fields = {
  name: "Name", nickname: "Preferred name", location: "Location",
  // Preserve the original Work value in place when the editor gains separate role fields.
  occupation: "Employer", industry: "Industry", jobTitle: "Job title",
  department: "Department or team", responsibilities: "Main responsibilities",
  preferences: "Preferences", learned: "Preferences learned in conversation and confirmed by you",
  address: "Home address", household: "Household details",
};

const headers = { "Cache-Control": "no-store" };
const invalid: HttpResponse = { kind: "error", status: 400 };
const conflict: HttpResponse = { kind: "error", status: 409 };

function open() {
  const db = new DatabaseSync(join(homedir(), "hermes-profiles.sqlite"));
  db.exec(`PRAGMA secure_delete=ON;
    CREATE TABLE IF NOT EXISTS profiles (
      person TEXT PRIMARY KEY, id TEXT UNIQUE NOT NULL, revision TEXT NOT NULL, data TEXT NOT NULL
    ) STRICT`);
  return db;
}

export function profileId(person: string) {
  const db = open();
  try {
    const row = db.prepare("SELECT id FROM profiles WHERE person=?").get(person);
    return row ? String(row.id) : null;
  } finally {
    db.close();
  }
}

export async function profile(request: HttpRequest, person: string): Promise<HttpResponse> {
  if (request.headers.get("content-type") !== "application/json") return invalid;
  const body = await request.json().catch(() => null) as Record<string, unknown> | null;
  if (!body || Object.keys(body).some(k => !["action", "revision", "data"].includes(k))) return invalid;
  if (body.action === "review") {
    const db = open();
    try {
      const row = db.prepare("SELECT revision, json_extract(data,'$.recall') AS enabled FROM profiles WHERE person=?").get(person);
      if (row?.enabled !== "on") return { kind: "error", status: 403 };
      if (row.revision !== body.revision) return conflict;
    } finally {
      db.close();
    }
    try {
      return { kind: "json", headers, value: { hits: await reviewPreferences() } };
    } catch {
      return { kind: "error", status: 503 };
    }
  }
  const db = open();
  try {
    const read = () => {
      const row = db.prepare("SELECT id, revision, data FROM profiles WHERE person=?").get(person);
      return { kind: "json", headers, value: {
        profile_id: row ? String(row.id) : null, revision: row ? String(row.revision) : null, data: row ? JSON.parse(String(row.data)) : {},
      }} as const;
    };
    if (body.action === "read") return read();
    const rev = body.revision;
    if (rev !== null && typeof rev !== "string") return invalid;
    if (body.action === "delete" && rev) {
      if (!db.prepare("DELETE FROM profiles WHERE person=? AND revision=?").run(person, rev).changes) return conflict;
      return read();
    }
    if (body.action !== "save" || !body.data || typeof body.data !== "object" || Array.isArray(body.data)) return invalid;
    const data: Record<string, string> = {};
    for (const [key, value] of Object.entries(body.data)) {
      if (key === "awareness" && value === "off") { data.awareness = "off"; continue; }
      if ((key === "recall" || key === "record") && value === "on") { data[key] = "on"; continue; }
      if (!Object.hasOwn(fields, key) || typeof value !== "string" || value.length > 2000) return invalid;
      if (value.trim()) data[key] = value.trim();
    }
    if (!Object.keys(data).some(k => Object.hasOwn(fields, k))) return invalid;
    // A stale tab must never overwrite a later edit or resurrect a deleted profile.
    const json = JSON.stringify(data);
    const result = rev === null
      ? db.prepare("INSERT INTO profiles VALUES (?, ?, ?, ?) ON CONFLICT(person) DO NOTHING")
          .run(person, randomUUID(), randomUUID(), json)
      : db.prepare("UPDATE profiles SET data=?, revision=? WHERE person=? AND revision=?")
          .run(json, randomUUID(), person, rev);
    return result.changes ? read() : conflict;
  } finally {
    db.close();
  }
}
