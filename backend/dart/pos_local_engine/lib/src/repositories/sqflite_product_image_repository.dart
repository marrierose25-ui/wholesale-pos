import 'feature_gate.dart';
import 'dart:convert';
import 'dart:typed_data';

import 'package:sqflite/sqflite.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/catalog.dart';

import '../sync/sync_outbox.dart';

/// SQLite image repository. Image bytes live in product_images; outbox payloads
/// contain base64 so the images replicate to other tills.
class SqfliteProductImageRepository implements ProductImageRepository {
  final Database _db;
  SqfliteProductImageRepository(this._db);

  static const _maxImages = 5;
  static const _maxBase64Length = 190 * 1024;

  @override
  Future<void> replaceImages({
    required String productId,
    required List<ProductImage> images,
  }) async {
    if (productId.trim().isEmpty || images.length > _maxImages) {
      throw ArgumentError('A product can have no more than five images.');
    }
    await requireAction(_db, SyncOutbox.signedInUserId, 'item_edit');
    final seen = <String>{};
    final prepared = <({ProductImage image, Uint8List bytes})>[];
    for (var i = 0; i < images.length; i++) {
      final image = images[i];
      final data = image.imageData ?? '';
      if (image.productId != productId ||
          image.imageId.trim().isEmpty ||
          !seen.add(image.imageId) ||
          image.sortOrder != i ||
          data.isEmpty ||
          data.length > _maxBase64Length) {
        throw ArgumentError(
          'Product images must have unique ids, contiguous order, and valid bounded image data.',
        );
      }
      final bytes = base64Decode(data);
      if (bytes.isEmpty) throw ArgumentError('Product image data is empty.');
      prepared.add((image: image, bytes: Uint8List.fromList(bytes)));
    }

    final now = DateTime.now().toIso8601String();
    await _db.transaction((txn) async {
      final productRows = await txn.query(
        'products',
        columns: const ['id', 'image_id'],
        where: 'id = ?',
        whereArgs: [productId],
        limit: 1,
      );
      if (productRows.isEmpty) throw StateError('Product not found.');

      final oldRows = await txn.query(
        'product_images',
        where: 'product_id = ?',
        whereArgs: [productId],
      );
      for (final old in oldRows) {
        final oldId = old['image_id'] as String;
        if (seen.contains(oldId)) continue;
        final oldBytes = old['jpeg_bytes'] as List<int>? ?? const [];
        if (oldBytes.isEmpty) continue;
        final oldOrder = (old['sort_order'] as num?)?.toInt() ?? 0;
        final createdAt = old['created_at'] as String? ?? now;
        await txn.update(
          'product_images',
          {'jpeg_bytes': Uint8List(0), 'updated_at': now},
          where: 'product_id = ? AND image_id = ?',
          whereArgs: [productId, oldId],
        );
        await _enqueueImage(
          txn,
          productId: productId,
          imageId: oldId,
          sortOrder: oldOrder,
          imageData: '',
          createdAt: createdAt,
          updatedAt: now,
          deletedAt: now,
        );
      }

      for (final entry in prepared) {
        final image = entry.image;
        final imageId = image.imageId;
        final createdAt = image.createdAt.isEmpty ? now : image.createdAt;
        await txn.insert(
          'product_images',
          {
            'product_id': productId,
            'image_id': imageId,
            'sort_order': image.sortOrder,
            'jpeg_bytes': entry.bytes,
            'created_at': createdAt,
            'updated_at': now,
          },
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
        await _enqueueImage(
          txn,
          productId: productId,
          imageId: imageId,
          sortOrder: image.sortOrder,
          imageData: image.imageData!,
          createdAt: createdAt,
          updatedAt: now,
        );
      }

      final primaryId = prepared.isEmpty ? null : prepared.first.image.imageId;
      if (productRows.first['image_id'] != primaryId) {
        await txn.update(
          'products',
          {'image_id': primaryId, 'updated_at': now},
          where: 'id = ?',
          whereArgs: [productId],
        );
        final refreshed = await txn.query(
          'products',
          where: 'id = ?',
          whereArgs: [productId],
          limit: 1,
        );
        if (refreshed.isNotEmpty) {
          await SyncOutbox.upsertRow(
            txn,
            entityType: SyncEntities.product,
            entityId: productId,
            row: refreshed.first,
          );
        }
      }
    });
  }

  @override
  Future<ProductImage?> getImage(String productId) async {
    final images = await listImages(productId);
    return images.isEmpty ? null : images.first;
  }

  @override
  Future<List<ProductImage>> listImages(String productId) async {
    final rows = await _db.query(
      'product_images',
      columns: const [
        'product_id', 'image_id', 'sort_order', 'jpeg_bytes',
        'created_at', 'updated_at',
      ],
      where: 'product_id = ?',
      whereArgs: [productId],
      orderBy: 'sort_order ASC, created_at ASC, image_id ASC',
    );
    return [
      for (final row in rows)
        if ((row['jpeg_bytes'] as List<int>? ?? const <int>[]).isNotEmpty)
          ProductImage(
            productId: productId,
            imageId: row['image_id'] as String,
            sortOrder: (row['sort_order'] as num).toInt(),
            createdAt: row['created_at'] as String,
            updatedAt: row['updated_at'] as String?,
            imageData: base64Encode(row['jpeg_bytes'] as List<int>),
          ),
    ];
  }

  @override
  Future<void> deleteImage({
    required String productId,
    required String imageId,
  }) async {
    final remaining = (await listImages(productId))
        .where((image) => image.imageId != imageId)
        .toList();
    await replaceImages(
      productId: productId,
      images: [
        for (var i = 0; i < remaining.length; i++)
          ProductImage(
            productId: productId,
            imageId: remaining[i].imageId,
            sortOrder: i,
            createdAt: remaining[i].createdAt,
            updatedAt: remaining[i].updatedAt,
            imageData: remaining[i].imageData,
          ),
      ],
    );
  }

  @override
  Future<void> reorderImages({
    required String productId,
    required int fromSortOrder,
    required int toSortOrder,
  }) async {
    final images = await listImages(productId);
    if (fromSortOrder < 0 || fromSortOrder >= images.length ||
        toSortOrder < 0 || toSortOrder >= images.length) return;
    final moved = images.removeAt(fromSortOrder);
    images.insert(toSortOrder, moved);
    await replaceImages(
      productId: productId,
      images: [
        for (var i = 0; i < images.length; i++)
          ProductImage(
            productId: productId,
            imageId: images[i].imageId,
            sortOrder: i,
            createdAt: images[i].createdAt,
            updatedAt: images[i].updatedAt,
            imageData: images[i].imageData,
          ),
      ],
    );
  }

  Future<void> _enqueueImage(
    DatabaseExecutor txn, {
    required String productId,
    required String imageId,
    required int sortOrder,
    required String imageData,
    required String createdAt,
    required String updatedAt,
    String? deletedAt,
  }) async {
    await SyncOutbox.upsert(
      txn,
      entityType: SyncEntities.productImage,
      entityId: '$productId:$imageId',
      payload: {
        SyncEntities.payloadKeys[SyncEntities.productImage]!: {
          'product_id': productId,
          'image_id': imageId,
          'sort_order': sortOrder,
          'image_data': imageData,
          'created_at': createdAt,
          'updated_at': updatedAt,
          'deleted_at': deletedAt,
        },
      },
    );
  }
}
