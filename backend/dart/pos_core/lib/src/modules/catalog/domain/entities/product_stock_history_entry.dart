/// A read-model entry for the Item Detail Sold Items history.
///
/// Derived from ALL relevant stock movements (sales, supplier purchases,
/// direct purchases) ordered by occurred_at/cloud_seq.
///
/// Fields:
///   partner       — vendor / customer name or 'Direct purchase'
///   documentRef   — stable reference: PO-xxx, DP-yyy, or receipt_number
///   type          — sales / purchase / direct_purchase
///   date          — ISO date of the movement
///   before        — on-hand BEFORE this movement (running SUM)
///   qty           — signed delta: positive = stock added, negative = stock removed
///   after         — on-hand after this movement (running SUM)
///   unitPrice     — unit price snapshot at time of movement; — where unavailable
///   total         — qty * unitPrice; — where unitPrice is "—"
