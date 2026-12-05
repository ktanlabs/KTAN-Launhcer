import Foundation

/// Mirrors `NCLRLocalization.h` for Swift-only screens. The launcher's
/// Objective-C pages use the shared Chinese-keyed translation table there;
/// this table covers the strings that only appear in SwiftUI.
enum NCLRLocalization {
    static let defaultsKey = "NCLRLanguageMode"

    static var mode: Int { UserDefaults.standard.integer(forKey: defaultsKey) }

    static func code(mode: Int) -> String {
        switch mode {
        case 1: return "zh-Hans"
        case 2: return "en"
        case 3: return "tr"
        default:
            let preferred = Locale.preferredLanguages.first ?? "en"
            if preferred.hasPrefix("zh") { return "zh-Hans" }
            if preferred.hasPrefix("tr") { return "tr" }
            return "en"
        }
    }

    static func string(_ source: String, mode: Int) -> String {
        let language = code(mode: mode)
        if language == "zh-Hans" { return source }
        guard let pair = table[source] else { return source }
        let value = language == "tr" ? pair.1 : pair.0
        return value.isEmpty ? source : value
    }

    static func string(_ source: String) -> String {
        string(source, mode: mode)
    }

    private static let table: [String: (String, String)] = [
        "未登录": ("Not signed in", "Giriş yapılmadı"),
        "Microsoft 账号": ("Microsoft account", "Microsoft hesabı"),
        "游戏": ("Game", "Oyun"),
        "版本": ("Versions", "Sürümler"),
        "模组": ("Mods", "Modlar"),
        "光影": ("Shaders", "Shader'lar"),
        "资源包": ("Resource packs", "Kaynak paketleri"),
        "触控": ("Touch", "Dokunmatik"),
        "设置": ("Settings", "Ayarlar"),
        "管理账号": ("Manage account", "Hesabı yönet"),

        "还没有账号": ("No accounts yet", "Henüz hesap yok"),
        "添加第一个账号": ("Add your first account", "İlk hesabınızı ekleyin"),
        "角色管理": ("Characters", "Karakterler"),
        "返回": ("Back", "Geri"),
        "添加账号": ("Add account", "Hesap ekle"),
        "Microsoft 正版": ("Microsoft Premium", "Microsoft Premium"),
        "第三方登录": ("Third-party sign-in", "Üçüncü taraf girişi"),
        "离线登录": ("Offline sign-in", "Çevrimdışı giriş"),
        "%@的账号设置": ("%@ account settings", "%@ hesap ayarları"),
        "移除账号？": ("Remove account?", "Hesap kaldırılsın mı?"),
        "移除账号": ("Remove account", "Hesabı kaldır"),
        "取消": ("Cancel", "İptal"),
        "认证地址": ("Auth URL", "Kimlik doğrulama adresi"),
        "https://社区域名/api/yggdrasil": ("https://community.example/api/yggdrasil", "https://community.example/api/yggdrasil"),
        "账号或邮箱": ("Username or email", "Kullanıcı adı veya e-posta"),
        "密码": ("Password", "Parola"),
        "使用拥有 Minecraft: Java Edition 的 Microsoft 账号继续。": ("Continue with a Microsoft account that owns Minecraft: Java Edition.", "Minecraft: Java Edition'a sahip bir Microsoft hesabıyla devam edin."),
        "关闭": ("Close", "Kapat"),
        "创建离线账号": ("Create offline account", "Çevrimdışı hesap oluştur"),
        "Microsoft 正版登录": ("Microsoft sign-in", "Microsoft girişi"),
        "先登录正版账号": ("Sign in to a premium account first", "Önce premium hesapla giriş yapın"),
        "选择游戏角色": ("Choose a game character", "Oyun karakteri seçin"),
        "创建并使用": ("Create and use", "Oluştur ve kullan"),
        "登录并使用": ("Sign in and use", "Giriş yap ve kullan"),
        "继续登录": ("Continue signing in", "Girişe devam et"),
        "去登录": ("Sign in", "Giriş yap"),
        "玩家名": ("Player name", "Oyuncu adı"),
        "1–16 个字母、数字或下划线": ("1–16 letters, digits or underscores", "1–16 harf, rakam veya alt çizgi"),
        "皮肤": ("Skin", "Kaplama"),
        "手臂模型": ("Arm model", "Kol modeli"),
        "经典": ("Classic", "Klasik"),
        "细手臂": ("Slim", "İnce kol"),
        "皮肤和披风由该社区认证服务管理。": ("Skins and capes are managed by this community authentication service.", "Kaplamalar ve pelerinler bu topluluk kimlik doğrulama servisi tarafından yönetilir."),
        "披风（可选）": ("Cape (optional)", "Pelerin (isteğe bağlı)"),
        "披风": ("Cape", "Pelerin"),
        "重新登录": ("Sign in again", "Yeniden giriş yap"),
        "选择 PNG": ("Choose PNG", "PNG seç"),
        "选择 %@ PNG，当前：%@": ("Choose %@ PNG, current: %@", "%@ PNG seç, geçerli: %@"),
        "清除 %@": ("Clear %@", "%@ temizle"),
    ]
}
