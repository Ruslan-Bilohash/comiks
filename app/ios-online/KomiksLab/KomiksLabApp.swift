import SwiftUI
import UIKit

/// Komiks·Lab для iPhone/iPad: вікно з сайтом bilohash.com/comiks (як Android 1.3)
/// плюс оплата Premium через StoreKit 2. Premium вмикає лише сервер після перевірки підпису Apple.
@main
struct KomiksLabApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var store = StoreKitBridge()

    var body: some Scene {
        WindowGroup {
            KomiksWebView(store: store)
                .ignoresSafeArea(edges: .bottom)
                .background(Color("LaunchBackground"))
                .task { store.startListening() }
        }
    }
}

/// 1.0.4: делегат сповіщень треба поставити під час запуску — інакше натиск на нагадування,
/// що запустив застосунок із нуля, не дійде до ReminderBridge.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        ReminderBridge.shared.activate()
        return true
    }
}
