import { assertEquals } from "jsr:@std/assert@1";
import { rightsChanges } from "../shared/rights.ts";

const staff = (permissions: string[]) => ({ role: "CASHIER", permissions });

Deno.test("the audit line says only what changed", () => {
  const before = staff(["pos", "history", "sale_return:ask"]);
  assertEquals(rightsChanges(before, staff([...before.permissions])), []);
  assertEquals(
    rightsChanges(before, staff(["pos", "history", "sale_return:yes"])),
    ["Return items Ask to Yes"],
  );
  assertEquals(
    rightsChanges(before, staff([...before.permissions, "customers:no"])),
    ["Customers page on to off"],
  );
});
