import 'package:flutter_test/flutter_test.dart';
import 'package:wholesale_pos_app/core/feedback/friendly_error.dart';

class _FakeSqfliteException implements Exception {
  @override
  String toString() =>
      'DatabaseException(no such table: sales) sqlite error code 1';
}

class _FakeSocketException implements Exception {
  @override
  String toString() => 'SocketException: Failed host lookup: example.test';
}

class _FakePostgrestException implements Exception {
  @override
  String toString() =>
      'PostgrestException(message: permission denied, code: 42501)';
}

class _FakeTechnicalException implements Exception {
  @override
  String toString() =>
      'SqfliteException(SELECT * FROM sales; SQL error; Instance of _TypeError)';
}

void main() {
  test('strips the Exception prefix and maps known messages', () {
    const cases = <String, String>{
      'Only an active owner can do this.': 'Only the owner can do this.',
      'A purchase needs at least one line.':
          'Add at least one item to the purchase.',
      'This customer still owes money. Settle the balance first.':
          'This customer still owes money. Settle the balance first.',
      'Insufficient stock for this operation.':
          'There is not enough stock for this operation.',
      'Sale requires an open register shift.':
          'Open the register before making a sale.',
    };
    cases.forEach((raw, plain) {
      final result = friendlyError(Exception(raw));
      expect(result, plain);
      expect(result, isNot(contains('Exception')));
    });
  });

  test('cancellation message becomes the plain waiting message', () {
    final result = friendlyError(
      Exception('Cancellation exceeds the waiting quantity.'),
    );
    expect(result, 'That is more than what is still waiting.');
  });

  test('never shows technical text for unknown errors', () {
    final result = friendlyError(Exception('Error: X'));
    expect(result, isNot(contains('Exception')));
    expect(result, 'Something went wrong. Nothing was saved.');
  });

  test('plain sentences pass through with the reason intact', () {
    expect(
      friendlyError(Exception('Enter a valid amount.')),
      'Enter a valid amount.',
    );
    expect(
      friendlyError(Exception('Not enough stock in megazen.')),
      'Not enough stock in megazen.',
    );
  });

  test('SQL text with a type marker still gets the generic fallback', () {
    expect(
      friendlyError(_FakeTechnicalException()),
      'Something went wrong. Nothing was saved.',
    );
  });

  test('database, socket, type and server errors use plain fallbacks', () {
    expect(
      friendlyError(_FakeSqfliteException()),
      'Something went wrong. Nothing was saved.',
    );
    expect(
      friendlyError(_FakeSocketException()),
      'Could not connect. Check the connection and try again.',
    );
    expect(
      friendlyError(_FakePostgrestException()),
      'Could not save. Check the connection and try again.',
    );

    Object? typeError;
    try {
      final dynamic value = null;
      value.toString().length;
      // ignore: dead_code
      value.noSuchMethod();
    } catch (error) {
      typeError = error;
    }
    expect(typeError, isNotNull);
    final typeResult = friendlyError(typeError!);
    expect(typeResult, isNot(contains('Exception')));
    expect(typeResult, 'Something went wrong. Nothing was saved.');

    final formatResult = friendlyError(const FormatException('bad input'));
    expect(formatResult, 'Something went wrong. Nothing was saved.');
  });

  test('parameterised repository messages map to plain sentences', () {
    expect(
      friendlyError(Exception('Product not found or inactive: prod-9')),
      'One of the products is no longer available.',
    );
    expect(
      friendlyError(
        Exception(
          'Password must be at least 6 characters for a cashier account.',
        ),
      ),
      'Password must be at least 6 characters.',
    );
    expect(
      friendlyError(
        Exception('Too many failed attempts. Try again in 30 seconds.'),
      ),
      'Too many attempts. Try again in 30 seconds.',
    );
    expect(
      friendlyError(
        Exception(
          'Stock changed after the count for: sugar. Recount before confirming.',
        ),
      ),
      'Stock changed since the count. Recount before confirming.',
    );
  });
}
