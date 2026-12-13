/// SQL fragments that every report query shares.
///
/// The training account exists to be practised on: a cashier rings up imaginary
/// money all day and none of it belongs to the shop. The outbox now refuses to
/// queue that money (see `SyncOutbox._ledgerOwners`), but rows written before
/// the guard existed are still sitting in this till's SQLite and were still
/// pushed by tills running an older build — so each report has to leave them out
/// by hand. Without this a demo shift's fake takings sit on the owner's
/// dashboard next to the real ones.
library;

/// Predicate that hides rows whose operator is the demo account.
///
/// [column] is the qualified column naming the cashier or owner —
/// `sales.cashier_id`, `cm.user_id`, `vr.requested_by`. A `NOT EXISTS` keeps
/// rows whose operator is NULL (older cash movements carry no user): `NULL NOT
/// IN (...)` is never true, so those rows used to vanish from expected cash
/// while the server still counted them (BIZ-02). Pass a qualified column, or
/// one that the `users` table does not also have, so it binds to the outer row.
String notDemoOperator(String column) =>
    'NOT EXISTS (SELECT 1 FROM users demo_u '
    'WHERE demo_u.id = $column AND demo_u.is_demo = 1)';
