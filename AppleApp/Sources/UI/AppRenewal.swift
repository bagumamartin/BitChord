#if os(iOS)
import BackgroundTasks
import Observation
import SwiftUI
import UIKit
import UserNotifications

/// Keeps a sideloaded copy from expiring unnoticed: it reads the date the
/// signature ends, reminds before it, and hands the signer what it needs.
///
/// The reminders are local. Push needs a paid account's entitlement, which the
/// people this is for do not have, and iOS delivers a scheduled notification
/// with the app closed all the same.
@MainActor @Observable final class AppRenewal {
    static let shared = AppRenewal()

    enum Prompt: Identifiable {
        case offerReminders, expiring, confirmRenewal
        var id: Self { self }
    }

    private(set) var profile: SigningProfile?
    private(set) var ends: Date?
    private(set) var notificationsDenied = false
    private(set) var remindersOn = UserDefaults.standard.bool(forKey: Keys.reminders)
    private(set) var updateNoticesOn = UserDefaults.standard.bool(forKey: Keys.updates)
    /// The question the shell shows over whatever is on screen.
    var prompt: Prompt?
    /// Software Update, opened from a notification or when a signer won't open.
    var showingUpdates = false

    /// It is running, so if its date has passed the signer renewed it unseen.
    var renewedElsewhere: Bool { ends.map { $0 <= Date() } ?? false }
    var isExpiring: Bool {
        guard let profile, let ends else { return false }
        let left = ends.timeIntervalSinceNow
        return left > 0 && left <= profile.noticePeriod
    }
    var signer: SignerApp {
        SignerApp(rawValue: UserDefaults.standard.string(forKey: SignerApp.key) ?? "") ?? .esignReborn
    }

    private enum Keys {
        static let reminders = "bitchord.renewalReminders"
        static let updates = "bitchord.updateNotices"
        static let offered = "bitchord.renewalOffered"
        static let confirmed = "bitchord.renewalConfirmedAt"
        static let askedOn = "bitchord.renewalAskedOn"
        static let awaitingReturn = "bitchord.renewalAwaitingReturn"
        static let noticedUpdate = "bitchord.updateNoticed"
    }

    // MARK: - Reading the signature

    /// Runs at launch, on every return to the app and in the background check,
    /// so a renewal moves the reminders without anyone touching a setting.
    func refresh() async {
        profile = SigningProfile.installed()
        ends = profile?.end(confirmedRenewal: UserDefaults.standard.object(forKey: Keys.confirmed) as? Date)
        guessSigner()
        let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        notificationsDenied = status == .denied
        await schedule()
        scheduleBackgroundCheck()
    }

    /// Asks at most one thing, and never while something else is up.
    func foreground(canAsk: Bool) async {
        await refresh()
        guard let profile, let ends, canAsk, prompt == nil else { return }
        if UserDefaults.standard.bool(forKey: Keys.awaitingReturn) {
            UserDefaults.standard.removeObject(forKey: Keys.awaitingReturn)
            prompt = .confirmRenewal
        } else if isExpiring {
            let today = Calendar.current.startOfDay(for: Date())
            guard UserDefaults.standard.object(forKey: Keys.askedOn) as? Date != today else { return }
            UserDefaults.standard.set(today, forKey: Keys.askedOn)
            prompt = .expiring
        } else if profile.isShortLived, ends > Date(), !remindersOn, !UserDefaults.standard.bool(forKey: Keys.offered) {
            UserDefaults.standard.set(true, forKey: Keys.offered)
            prompt = .offerReminders
        }
    }

    func confirmRenewed() {
        UserDefaults.standard.set(Date(), forKey: Keys.confirmed)
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: Self.reminderIDs)
        Task { await refresh() }
    }

    private func guessSigner() {
        guard UserDefaults.standard.string(forKey: SignerApp.key) == nil else { return }
        let installed = Set(SignerApp.allCases.filter { $0.home.map(UIApplication.shared.canOpenURL) ?? false })
        if let found = SignerApp.guess(installed: installed, shortLived: profile?.isShortLived ?? false) {
            UserDefaults.standard.set(found.rawValue, forKey: SignerApp.key)
        }
    }

    // MARK: - Renewing

    /// A newer release renews and updates in one go. Otherwise SideStore and
    /// AltStore refresh what they have, and the rest sign this version again.
    func renew() async {
        let checker = UpdateChecker.shared
        let signer = signer
        if checker.latest == nil { await checker.pollOnce() }
        var target: URL?
        switch checker.comparison {
        case .newer: target = signer.install(checker.latest?.download?.url)
        case .same where !signer.refreshesInPlace: target = signer.install(checker.latest?.download?.url)
        default: break
        }
        guard let url = target ?? signer.home, await UIApplication.shared.open(url) else {
            showingUpdates = true
            return
        }
        if signer.refreshesInPlace, target == nil { UserDefaults.standard.set(true, forKey: Keys.awaitingReturn) }
    }

    // MARK: - Notifications

    private static let reminderIDs = (0..<3).map { "bitchord.renewal.\($0)" }
    private static let updateID = "bitchord.update"
    private static let category = "bitchord.renewal"
    private static let categoryInPlace = "bitchord.renewal.inplace"
    static let renewAction = "renew"
    static let renewedAction = "renewed"

    func setReminders(_ on: Bool) async {
        remindersOn = on ? await allowed() : false
        UserDefaults.standard.set(remindersOn, forKey: Keys.reminders)
        await schedule()
    }

    func setUpdateNotices(_ on: Bool) async {
        updateNoticesOn = on ? await allowed() : false
        UserDefaults.standard.set(updateNoticesOn, forKey: Keys.updates)
        scheduleBackgroundCheck()
    }

    private func allowed() async -> Bool {
        let granted = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
        notificationsDenied = !granted
        return granted
    }

    private func schedule() async {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: Self.reminderIDs)
        guard remindersOn, let profile, let ends else { return }
        let renew = UNNotificationAction(identifier: Self.renewAction, title: String(localized: "Renew Now"), options: .foreground)
        let done = UNNotificationAction(identifier: Self.renewedAction, title: String(localized: "Already Renewed"))
        center.setNotificationCategories([
            UNNotificationCategory(identifier: Self.category, actions: [renew], intentIdentifiers: []),
            UNNotificationCategory(identifier: Self.categoryInPlace, actions: [renew, done], intentIdentifiers: []),
        ])
        let content = UNMutableNotificationContent()
        content.title = String(localized: "Renew BitChord")
        content.body = String(localized: "BitChord stops opening on \(Self.format(ends)). Renew over this copy to keep your library and downloads.")
        content.sound = .default
        content.categoryIdentifier = signer.refreshesInPlace ? Self.categoryInPlace : Self.category
        for (id, date) in zip(Self.reminderIDs, profile.reminders(end: ends, now: Date())) {
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, date.timeIntervalSinceNow), repeats: false)
            try? await center.add(UNNotificationRequest(identifier: id, content: content, trigger: trigger))
        }
    }

    static func format(_ date: Date) -> String {
        date.formatted(.dateTime.weekday(.wide).day().month(.wide).hour().minute())
    }

    // MARK: - Background check

    static let backgroundTaskIdentifier = "app.bitchord.renewal"

    /// From the app's init, like `DownloadSync`: a handler registered after
    /// launch never receives its task.
    static func register() {
        UNUserNotificationCenter.current().delegate = RenewalNotificationDelegate.shared
        BGTaskScheduler.shared.register(forTaskWithIdentifier: backgroundTaskIdentifier, using: .main) { task in
            let work = Task { @MainActor in
                await AppRenewal.shared.refresh()
                await AppRenewal.shared.noticeUpdate()
                task.setTaskCompleted(success: !Task.isCancelled)
            }
            task.expirationHandler = { work.cancel() }
        }
    }

    private func scheduleBackgroundCheck() {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.backgroundTaskIdentifier)
        guard updateNoticesOn else { return }
        let request = BGAppRefreshTaskRequest(identifier: Self.backgroundTaskIdentifier)
        request.earliestBeginDate = Date().addingTimeInterval(12 * 3_600)
        try? BGTaskScheduler.shared.submit(request)
    }

    /// Once per release, and only from the background: in the app the usual
    /// alert says it.
    private func noticeUpdate() async {
        guard updateNoticesOn else { return }
        // Not `check`, which brings back an update the listener put off.
        await UpdateChecker.shared.pollOnce()
        guard let release = UpdateChecker.shared.available, !Task.isCancelled,
              UserDefaults.standard.string(forKey: Keys.noticedUpdate) != release.id else { return }
        let content = UNMutableNotificationContent()
        content.title = String(localized: "BitChord \(release.version) Is Available")
        content.body = String(localized: "Tap to see what’s new and install it.")
        content.sound = .default
        do {
            try await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: Self.updateID, content: content, trigger: nil))
            UserDefaults.standard.set(release.id, forKey: Keys.noticedUpdate)
        } catch {}
    }
}

private final class RenewalNotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    static let shared = RenewalNotificationDelegate()

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let action = response.actionIdentifier
        await handle(action)
    }

    @MainActor private func handle(_ action: String) async {
        let renewal = AppRenewal.shared
        switch action {
        case AppRenewal.renewAction: await renewal.renew()
        case AppRenewal.renewedAction:
            await renewal.refresh()
            renewal.confirmRenewed()
        default: renewal.showingUpdates = true
        }
    }
}

/// The renewal part of Settings ▸ About ▸ Software Update.
struct RenewalSection: View {
    @State private var renewal = AppRenewal.shared
    @AppStorage(SignerApp.key) private var signerName = SignerApp.esignReborn.rawValue
    @State private var opening = false
    @Environment(\.openURL) private var openURL

    private var signer: SignerApp { SignerApp(rawValue: signerName) ?? .other }

    var body: some View {
        if let ends = renewal.ends {
            Section {
                if renewal.renewedElsewhere {
                    LabeledContent("Works Until", value: String(localized: "Unknown"))
                } else {
                    LabeledContent("Works Until") {
                        Text(ends, format: .dateTime.weekday(.abbreviated).day().month().hour().minute())
                            .foregroundStyle(renewal.isExpiring ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                    }
                }
                if signer != .other {
                    Button {
                        opening = true
                        Task { await renewal.renew(); opening = false }
                    } label: {
                        HStack {
                            Text("Renew with \(signer.rawValue)")
                            Spacer()
                            if opening { ProgressView().controlSize(.small) }
                        }
                    }
                    .disabled(opening)
                }
                if signer.refreshesInPlace, renewal.isExpiring || renewal.renewedElsewhere {
                    Button("Already Renewed") { renewal.confirmRenewed() }
                }
                Toggle("Remind Me to Renew", isOn: Binding(
                    get: { renewal.remindersOn },
                    set: { on in Task { await renewal.setReminders(on) } }
                ))
            } header: {
                Text("Renewal")
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("After this date iOS won’t open BitChord until you renew it. Renew over this copy to keep your library and downloads.")
                    if signer.refreshesInPlace {
                        Text("To renew automatically, add \(signer.rawValue)’s Refresh All Apps action to a daily automation in Shortcuts.")
                    }
                }
            }
        }
        Section {
            Toggle("Notify Me About Updates", isOn: Binding(
                get: { renewal.updateNoticesOn },
                set: { on in Task { await renewal.setUpdateNotices(on) } }
            ))
            if renewal.notificationsDenied {
                Button("Allow Notifications in Settings") {
                    if let url = URL(string: UIApplication.openNotificationSettingsURLString) { openURL(url) }
                }
            }
        }
        .task { await renewal.refresh() }
    }
}

/// The renewal questions, and the page a notification opens.
struct RenewalPrompts: ViewModifier {
    let ready: Bool
    @State private var renewal = AppRenewal.shared
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .task(id: ready && scenePhase == .active) {
                guard scenePhase == .active else { return }
                // After launch has settled, and after an update has had its say:
                // installing one renews the app as well.
                try? await Task.sleep(for: .seconds(4))
                guard !Task.isCancelled else { return }
                await renewal.foreground(canAsk: ready && UpdateChecker.shared.available == nil)
            }
            .alert(title, isPresented: Binding(
                get: { renewal.prompt != nil },
                set: { if !$0 { renewal.prompt = nil } }
            ), presenting: renewal.prompt) { prompt in
                switch prompt {
                case .offerReminders:
                    Button("Remind Me") { Task { await renewal.setReminders(true) } }
                    Button("Not Now", role: .cancel) {}
                case .expiring:
                    Button("Renew Now") { Task { await renewal.renew() } }
                    Button("Later", role: .cancel) {}
                case .confirmRenewal:
                    Button("Renewed") { renewal.confirmRenewed() }
                    Button("Not Yet", role: .cancel) {}
                }
            } message: { prompt in
                switch prompt {
                case .offerReminders:
                    Text("Free Apple accounts sign apps for 7 days. BitChord can remind you before this copy stops opening.")
                case .expiring:
                    if let ends = renewal.ends {
                        Text("BitChord stops opening on \(AppRenewal.format(ends)). Renew over this copy to keep your library and downloads.")
                    }
                case .confirmRenewal:
                    Text("\(renewal.signer.rawValue) doesn’t tell BitChord when it refreshes, so your next reminder starts from your answer.")
                }
            }
            .sheet(isPresented: $renewal.showingUpdates) {
                NavigationStack {
                    UpdatesSettingsPage()
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { renewal.showingUpdates = false }
                            }
                        }
                }
            }
    }

    private var title: LocalizedStringKey {
        switch renewal.prompt {
        case .offerReminders: "Get a Reminder to Renew BitChord?"
        case .confirmRenewal: "Did You Renew BitChord?"
        case .expiring, nil: "Renew BitChord"
        }
    }
}
#endif
