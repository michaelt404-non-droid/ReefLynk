import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:supabase_flutter/supabase_flutter.dart';

class AuthService {
  final GoTrueClient _auth = Supabase.instance.client.auth;

  Stream<AuthState> get authStateChanges => _auth.onAuthStateChange;
  Stream<User?> get userStream => _auth.onAuthStateChange.map((state) => state.session?.user);

  User? get currentUser => _auth.currentUser;

  bool get isProUser => currentUser?.appMetadata?['pro'] ?? false;

  Future<AuthResponse> signInWithEmail(String email, String password) async {
    return await _auth.signInWithPassword(
      email: email,
      password: password,
    );
  }

  Future<AuthResponse> signUpWithEmail(String email, String password) async {
    return await _auth.signUp(
      email: email,
      password: password,
    );
  }

  Future<void> signOut() async {
    await _auth.signOut();
  }

  Future<void> deleteAccount() async {
    await Supabase.instance.client.rpc('delete_user');
    await _auth.signOut();
  }

  Future<void> resetPassword(String email) async {
    await _auth.resetPasswordForEmail(
      email,
      // Web finishes the reset itself. In the app, the link must come back to the app:
      // it holds the one-time PKCE key the reset needs (the website can't finish it).
      redirectTo: kIsWeb ? 'https://reef-lynk-web.vercel.app' : 'reeflynk://reset-password',
    );
  }
}
