// Editor-only shims for the Supabase Edge Functions.
//
// The functions run on Deno and import from esm.sh by URL. A Deno CLI resolves
// both natively; the IDE's TypeScript server does not, and reports
// "Cannot find name 'Deno'" / "Cannot find module 'https://esm.sh/...'".
// Declaring the small surface actually used keeps the editor honest without
// pulling a toolchain in, and changes nothing at deploy time — Deno ignores
// these declarations in favour of its own lib.deno.d.ts.

declare namespace Deno {
  function serve(
    handler: (request: Request) => Response | Promise<Response>,
  ): void;
  function test(name: string, fn: () => void | Promise<void>): void;
  function readTextFile(path: string | URL): Promise<string>;
  const env: {
    get(key: string): string | undefined;
    set(key: string, value: string): void;
    has(key: string): boolean;
    delete(key: string): boolean;
  };
}

declare module "jsr:@std/assert@1" {
  export const assert: (
    condition: unknown,
    message?: string,
  ) => asserts condition;
  export const assertEquals: (actual: unknown, expected: unknown) => void;
  export const assertExists: (value: unknown) => void;
  export const assertStringIncludes: (actual: string, expected: string) => void;
  export const assertRejects: (
    fn: () => Promise<unknown>,
    ...args: unknown[]
  ) => Promise<void>;
}

declare module "https://deno.land/std@0.224.0/assert/mod.ts" {
  export const assert: (
    condition: unknown,
    message?: string,
  ) => asserts condition;
  export const assertEquals: (actual: unknown, expected: unknown) => void;
  export const assertExists: (value: unknown) => void;
  export const assertStringIncludes: (actual: string, expected: string) => void;
  export const assertRejects: (
    fn: () => Promise<unknown>,
    ...args: unknown[]
  ) => Promise<void>;
}

declare module "https://esm.sh/@supabase/supabase-js@2.39.0" {
  export function createClient(
    url: string,
    key: string,
    options?: Record<string, unknown>,
  ): any;
}

declare module "https://esm.sh/@noble/curves@1.4.0/ed25519" {
  export const ed25519: any;
}
