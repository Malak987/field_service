import 'package:flutter/foundation.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class SupabaseClientProvider {
  SupabaseClientProvider._();

  /// The client initialized by `Supabase.initialize` in `main()`.
  ///
  /// The placeholder fallback exists only for tests and local tooling that
  /// build the dependency graph without initializing Supabase (the client is
  /// never used there because every remote data source is faked). In a
  /// release build a missing initialization is a programming error, so it
  /// fails loudly instead of silently talking to a dummy backend.
  static SupabaseClient get client {
    try {
      return Supabase.instance.client;
    } catch (error) {
      if (kReleaseMode) {
        throw StateError(
          'Supabase was not initialized before the dependency graph was '
          'resolved. Refusing to fall back to a placeholder backend in a '
          'release build. ($error)',
        );
      }
      return SupabaseClient(
        'https://placeholder.supabase.co',
        'placeholder-key',
      );
    }
  }
}
