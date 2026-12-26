import Foundation

/// The apps that can move from the App Store to their developer's own version. Compiled into Patched and its admin helper,
/// so nothing downloaded can add to it.
///
/// To add one, check all of this on the developer's real download:
/// - It is free in the App Store, and anything bought there belongs to an account with the developer.
/// - The bundle ID and Team ID are the same in both places, and Gatekeeper accepts the download.
/// - The download is a zip or a disk image, and Patched finds a confirmed update source for the app afterwards.
/// - `data` is `.stays` only when both versions are sandboxed. Patched then compares the two copies on each Mac.
///
/// Left out on purpose: The Unarchiver, Transmit, Paste, Spark and Gifox (another bundle ID), Microsoft's apps, Tailscale and
/// NordVPN (installer packages), BBEdit and Dropzone (bought inside the App Store version), Evernote (older on the
/// website), Mattermost and Yubico Authenticator (no confirmed update source), and every app that costs money in the App Store.
public enum AppStoreSwaps {
    public static let all: [AppStoreSwap] = [
        cask("Bitwarden", "com.bitwarden.desktop", "LTZ2PFU5D6", 1352778147, "bitwarden", .signInAgain),
        cask("Clockify Desktop", "coing.ClockifyDesktop", "LA96L67B8C", 1364502317, "clockify", .signInAgain),
        cask("CotEditor", "com.coteditor.CotEditor", "HT3Z3A72WZ", 1024640650, "coteditor", .stays),
        cask("Craft", "com.lukilabs.lukiapp", "LVV532B7S8", 1487937127, "craft", .stays),
        cask("Hidden Bar", "com.dwarvesv.minimalbar", "W777S7V8TN", 1452453066, "hiddenbar", .settingsStartAgain),
        cask("Rocket.Chat", "chat.rocket", "S6UPZG7ZR3", 1086818840, "rocket-chat", .signInAgain),
        cask("Slack", "com.tinyspeck.slackmacgap", "BQR82RBBHL", 803453959, "slack", .signInAgain),
        cask("Telegram", "ru.keepcoder.Telegram", "6N38VWS5BX", 747648890, "telegram", .signInAgain, caution: .secretChats),
        cask("Todoist", "com.todoist.mac.Todoist", "S3DD273774", 585829637, "todoist-app", .signInAgain),
        cask("WhatsApp", "net.whatsapp.WhatsApp", "57T9237FN3", 310633997, "whatsapp", .stays),
    ]

    private static func cask(_ name: String, _ bundleID: String, _ teamID: String, _ appStoreID: Int, _ token: String,
                             _ data: AppStoreSwap.DataOutcome, caution: AppStoreSwap.Caution? = nil) -> AppStoreSwap {
        AppStoreSwap(name: name, bundleID: bundleID, teamID: teamID, appStoreID: appStoreID, source: .homebrewCask(token: token),
                     data: data, caution: caution)
    }
}
