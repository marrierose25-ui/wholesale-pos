export interface Ctx {
  customerId: string;
  userId: string;
  role: string;
  permissions?: string[];
  canSeePicklistMoney: boolean;
  canSeePurchasePrice: boolean;
  // cost_profit tick (or OWNER): gates avg_cost_mm / unit_cost_mm /
  // profit / inventory-value fields in every read response.
  canSeeCosts: boolean;
  /** Set when this carries out a request, so that it happens once. */
  operationId?: string;
  deviceId: string | null;
}

export type AnyDb = any; // Supabase client — kept loose for Deno compatibility

export type ApiResponse<T = unknown> = Promise<Response>;
