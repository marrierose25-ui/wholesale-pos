// The same `may` as pos_core's rights.dart.
import { RIGHT_RULES } from "./rights_table.ts";

export type Right = "yes" | "ask" | "no";
export const RIGHTS_MARKER = "rights:2";
const WAREHOUSE_TICKS = ["warehouse", "warehouse_fill", "bulk_orders_take"];
const RULES = new Map(RIGHT_RULES.map((r) => [r[0], r]));

export type RightsUser = {
  role: string;
  active?: boolean;
  permissions: readonly string[];
};

export function isValidRightEntry(entry: string): boolean {
  if (entry === RIGHTS_MARKER) return true;
  const [key, value, ...rest] = entry.split(":");
  const rule = RULES.get(key);
  if (!rule || rest.length || WAREHOUSE_TICKS.includes(key)) return false;
  return value === "yes" || value === "no" || (value === "ask" && rule[5]);
}

export function may(user: RightsUser, action: string): Right {
  const rule = RULES.get(action);
  if (!rule) throw new Error(`Unknown action: ${action}`);
  const [, page, , today, todayTicks, canAsk] = rule;
  if (user.role === "OWNER") return "yes";
  if (user.active === false) return "no";
  const held = user.permissions;
  if (WAREHOUSE_TICKS.includes(action)) {
    return held.includes(action) ? "yes" : "no";
  }
  if (
    page === "customers" && action !== "customers" &&
    may(user, "customers") !== "yes"
  ) return "no";
  for (const value of ["yes", "ask", "no"] as const) {
    if (!held.includes(`${action}:${value}`)) continue;
    if (value === "ask" && !canAsk) continue;
    const pageOn = page === "customers" || page === "settings" ||
      (page === "warehouse"
        ? WAREHOUSE_TICKS.some((t) => held.includes(t))
        : held.includes(page));
    return pageOn ? value : "no";
  }
  return todayTicks.some((t) => held.includes(t)) ? today : "no";
}

export const mayAddCustomer = (user: RightsUser): boolean =>
  user.permissions.includes("pos") || user.role === "OWNER" ||
  may(user, "customer_save") === "yes";

/** The ticks in `ticks` plus each action's first entry. Throws on a bad one. */
export function normalizeRights(
  raw: readonly string[],
  ticks: ReadonlySet<string>,
): string[] {
  const kept = new Map<string, string>();
  for (const item of raw) {
    if (item.includes(":")) {
      if (!isValidRightEntry(item)) throw new Error(`Unknown right: ${item}.`);
      const key = item.split(":")[0];
      if (!kept.has(key)) kept.set(key, item);
    } else if (ticks.has(item)) {
      kept.set(item, item);
    }
  }
  return [...kept.values()];
}
