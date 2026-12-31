import 'package:dockly_core/dockly_core.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:google_sign_in/google_sign_in.dart';

import '../../../core/firebase_options.dart';
import '../domain/auth_gateway.dart';

/// Gerçek Firebase kimlik köprüsü (docs/23 §3, docs/26 §8).
///
/// Yalnız kimlik doğrular ve ID token üretir; oturumun sahibi BİZİM sunucudur
/// (POST /v1/auth/sessions bu token'ı Google JWKS ile doğrular). Şifreler
/// hiçbir zaman bizim elimizden geçip saklanmaz — Firebase yönetir.
/// Bootstrap yalnız web'de ve Firebase.initializeApp başarılıysa bunu devreye
/// alır; aksi hâlde StubAuthGateway kalır (uygulama misafir modda çalışır).
class FirebaseAuthGateway implements AuthGateway {
  FirebaseAuthGateway({FirebaseAuth? auth}) : _auth = auth ?? FirebaseAuth.instance;

  final FirebaseAuth _auth;

  /// Yerli Google girişi (yalnız mobil). Tembel kurulur: web'de ve testlerde
  /// platform kanalına hiç dokunulmaz.
  GoogleSignIn? _googleSignIn;
  GoogleSignIn get _google => _googleSignIn ??= GoogleSignIn(
        clientId: mooriraFirebaseOptionsIos?.iosClientId,
        scopes: const <String>['email'],
      );

  @override
  String? get currentEmail => _auth.currentUser?.email;

  @override
  Future<String> obtainIdToken(AuthProviderKind kind) async {
    switch (kind) {
      case AuthProviderKind.google:
        return _guard(() async {
          // Web: popup akışı. MOBİL: YERLİ Google girişi.
          // SAHA HATASI (2026-12-31): signInWithProvider girişi
          // moorira.firebaseapp.com üzerindeki web yönlendirmesiyle yapıyordu;
          // tarayıcı oturum deposu araya giren bir uygulama geçişinde
          // (Google'ın "sen misin?" onayı gibi) kaybolunca kullanıcı
          // "Unable to process request due to missing initial state" yazan
          // çıkmaz bir sayfada kalıyordu. Yerli akışta web yönlendirmesi ve
          // oturum deposu yoktur — hata sınıfı tümüyle ortadan kalkar.
          final UserCredential cred = kIsWeb
              ? await _auth.signInWithPopup(GoogleAuthProvider())
              : await _signInWithGoogleNative();
          return _idTokenOf(cred);
        });
      case AuthProviderKind.apple:
        return _guard(() async {
          if (kIsWeb) {
            // Web'de Apple girişi ayrıca Apple Developer "Services ID"
            // yapılandırması ister — mağaza fazından sonra açılacak.
            throw const UnexpectedFailure(
                'Apple ile giriş şimdilik iOS uygulamasında.');
          }
          // iOS: yerli Sign in with Apple sayfası. App Store kuralı 4.8:
          // üçüncü taraf girişi (Google) sunan uygulamada bu seçenek ZORUNLU.
          final UserCredential cred =
              await _auth.signInWithProvider(AppleAuthProvider());
          return _idTokenOf(cred);
        });
      case AuthProviderKind.phone:
        throw const UnexpectedFailure('Bu giriş yöntemi çok yakında.');
      case AuthProviderKind.guest:
        // Misafirlik uygulamada "oturumsuz" durumdur; anonim Firebase hesabı
        // bilinçli olarak AÇILMAZ (docs/23 §3.3 — gereksiz hesap kirliliği).
        throw const UnexpectedFailure('Misafir modu için giriş gerekmez.');
      case AuthProviderKind.email:
        throw const UnexpectedFailure(
            'E-posta girişi için signInWithEmail kullanılır.');
    }
  }

  /// Google hesap seçicisini açar, dönen kimlikle Firebase'e girer.
  Future<UserCredential> _signInWithGoogleNative() async {
    final GoogleSignInAccount? account = await _google.signIn();
    if (account == null) {
      // Kullanıcı pencereyi kapattı — web akışıyla aynı mesaj.
      throw const AuthFailure('Google penceresi kapatıldı — tekrar deneyin.');
    }
    final GoogleSignInAuthentication tokens = await account.authentication;
    final OAuthCredential credential = GoogleAuthProvider.credential(
      idToken: tokens.idToken,
      accessToken: tokens.accessToken,
    );
    return _auth.signInWithCredential(credential);
  }

  @override
  Future<String> signInWithEmail({required String email, required String password}) {
    return _guard(() async {
      final UserCredential cred = await _auth.signInWithEmailAndPassword(
          email: email, password: password);
      return _idTokenOf(cred);
    });
  }

  @override
  Future<String> registerWithEmail({required String email, required String password}) {
    return _guard(() async {
      final UserCredential cred = await _auth.createUserWithEmailAndPassword(
          email: email, password: password);
      return _idTokenOf(cred);
    });
  }

  @override
  Future<void> sendPasswordReset(String email) async {
    // ŞİFREMİ UNUTTUM (kurucu talebi 2026-09-25): Firebase sıfırlama e-postası
    // gönderir; kullanıcı bağlantıdaki sayfada yeni şifresini belirler.
    // Hata eşlemesi giriş akışıyla AYNI dili konuşur (firebaseAuthErrorTr).
    await _guard(() async {
      await _auth.sendPasswordResetEmail(email: email);
      return ''; // _guard String döndürür; burada değer kullanılmaz
    });
  }

  @override
  Future<void> signOutProvider() async {
    try {
      await _auth.signOut();
    } catch (_) {
      // Sağlayıcı çıkışı en-iyi-çaba: yerel oturum temizliği her durumda yapılır.
    }
    if (!kIsWeb) {
      try {
        // Sonraki girişte hesap seçici yeniden sorulsun (en-iyi-çaba).
        await _google.signOut();
      } catch (_) {}
    }
  }

  @override
  Future<bool> deleteProviderAccount() async {
    // SAHA DÜZELTMESİ (2026-10-27): sunucu kaydı silinse de Firebase hesabı
    // yaşıyordu — aynı e-posta+şifreyle tekrar girilebiliyordu. Silme hesap
    // açılışından hemen sonra yapıldığında Firebase ek doğrulama istemez;
    // 'requires-recent-login' gelirse en iyi çaba: false döner, çağıran
    // çıkışla tamamlar (sunucudaki KVKK silmesi zaten bitmiştir).
    try {
      final User? user = _auth.currentUser;
      if (user == null) return true;
      await user.delete();
      return true;
    } on FirebaseAuthException {
      await signOutProvider();
      return false;
    } catch (_) {
      await signOutProvider();
      return false;
    }
  }

  static Future<String> _idTokenOf(UserCredential cred) async {
    final String? token = await cred.user?.getIdToken();
    if (token == null || token.isEmpty) {
      throw const UnexpectedFailure('Kimlik doğrulanamadı. Tekrar deneyin.');
    }
    return token;
  }

  /// FirebaseAuthException → uygulamanın tek hata dili (AppFailure, Türkçe).
  static Future<String> _guard(Future<String> Function() body) async {
    try {
      return await body();
    } on FirebaseAuthException catch (e) {
      throw firebaseAuthErrorTr(e.code);
    } on AppFailure {
      rethrow;
    } catch (_) {
      throw const UnexpectedFailure('Giriş yapılamadı. Tekrar deneyin.');
    }
  }
}

/// Firebase hata kodu → kullanıcı dostu Türkçe mesaj (saf işlev — birim testli).
AppFailure firebaseAuthErrorTr(String code) {
  switch (code) {
    case 'invalid-email':
      return const AuthFailure('E-posta adresi geçersiz görünüyor.');
    case 'user-not-found':
      return const AuthFailure(
          'Bu e-posta ile kayıt bulunamadı — önce "Kayıt ol"u deneyin.');
    case 'wrong-password':
    case 'invalid-credential':
    case 'INVALID_LOGIN_CREDENTIALS':
      return const AuthFailure('E-posta ya da şifre hatalı.');
    case 'email-already-in-use':
      return const AuthFailure(
          'Bu e-posta zaten kayıtlı — "Giriş yap"ı deneyin.');
    case 'weak-password':
      return const AuthFailure('Şifre çok zayıf — en az 6 karakter kullanın.');
    case 'user-disabled':
      return const AuthFailure('Bu hesap devre dışı bırakılmış.');
    case 'too-many-requests':
      return const AuthFailure(
          'Çok fazla deneme yapıldı — birkaç dakika sonra tekrar deneyin.');
    case 'popup-closed-by-user':
    case 'cancelled-popup-request':
      return const AuthFailure('Google penceresi kapatıldı — tekrar deneyin.');
    case 'popup-blocked':
      return const AuthFailure(
          'Tarayıcı açılır pencereyi engelledi — izin verip tekrar deneyin.');
    case 'network-request-failed':
      return const NetworkFailure();
    default:
      return const UnexpectedFailure('Giriş yapılamadı. Tekrar deneyin.');
  }
}
