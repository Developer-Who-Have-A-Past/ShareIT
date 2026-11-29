import 'package:flutter/material.dart';

import '../app_state.dart';
import '../services/discovery.dart';

class AuthChoice {
  final bool ok;
  final String? pin;
  const AuthChoice(this.ok, this.pin);
}

/// Already-paired devices need nothing. A new device asks for the one-time
/// pairing PIN shown on the other device.
Future<AuthChoice> authFor(
    BuildContext context, AppState state, Peer peer) async {
  if (state.paired.containsKey(peer.id)) return const AuthChoice(true, null);
  final c = TextEditingController();
  final pin = await showDialog<String>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text('Pair with ${peer.name}'),
      content: TextField(
        controller: c,
        autofocus: true,
        keyboardType: TextInputType.number,
        maxLength: 6,
        decoration: InputDecoration(
          hintText: '6-digit PIN',
          helperText:
              'Shown on ${peer.name}. You only do this once per device.',
          helperMaxLines: 2,
        ),
        onSubmitted: (v) => Navigator.pop(ctx, v.trim()),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
        FilledButton(
            onPressed: () => Navigator.pop(ctx, c.text.trim()),
            child: const Text('Pair')),
      ],
    ),
  );
  if (pin == null || pin.length != 6) return const AuthChoice(false, null);
  return AuthChoice(true, pin);
}

Future<Peer?> choosePeer(
    BuildContext context, List<Peer> peers, String title) async {
  if (peers.isEmpty) return null;
  if (peers.length == 1) return peers.first;
  return showDialog<Peer>(
    context: context,
    builder: (ctx) => SimpleDialog(
      title: Text(title),
      children: [
        for (final peer in peers)
          SimpleDialogOption(
            onPressed: () => Navigator.pop(ctx, peer),
            child: Text(peer.name),
          ),
      ],
    ),
  );
}
