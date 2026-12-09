import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../app_state.dart';

/// Last session: queue layout and the current video's resume point. The point
/// is cleared when the user switches videos and restored paused on launch.
class SessionStore {
  const SessionStore();
  static const _kQueue = 'yureru.session.queue.v1';
  static const _kPositions = 'yureru.session.positions.v1';
  static Future<void> _queueWrites = Future<void>.value();

  Future<void> saveQueue(QueueState s) {
    final encoded = jsonEncode(s.toJson());
    final write = _queueWrites.then((_) async {
      final p = await SharedPreferences.getInstance();
      await p.setString(_kQueue, encoded);
    });
    final safeWrite = write.catchError((Object _) {});
    _queueWrites = safeWrite;
    return safeWrite;
  }

  Future<QueueState?> loadQueue() async {
    try {
      final p = await SharedPreferences.getInstance();
      final raw = p.getString(_kQueue);
      if (raw == null) return null;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final s = QueueState.fromJson(Map<String, dynamic>.from(decoded));
      return s.queue.isEmpty ? null : s;
    } catch (_) {
      return null;
    }
  }

  Future<Map<String, int>> loadPositions() async {
    try {
      final p = await SharedPreferences.getInstance();
      final raw = p.getString(_kPositions);
      if (raw == null) return {};
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return {};
      final out = <String, int>{};
      decoded.forEach((k, v) {
        if (k is String && v is num && v > 0) out[k] = v.toInt();
      });
      return out;
    } catch (_) {
      return {};
    }
  }

  /// Remember [ms] for [id]; most-recently-touched ids are kept.
  Future<void> savePosition(String id, int ms) async {
    if (ms < 0) return;
    try {
      final p = await SharedPreferences.getInstance();
      // Keep only the active video's position. This is a resume point, not a
      // per-video watch history.
      await p.setString(_kPositions, jsonEncode({id: ms}));
    } catch (_) {}
  }

  Future<void> markActiveMedia(String id) async {
    try {
      final p = await SharedPreferences.getInstance();
      await p.setString(_kPositions, jsonEncode({id: 0}));
    } catch (_) {}
  }

  Future<void> clearAllPositions() async {
    try {
      final p = await SharedPreferences.getInstance();
      await p.remove(_kPositions);
    } catch (_) {}
  }

  Future<void> clearPosition(String id) async {
    try {
      final all = await loadPositions();
      if (all.remove(id) == null) return;
      final p = await SharedPreferences.getInstance();
      await p.setString(_kPositions, jsonEncode(all));
    } catch (_) {}
  }
}

final sessionStoreProvider = Provider<SessionStore>((_) => SessionStore());
