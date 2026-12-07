import Foundation
import UIKit
import UserNotifications
import WebKit

/// 🔔 Щоденне нагадування (від 1.0.4) — лише ЛОКАЛЬНІ сповіщення iOS: без сервера, без push-entitlement,
/// без фонового виконання (iOS сама показує заплановане сповіщення, застосунок у цей час не працює → батарея не витрачається).
///
/// Сторінка (лише довірена https://bilohash.com/comiks, головний кадр) шле в обробник `KomiksReminder` рядок JSON:
///   {"type":"status"}                                   — стан
///   {"type":"enable","hour":19,"minute":0,"lines":[…],"action":"Вчитися","lang":"uk"} — ТІЛЬКИ після натиску людини «Нагадувати мені»:
///                                                         тут уперше питаємо дозвіл iOS, потім плануємо
///   {"type":"disable"}                                  — вимкнути й прибрати заплановані
///   {"type":"skipToday"}                                — людина сьогодні вже вчилася → сьогоднішнього нагадування не буде
///   {"type":"openSettings"}                             — відкрити налаштування сповіщень застосунку (якщо дозвіл заборонено)
/// Будь-яке повідомлення може мати "id" (рядок/число) — він повертається у відповіді.
/// Відповідь: window.KomiksNativeReminder._message({type:"status", action, ok, permission, enabled, hour, minute, lang, studiedToday, id?, error?})
///
/// Планування: не повторюваний тригер, а 7 окремих сповіщень на 7 найближчих днів з ідентифікатором на дату
/// (`komiks.reminder.2026-12-07`). «Вчився сьогодні» прибирає лише сьогоднішнє. Щоразу, коли застосунок
/// відкривають, план оновлюється. Хто не відкривав застосунок тиждень, далі нагадувань не отримує — так і задумано
/// (не набридати тим, хто покинув навчання).
final class ReminderBridge: NSObject, UNUserNotificationCenterDelegate {
    static let shared = ReminderBridge()
    static let todayURL = URL(string: "https://bilohash.com/comiks/?app=ios#/today")!

    private static let prefix = "komiks.reminder."
    private static let category = "KOMIKS_REMINDER"
    private static let studyAction = "KOMIKS_STUDY"
    private static let days = 7
    private static let fallbackLines = [
        "Your comic heroes miss you! Five minutes of Norwegian?",
        "Time for a little Norwegian. One comic, one test — done!",
        "Keep your streak alive: a quick lesson is waiting.",
        "Hei! Ready for today's Norwegian words?",
        "A short comic now beats a long lesson someday.",
        "Your Norwegian is growing. Feed it a little today!"
    ]

    private let defaults = UserDefaults.standard
    private let center = UNUserNotificationCenter.current()
    weak var web: WKWebView?
    private var pendingOpen: URL?
    private var activated = false

    private enum Key {
        static let enabled = "komiks.reminder.enabled"
        static let hour = "komiks.reminder.hour"
        static let minute = "komiks.reminder.minute"
        static let lines = "komiks.reminder.lines"
        static let action = "komiks.reminder.action"
        static let lang = "komiks.reminder.lang"         // мова текстів, які прислала сторінка (щоб після зміни мови сайту оновити)
        static let studied = "komiks.reminder.studied"   // "yyyy-MM-dd" — день, коли людина вже вчилася
    }

    /// Викликати один раз під час запуску (AppDelegate): делегат потрібен ДО того, як iOS передасть натиск на сповіщення.
    func activate() {
        guard !activated else { return }
        activated = true
        center.delegate = self
        NotificationCenter.default.addObserver(self, selector: #selector(appBecameActive),
                                               name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    /// Адреса, яку треба відкрити після натиску на сповіщення під час холодного старту (вікна ще немає).
    func takePendingOpen() -> URL? {
        let url = pendingOpen
        pendingOpen = nil
        return url
    }

    // MARK: Повідомлення зі сторінки

    func handle(type: String, body: [String: Any]) {
        let id = Self.requestId(body["id"])
        switch type {
        case "status":
            reply(action: type, id: id)
        case "enable":
            enable(body: body, id: id)
        case "disable":
            defaults.set(false, forKey: Key.enabled)
            removePending { self.reply(action: type, id: id) }
        case "skipToday":
            let today = Self.dayKey(Date())
            defaults.set(today, forKey: Key.studied)
            center.removePendingNotificationRequests(withIdentifiers: [Self.prefix + today])
            center.removeDeliveredNotifications(withIdentifiers: [Self.prefix + today])
            reply(action: type, id: id)
        case "openSettings":
            DispatchQueue.main.async {
                if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            reply(action: type, id: id)
        default:
            break
        }
    }

    private func enable(body: [String: Any], id: Any?) {
        guard let hour = Self.intValue(body["hour"]), (0...23).contains(hour),
              let minute = Self.intValue(body["minute"]), (0...59).contains(minute) else {
            reply(action: "enable", id: id, ok: false, error: "time"); return
        }
        let lines = (body["lines"] as? [Any] ?? [])
            .compactMap { $0 as? String }
            .map { Self.clean($0, max: 160) }
            .filter { !$0.isEmpty }
        let action = Self.clean(body["action"] as? String ?? "", max: 30)
        let lang = Self.clean(body["lang"] as? String ?? "", max: 12)
        // Дозвіл iOS питаємо ЛИШЕ тут — після натиску людини на сайті. Без значка на іконці (badge).
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            DispatchQueue.main.async {
                guard granted else {
                    self.defaults.set(false, forKey: Key.enabled)
                    self.removePending { self.reply(action: "enable", id: id, ok: false, error: "denied") }
                    return
                }
                self.defaults.set(true, forKey: Key.enabled)
                self.defaults.set(hour, forKey: Key.hour)
                self.defaults.set(minute, forKey: Key.minute)
                self.defaults.set(Array(lines.prefix(8)), forKey: Key.lines)
                self.defaults.set(action, forKey: Key.action)
                self.defaults.set(lang, forKey: Key.lang)
                self.schedule { self.reply(action: "enable", id: id) }
            }
        }
    }

    // MARK: Планування

    @objc private func appBecameActive() { replan(notify: true) }

    /// Оновити план (кожне відкриття застосунку): дозвіл могли зняти в Налаштуваннях, дні могли минути.
    func replan(notify: Bool = false) {
        guard defaults.bool(forKey: Key.enabled) else { return }
        center.getNotificationSettings { settings in
            DispatchQueue.main.async {
                let done: () -> Void = { if notify { self.reply(action: "status", id: nil) } }
                switch settings.authorizationStatus {
                case .authorized, .provisional, .ephemeral: self.schedule(done)
                default: self.removePending(done)   // дозвіл зняли — нічого не плануємо, але вибір людини пам'ятаємо
                }
            }
        }
    }

    private func schedule(_ done: @escaping () -> Void) {
        let hour = defaults.integer(forKey: Key.hour)
        let minute = defaults.integer(forKey: Key.minute)
        let saved = defaults.stringArray(forKey: Key.lines) ?? []
        let lines = saved.isEmpty ? Self.fallbackLines : saved
        let actionTitle = defaults.string(forKey: Key.action).flatMap { $0.isEmpty ? nil : $0 } ?? "Study"
        let studied = defaults.string(forKey: Key.studied)

        let study = UNNotificationAction(identifier: Self.studyAction, title: actionTitle, options: [.foreground])
        center.setNotificationCategories([UNNotificationCategory(identifier: Self.category, actions: [study],
                                                                 intentIdentifiers: [], options: [])])

        let calendar = Calendar.current
        let now = Date()
        let startOfToday = calendar.startOfDay(for: now)
        removePending {
            for offset in 0..<Self.days {
                guard let day = calendar.date(byAdding: .day, value: offset, to: startOfToday),
                      let fire = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day) else { continue }
                let key = Self.dayKey(day)
                if fire <= now || key == studied { continue }   // час минув або сьогодні вже вчився
                let content = UNMutableNotificationContent()
                content.title = "Komiks·Lab"
                let index = (calendar.ordinality(of: .day, in: .era, for: day) ?? offset) % lines.count
                content.body = lines[index]
                content.sound = .default
                content.categoryIdentifier = Self.category
                content.threadIdentifier = "komiks.reminder"
                var parts = calendar.dateComponents([.year, .month, .day], from: day)
                parts.hour = hour
                parts.minute = minute
                let trigger = UNCalendarNotificationTrigger(dateMatching: parts, repeats: false)
                self.center.add(UNNotificationRequest(identifier: Self.prefix + key, content: content, trigger: trigger))
            }
            done()
        }
    }

    /// Прибрати всі наші заплановані сповіщення (лише з нашим префіксом).
    private func removePending(_ done: @escaping () -> Void) {
        center.getPendingNotificationRequests { requests in
            let ids = requests.map(\.identifier).filter { $0.hasPrefix(Self.prefix) }
            self.center.removePendingNotificationRequests(withIdentifiers: ids)
            DispatchQueue.main.async(execute: done)
        }
    }

    // MARK: Відповідь сторінці

    private func reply(action: String, id: Any?, ok: Bool = true, error: String? = nil) {
        center.getNotificationSettings { settings in
            let permission: String
            switch settings.authorizationStatus {
            case .notDetermined: permission = "notDetermined"
            case .denied: permission = "denied"
            case .authorized: permission = "authorized"
            case .provisional: permission = "provisional"
            case .ephemeral: permission = "ephemeral"
            @unknown default: permission = "unknown"
            }
            DispatchQueue.main.async {
                var payload: [String: Any] = [
                    "type": "status", "action": action, "ok": ok, "permission": permission,
                    "enabled": self.defaults.bool(forKey: Key.enabled),
                    "hour": self.defaults.object(forKey: Key.hour) == nil ? 19 : self.defaults.integer(forKey: Key.hour),
                    "minute": self.defaults.integer(forKey: Key.minute),
                    "lang": self.defaults.string(forKey: Key.lang) ?? "",
                    "studiedToday": self.defaults.string(forKey: Key.studied) == Self.dayKey(Date())
                ]
                if let id { payload["id"] = id }
                if let error { payload["error"] = error }
                guard let web = self.web, let data = try? JSONSerialization.data(withJSONObject: payload),
                      let json = String(data: data, encoding: .utf8) else { return }
                web.evaluateJavaScript("window.KomiksNativeReminder && window.KomiksNativeReminder._message(\(json));",
                                       completionHandler: nil)
            }
        }
    }

    // MARK: Сповіщення iOS

    /// Застосунок відкритий — людина й так тут, банер не показуємо.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([])
    }

    /// Натиск на сповіщення або на кнопку «Вчитися» → відкрити «Сьогодні».
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let id = response.notification.request.identifier
        let action = response.actionIdentifier
        if id.hasPrefix(Self.prefix), action == UNNotificationDefaultActionIdentifier || action == Self.studyAction {
            DispatchQueue.main.async {
                if let web = self.web { web.load(URLRequest(url: Self.todayURL)) } else { self.pendingOpen = Self.todayURL }
            }
        }
        completionHandler()
    }

    // MARK: Дрібниці

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    static func dayKey(_ date: Date) -> String {
        dayFormatter.timeZone = TimeZone.current
        return dayFormatter.string(from: date)
    }

    private static func intValue(_ value: Any?) -> Int? {
        if let n = value as? NSNumber { return n.intValue }
        if let s = value as? String { return Int(s) }
        return nil
    }

    private static func requestId(_ value: Any?) -> Any? {
        if let s = value as? String, s.count <= 40 { return s }
        if let n = value as? NSNumber { return n }
        return nil
    }

    /// Лише простий текст: без керівних символів, обрізано за довжиною.
    private static func clean(_ text: String, max: Int) -> String {
        let flat = String(text.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : Character($0) })
        return String(flat.trimmingCharacters(in: .whitespacesAndNewlines).prefix(max))
    }
}
