import Foundation
import UpdateSources
import UpdateInstaller
@_spi(Testing) import PatchedClient

// Uninstall… in Applications: what offers it, the question, and the result. The installer is a recorder.

@MainActor private func uninstalls(_ installer: FakeInstaller) -> [String] { installer.recorder.events.filter { $0.hasPrefix("uninstall") } }

@MainActor func registerUninstallScreenChecks() {
    check("uninstall: offered for every ordinary app, never for Patched or one with an organisation's policy") {
        let a = app("Alpha"), b = app("Bravo"), own = app("Patched", id: "im.patched.app")
        let controller = makeController(outcomes: [a, b, own].map { outcome($0, .upToDate) })
        controller.readAppPolicies = { AppPolicies(policies: [AppPolicy(bundleID: b.bundleID!)]) }
        await runCheck(controller)
        let offered = controller.rows.filter { controller.offersUninstall($0) }.map(\.name)
        try expect(offered == ["Alpha"], "\(offered)")
        for row in controller.rows where row.name != "Alpha" {
            controller.askToUninstall(id: row.id)
            try expect(controller.uninstallPrompt == nil, "\(row.name) asked")
        }
    }
    check("uninstall: asks first and says what stays; Cancel, and a question about an older state, do nothing") {
        let installer = FakeInstaller()
        let controller = makeController(outcomes: [outcome(app("Alpha"), .upToDate)], installer: installer)
        await runCheck(controller)
        controller.askToUninstall(id: controller.rows[0].id)
        let prompt = try controller.uninstallPrompt.unwrap()
        try expect(prompt.kind == .ask && prompt.title == "Uninstall Alpha?", "\(prompt)")
        try expect(prompt.message.contains("Bin") && prompt.message.contains("documents stay") && !prompt.message.contains("\u{2014}"), prompt.message)
        try expect(!prompt.message.contains("password") && !prompt.message.contains("is open"), prompt.message)
        controller.dismissUninstallPrompt(); await controller.waitUntilIdle()
        try expect(uninstalls(installer).isEmpty && controller.uninstallPrompt == nil && controller.rows.count == 1, "uninstalled without a yes")
        await runCheck(controller)
        controller.confirmUninstall(prompt); await controller.waitUntilIdle()
        try expect(uninstalls(installer).isEmpty, "an old question was answered")
    }
    check("uninstall: a yes removes that one app from the list and says it is in the Bin") {
        let installer = FakeInstaller()
        let controller = makeController(outcomes: [outcome(app("Alpha"), .upToDate), outcome(app("Bravo"), .upToDate)], installer: installer)
        await runCheck(controller)
        let seen = SeenText()
        installer.uninstallHandler = { path in
            await MainActor.run { seen.text = controller.row(id: path)?.listActivity }
            return AppUninstallReport(homebrewCommand: "brew uninstall --cask --force alpha")
        }
        controller.askToUninstall(id: controller.rows[0].id)
        let prompt = try controller.uninstallPrompt.unwrap()
        await runOperation(controller) { controller.confirmUninstall(prompt) }
        try expect(uninstalls(installer) == ["uninstall Alpha.app quit=false"], "\(uninstalls(installer))")
        try expect(controller.rows.map(\.name) == ["Bravo"] && seen.text == "Uninstalling…", "\(controller.rows.map(\.name)) \(seen.text ?? "")")
        let notice = try controller.uninstallPrompt.unwrap()
        try expect(notice.kind == .notice && notice.title == "Alpha was uninstalled" && notice.message.contains("brew uninstall --cask --force alpha"), "\(notice)")
    }
    check("uninstall: the counts leave out an app that is gone, with the update it was waiting for") {
        let controller = makeController(outcomes: [outcome(app("Alpha"), .updateAvailable(offer("2.0"))), outcome(app("Bravo"), .updateAvailable(offer("2.0")))])
        await runCheck(controller)
        try expect(controller.summary == "2 apps checked, 2 with updates available.", controller.summary)
        controller.askToUninstall(id: controller.rows[0].id)
        let prompt = try controller.uninstallPrompt.unwrap()
        await runOperation(controller) { controller.confirmUninstall(prompt) }
        try expect(controller.rows.map(\.name) == ["Bravo"] && controller.availableUpdateCount == 1, "\(controller.rows.map(\.name))")
        try expect(controller.summary == "1 apps checked, 1 with updates available.", controller.summary)
    }
    check("uninstall: an open app is quit, and a password asked for, only if the question said so") {
        let installer = FakeInstaller()
        let controller = makeController(outcomes: [outcome(app("Alpha"), .upToDate)], installer: installer, likelyNeedsAdmin: { _ in true })
        controller.appIsRunning = { _, _ in true }
        await runCheck(controller)
        controller.askToUninstall(id: controller.rows[0].id)
        let off = try controller.uninstallPrompt.unwrap()
        try expect(off.kind == .notice && off.message.contains("Update apps that need admin rights"), "\(off)")
        controller.confirmUninstall(off); await controller.waitUntilIdle()
        try expect(uninstalls(installer).isEmpty, "uninstalled with the helper off")
        controller.helperActive = { true }
        controller.askToUninstall(id: controller.rows[0].id)
        let prompt = try controller.uninstallPrompt.unwrap()
        try expect(prompt.message.contains("Alpha is open. Patched will quit it first.") && prompt.message.contains("administrator's password"), prompt.message)
        await runOperation(controller) { controller.confirmUninstall(prompt) }
        try expect(uninstalls(installer) == ["uninstall Alpha.app quit=true"], "\(uninstalls(installer))")
    }
    check("uninstall: a refusal is explained and the app stays in the list") {
        for refusal in [InstallRefusal.adminDenied("x"), .needsAdmin("x"), .adminReplaceUnavailable("x"), .appRunning("x"), .appWouldNotQuit("x"),
                        .heldByOrganisation("x"), .io("x"), .unresolved("x"), .busy("x"), .unsafePath("/x")] {
            let installer = FakeInstaller()
            installer.uninstallHandler = { _ in throw refusal }
            let controller = makeController(outcomes: [outcome(app("Alpha"), .upToDate)], installer: installer)
            await runCheck(controller)
            controller.askToUninstall(id: controller.rows[0].id)
            let prompt = try controller.uninstallPrompt.unwrap()
            await runOperation(controller) { controller.confirmUninstall(prompt) }
            let notice = try controller.uninstallPrompt.unwrap(), row = try controller.rows.first.unwrap()
            try expect(notice.kind == .notice && notice.message.contains("Alpha") && !notice.message.contains("\u{2014}"), "\(refusal.code): \(notice)")
            try expect(row.result?.kind == .failure && row.activity == .idle, "\(refusal.code): \(row)")
        }
    }
    check("uninstall: the button is drawn on the Applications list, and only a click there or in the Catalogue asks") {
        let controller = makeController(outcomes: [outcome(app("Alpha"), .updateAvailable(offer("2.0")))])
        await runCheck(controller)
        let painted = try paintedText(AppsListView(controller: controller, showUpdate: { _ in }))
        try expect(painted.contains("Uninstall"), painted)
        let root = sourcesRoot()
        var callers: [String] = []
        for relative in (FileManager.default.enumerator(atPath: root)?.allObjects as? [String]) ?? [] where relative.hasSuffix(".swift") {
            let text = try String(contentsOfFile: root + "/" + relative, encoding: .utf8)
            if text.contains(".askToUninstall(") || text.contains(".uninstall(appAt:") { callers.append(relative) }
        }
        try expect(callers.sorted() == ["PatchedClient/AppUpdatesController.swift", "PatchedClient/AppsListView.swift", "PatchedClient/UninstallApp.swift"],
                   "\(callers.sorted())")
    }
}

@MainActor private final class SeenText { var text: String? }
