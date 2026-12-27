# Errors

Read `ok` first. `error` is a sentence for people; the app shows it through
`friendlyError`.

```json
{ "ok": false, "error": "Human-readable message.", "code": "ONLY_SOMETIMES" }
```

## Codes

| Code | From | Meaning |
| --- | --- | --- |
| `REFUND_REQUIRED` | `pos-api` | The customer repaid part of the loan of the sale that is voided: ask how the money goes back and send again with `refund`. |
| `DEVICE_REVOKED` | `licensing` | The owner deactivated this device. |

## Status

| Status | Meaning | What to do |
| --- | --- | --- |
| 400 | Something in the request is wrong | Show it. Do not repeat. |
| 401 | No session, or it ended | Sign in again. |
| 403 | Not allowed | Show it. Do not repeat. |
| 404 | Not there | Show it. |
| 405 | Not a `POST` | |
| 409 | It clashes with what is saved, or a sale was kept without its stock | See below. |
| 429 | Too many tries | Wait `retry_after_seconds`. |
| 500 | `"Internal error."`; the details are only in the server log | Try again. The same `request_key` never counts twice. |

## A sale kept without its stock

A sale made offline is never refused because the goods are gone. `insert_sale`
then answers 409 with the sale saved:

```json
{
  "ok": false,
  "error": "The sale was preserved, but its inventory deduction is conflicted.",
  "id": "sale-uuid",
  "inventory_status": "CONFLICT",
  "conflict_ids": ["stock:sale-item-uuid:deduct"]
}
```

`inventory_status` is `MANUAL`, `APPLIED`, `CONFLICT` or `UNRECONCILED`; the last
two wait for the owner under **Inventory conflicts**. Do not send the sale again.

A new sale with too little stock is refused as a whole
(`INVENTORY_INSUFFICIENT_STOCK`, `INVENTORY_STORE_REQUIRED`,
`INVENTORY_PRODUCT_INACTIVE` in the message).
