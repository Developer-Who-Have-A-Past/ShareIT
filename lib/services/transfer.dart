import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive_io.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../app_state.dart';
import 'crypto.dart';
import 'discovery.dart';
import 'framing.dart';

class PinRejected implements Exception {
  @override
  String toString() => 'Wrong PIN or pairing lost';
}

class _Declined implements Exception {
  const _Declined();
  @override
  String toString() => 'Declined by receiver';
}

class _Out {
  final String origPath;
  final String name;
  String path;
  int size = 0;
  String fid = '';
  final bool temp;
  final TransferItem item;
  _Out(this.origPath, this.name, this.path, this.item, {required this.temp});
}

/// TCP server (receiving) and client (sending).
///
/// Wire protocol v2:
///   client -> server : "SL2" + client X25519 public key (32 bytes)
///   server -> client : server X25519 public key (32 bytes)
///   both derive a fresh AES-256-GCM session key (HKDF over the DH secret).
///   Then encrypted frames:
///     {"t":"auth","id","name","mode":"paired"|"pin","proof"}
///         -> {"ok":true,"id","proof"[, "secret"]}   (mutual proof, bound to
///            this connection's transcript; "secret" only when pairing by PIN)
///     {"t":"text","text":...}                        -> {"ok":true}
///     {"t":"offer","names":[...],"size":N}           -> {"ok":true|false}
///     {"t":"file","name","size","fid"}               -> {"offset":N}
///         then data frames from byte N                -> {"ok":true}
///     {"t":"bye"}
class TransferService {
  static const int preferredPort = 45455;
  static const int _chunk = 64 * 1024;
  static const String _partialDirName = '.sharelan_partial';

  final AppState app;
  ServerSocket? _server;
  final Map<String, List<DateTime>> _fails = {};
  final Map<String, DateTime> _recentAccept = {};
  int _pinFailures = 0;

  TransferService(this.app);

  Future<int> start() async {
    try {
      _server = await ServerSocket.bind(InternetAddress.anyIPv4, preferredPort);
    } catch (_) {
      _server = await ServerSocket.bind(InternetAddress.anyIPv4, 0);
    }
    _server!.listen(_handle);
    _cleanOldPartials();
    return _server!.port;
  }

  void stop() => _server?.close();

  void _cleanOldPartials() {
    try {
      final d = Directory(p.join(app.saveDir.path, _partialDirName));
      if (!d.existsSync()) return;
      for (final f in d.listSync()) {
        if (f is File &&
            DateTime.now().difference(f.statSync().modified).inDays >= 7) {
          f.deleteSync();
        }
      }
    } catch (_) {}
  }

  // ───────────────────────── receiving ─────────────────────────

  bool _blocked(String ip) {
    final list = _fails[ip];
    if (list == null) return false;
    final cutoff = DateTime.now().subtract(const Duration(minutes: 1));
    list.removeWhere((t) => t.isBefore(cutoff));
    return list.length >= 5;
  }

  void _recordFail(String ip) => (_fails[ip] ??= []).add(DateTime.now());

  Future<void> _handle(Socket s) async {
    final ip = s.remoteAddress.address;
    if (_blocked(ip)) {
      s.destroy();
      return;
    }
    s.setOption(SocketOption.tcpNoDelay, true);
    final reader = ByteReader(s);
    var working = false;
    try {
      // 1. key agreement
      final hello = await reader.read(35).timeout(const Duration(seconds: 10));
      if (hello[0] != kMagic[0] || hello[1] != kMagic[1] || hello[2] != kMagic[2]) {
        _recordFail(ip);
        return;
      }
      final hs = await Handshake.create();
      s.add(hs.publicKey);
      final res = await hs.finish(hello.sublist(3), isClient: false);
      final ch = SecureChannel(s, reader, res.crypto, isClient: false);

      // 2. authentication (paired secret, or one-time PIN for first pairing)
      final a = await ch.receiveJson().timeout(const Duration(seconds: 10));
      if (a == null || a['t'] != 'auth') {
        _recordFail(ip);
        return;
      }
      final fromId = a['id'] as String;
      final from = (a['name'] as String?) ?? ip;
      final mode = a['mode'] as String?;
      final proof = fromHex((a['proof'] as String?) ?? '');

      final List<int> authKey;
      if (mode == 'paired') {
        final sec = app.paired[fromId];
        if (sec == null) {
          await ch.sendJson({'ok': false, 'reason': 'unpaired'});
          return;
        }
        authKey = base64Decode(sec);
      } else if (mode == 'pin') {
        authKey = await pinKeyBytes(app.pin, res.transcript);
      } else {
        return;
      }
      final expected = await hmacSha256(authKey, proofLabel('client', res.transcript));
      if (!constantTimeEquals(expected, proof)) {
        _recordFail(ip);
        if (mode == 'pin') {
          _pinFailures++;
          if (_pinFailures >= 5) {
            _pinFailures = 0;
            app.regeneratePin(); // too many wrong guesses: invalidate the PIN
          }
        }
        await ch.sendJson({'ok': false});
        return;
      }
      final reply = <String, dynamic>{
        'ok': true,
        'id': app.id,
        'proof': toHex(await hmacSha256(authKey, proofLabel('server', res.transcript))),
      };
      if (mode == 'pin') {
        final secret = randomBytes(32);
        reply['secret'] = base64Encode(secret);
        app.setPaired(fromId, secret);
        app.regeneratePin(); // PIN is single-use
        _pinFailures = 0;
      }
      await ch.sendJson(reply);

      app.beginWork();
      working = true;
      var accepted = app.trusted.contains(fromId);

      // 3. requests
      while (true) {
        final m = await ch.receiveJson();
        if (m == null) return;
        switch (m['t']) {
          case 'text':
            final text = m['text'] as String;
            app.addInbox(InboxItem(from: from, text: text));
            if (app.autoCopyText) {
              await Clipboard.setData(ClipboardData(text: text));
            }
            await ch.sendJson({'ok': true});
          case 'offer':
            if (!accepted) {
              final last = _recentAccept[fromId];
              if (last != null &&
                  DateTime.now().difference(last) < const Duration(minutes: 10)) {
                accepted = true; // same sender accepted moments ago (reconnect)
              }
            }
            if (!accepted) {
              final names = (m['names'] as List).cast<String>();
              final total = m['size'] as int;
              var d = const IncomingDecision(accept: false);
              final cb = app.confirmIncoming;
              if (cb != null) {
                try {
                  d = await cb(from, names, total)
                      .timeout(const Duration(seconds: 60));
                } catch (_) {}
              }
              if (d.accept && d.trust) app.trust(fromId);
              if (d.accept) _recentAccept[fromId] = DateTime.now();
              accepted = d.accept;
            }
            await ch.sendJson({'ok': accepted});
          case 'file':
            if (!accepted) return; // must be offered and accepted first
            await _receiveFile(ch, m, from, fromId);
            await ch.sendJson({'ok': true});
          default:
            return; // "bye" or unknown
        }
      }
    } catch (_) {
      // connection dropped or timed out
    } finally {
      if (working) app.endWork();
      s.destroy();
    }
  }

  File _uniqueFile(String rawName) {
    var base = p.basename(rawName.replaceAll('\\', '/'));
    if (base.isEmpty || base == '.' || base == '..') base = 'file';
    var f = File(p.join(app.saveDir.path, base));
    var n = 1;
    final stem = p.basenameWithoutExtension(base);
    final ext = p.extension(base);
    while (f.existsSync()) {
      f = File(p.join(app.saveDir.path, '$stem ($n)$ext'));
      n++;
    }
    return f;
  }

  Future<void> _receiveFile(SecureChannel ch, Map<String, dynamic> m,
      String from, String fromId) async {
    final size = m['size'] as int;
    final rawName = m['name'] as String;
    final fid = (m['fid'] as String?) ?? toHex(randomBytes(8));
    final key = '${fromId}_$fid'.replaceAll(RegExp(r'[^A-Za-z0-9_\-]'), '');

    // Partial data from an earlier interrupted attempt lets us resume.
    final partialDir = Directory(p.join(app.saveDir.path, _partialDirName));
    await partialDir.create(recursive: true);
    final partial = File(p.join(partialDir.path, '$key.part'));
    var offset = partial.existsSync() ? partial.lengthSync() : 0;
    if (offset > size) {
      partial.deleteSync();
      offset = 0;
    }

    final shown = p.basename(rawName.replaceAll('\\', '/'));
    final item = app.addTransfer('$shown  ←  $from', incoming: true)
      ..base = offset;
    if (offset > 0) item.status = 'Resuming from ${fmtBytes(offset)}…';
    await ch.sendJson({'offset': offset});

    final sink = partial.openWrite(mode: FileMode.append);
    var got = offset;
    try {
      while (got < size) {
        if (item.cancelRequested) throw 'Cancelled';
        final chunk = await ch.receive();
        if (chunk == null) throw const FormatException('Corrupt data');
        got += chunk.length;
        if (got > size) throw const FormatException('Too much data');
        sink.add(chunk);
        item.update(got, size);
        app.touch();
      }
      await sink.flush();
      await sink.close();
      final dest = _uniqueFile(rawName);
      partial.renameSync(dest.path);
      item
        ..progress = 1
        ..done = true
        ..status = 'Saved (${fmtBytes(size)}) to ${app.saveDir.path}';
      app.addInbox(InboxItem(from: from, path: dest.path));
      app.touch(force: true);
    } catch (e) {
      try {
        await sink.close();
      } catch (_) {}
      item.failed = true;
      if (item.cancelRequested) {
        item.status = 'Cancelled';
        if (partial.existsSync()) partial.deleteSync();
      } else {
        item.status =
            'Interrupted (${fmtBytes(got)} kept). It resumes when the sender retries.';
      }
      app.touch(force: true);
      rethrow;
    }
  }

  // ───────────────────────── sending ─────────────────────────

  Future<SecureChannel> _open(Peer peer, String? pin) async {
    final s = await Socket.connect(peer.ip, peer.port,
        timeout: const Duration(seconds: 6));
    s.setOption(SocketOption.tcpNoDelay, true);
    final reader = ByteReader(s);
    try {
      final hs = await Handshake.create();
      s.add([...kMagic, ...hs.publicKey]);
      final serverPub = await reader.read(32).timeout(const Duration(seconds: 10));
      final res = await hs.finish(serverPub, isClient: true);
      final ch = SecureChannel(s, reader, res.crypto, isClient: true);

      final stored = app.paired[peer.id];
      final paired = stored != null;
      if (!paired && pin == null) throw PinRejected();
      final List<int> authKey = stored != null
          ? base64Decode(stored)
          : await pinKeyBytes(pin!, res.transcript);

      await ch.sendJson({
        't': 'auth',
        'id': app.id,
        'name': app.name,
        'mode': paired ? 'paired' : 'pin',
        'proof': toHex(await hmacSha256(authKey, proofLabel('client', res.transcript))),
      });
      // Network errors/timeouts propagate (and are retried); only an explicit
      // refusal from the other device counts as a PIN/pairing problem.
      final r = await ch.receiveJson().timeout(const Duration(seconds: 15));
      if (r == null) throw PinRejected();
      if (r['ok'] != true) {
        if (paired) app.forgetPaired(peer.id); // secret no longer valid
        throw PinRejected();
      }
      final expected =
          await hmacSha256(authKey, proofLabel('server', res.transcript));
      if (!constantTimeEquals(expected, fromHex((r['proof'] as String?) ?? ''))) {
        throw PinRejected(); // the other side did not prove it knows the secret
      }
      if (!paired) {
        final secret = base64Decode(r['secret'] as String);
        app.setPaired(peer.id, secret);
        final realId = r['id'] as String?;
        if (realId != null) app.setPaired(realId, secret);
      }
      return ch;
    } catch (_) {
      s.destroy();
      rethrow;
    }
  }

  bool _retryable(Object e) =>
      e is SocketException || e is TimeoutException || e is FormatException;

  void _fail(TransferItem item, Peer peer, Object e,
      {Future<void> Function()? retry}) {
    item.failed = true;
    if (item.cancelRequested) {
      item.status = 'Cancelled';
    } else if (e is PinRejected) {
      item.status = 'Wrong PIN or pairing lost. Send again and enter the PIN '
          'shown on ${peer.name}.';
    } else if (e is _Declined) {
      item.status = 'Declined by receiver';
    } else {
      item.status = 'Failed: $e';
      item.retry = retry;
    }
    app.touch(force: true);
  }

  Future<void> sendText(Peer peer, String? pin, String text) async {
    final item = app.addTransfer('Text  →  ${peer.name}', incoming: false);
    app.beginWork();
    SecureChannel? ch;
    try {
      ch = await _open(peer, pin);
      await ch.sendJson({'t': 'text', 'text': text});
      final r = await ch.receiveJson();
      await ch.sendJson({'t': 'bye'});
      if (r?['ok'] != true) throw 'Receiver did not confirm';
      item
        ..progress = 1
        ..done = true
        ..status = 'Sent';
      app.touch(force: true);
    } catch (e) {
      _fail(item, peer, e, retry: () => sendText(peer, pin, text));
    } finally {
      ch?.socket.destroy();
      app.endWork();
    }
  }

  /// Sends files and/or folders (folders are zipped first). If the connection
  /// drops, it reconnects and resumes from where the receiver stopped.
  Future<void> sendPaths(Peer peer, String? pin, List<String> paths) async {
    app.beginWork();
    final outs = <_Out>[];
    for (final path in paths) {
      final isDir = FileSystemEntity.isDirectorySync(path);
      final base = p.basename(path);
      final name = isDir ? '$base.zip' : base;
      final item = app.addTransfer('$name  →  ${peer.name}', incoming: false)
        ..status = 'Preparing…';
      outs.add(_Out(path, name, path, item, temp: isDir));
    }

    try {
      // 1. zip folders, measure sizes, compute resume ids
      for (final o in outs) {
        if (o.temp) {
          o.item.status = 'Zipping folder…';
          app.touch(force: true);
          final tmp = await getTemporaryDirectory();
          final zipPath = p.join(tmp.path, o.name);
          final src = o.origPath;
          await Isolate.run(() {
            ZipFileEncoder().zipDirectory(Directory(src), filename: zipPath);
          });
          o.path = zipPath;
        }
        final f = File(o.path);
        o.size = await f.length();
        o.fid = await shortHash(
            '${o.name}|${o.size}|${f.lastModifiedSync().millisecondsSinceEpoch}');
        o.item.status = 'Waiting for receiver…';
      }
      app.touch(force: true);

      // 2. connect, offer, send; reconnect and resume on network errors
      var netRetries = 0;
      while (true) {
        final todo =
            outs.where((o) => !o.item.done && !o.item.failed).toList();
        if (todo.isEmpty) break;
        SecureChannel? ch;
        try {
          ch = await _open(peer, pin);
          await ch.sendJson({
            't': 'offer',
            'names': todo.map((o) => o.name).toList(),
            'size': todo.fold<int>(0, (a, o) => a + o.size),
          });
          final r = await ch.receiveJson().timeout(const Duration(seconds: 75));
          if (r?['ok'] != true) throw const _Declined();
          for (final o in todo) {
            if (o.item.cancelRequested) {
              _fail(o.item, peer, 'Cancelled');
              continue;
            }
            await _sendOne(ch, o);
          }
          await ch.sendJson({'t': 'bye'});
          break;
        } catch (e) {
          // items the user cancelled are finished; carry on with the rest
          for (final o in todo) {
            if (o.item.cancelRequested && !o.item.failed) {
              _fail(o.item, peer, 'Cancelled');
            }
          }
          final remaining =
              outs.where((o) => !o.item.done && !o.item.failed).toList();
          if (remaining.isEmpty) break;
          if (e == 'Cancelled') continue;
          if (_retryable(e) && netRetries < 3) {
            netRetries++;
            for (final o in remaining) {
              o.item.status = 'Connection lost. Reconnecting ($netRetries/3)…';
            }
            app.touch(force: true);
            await Future.delayed(const Duration(seconds: 3));
            continue;
          }
          rethrow;
        } finally {
          ch?.socket.destroy();
        }
      }
    } catch (e) {
      for (final o in outs) {
        if (!o.item.done && !o.item.failed) {
          _fail(o.item, peer, e,
              retry: () => sendPaths(peer, pin, [o.origPath]));
        }
      }
    } finally {
      for (final o in outs) {
        if (o.temp) {
          try {
            File(o.path).deleteSync();
          } catch (_) {}
        }
      }
      app.endWork();
    }
  }

  Future<void> _sendOne(SecureChannel ch, _Out o) async {
    final item = o.item;
    if (item.cancelRequested) throw 'Cancelled';
    await ch.sendJson(
        {'t': 'file', 'name': o.name, 'size': o.size, 'fid': o.fid});
    final hdr = await ch.receiveJson();
    var offset = (hdr?['offset'] as int?) ?? 0;
    if (offset < 0 || offset > o.size) offset = 0;
    item.base = offset;
    var sent = offset;
    if (offset > 0) {
      item.status = 'Resuming from ${fmtBytes(offset)}…';
      app.touch(force: true);
    }
    await for (final data in File(o.path).openRead(offset)) {
      for (var i = 0; i < data.length; i += _chunk) {
        if (item.cancelRequested) throw 'Cancelled';
        final end = (i + _chunk < data.length) ? i + _chunk : data.length;
        await ch.send(data.sublist(i, end));
      }
      sent += data.length;
      item.update(sent, o.size);
      app.touch();
    }
    final r = await ch.receiveJson();
    if (r?['ok'] != true) throw 'Receiver did not confirm';
    item
      ..progress = 1
      ..done = true
      ..status = 'Sent (${fmtBytes(o.size)})';
    app.touch(force: true);
  }
}
