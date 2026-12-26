import SwiftUI
import UIKit
import AVFoundation
import os
import Photos
import UserNotifications
import LocalAuthentication
import CryptoKit
import FileManagerCore

/// What this installation may do. Under LiveContainer many capabilities depend on the
/// host app (its Info.plist, entitlements and Keychain group), so plans check here
/// instead of guessing. Results are recorded in docs/DEVICE-CHECKLIST.md.
struct CapabilityCheck: Identifiable, Sendable {
    enum State: Sendable { case available, limited, unavailable, info }
    let id = UUID()
    var group: String
    var name: String
    var value: String
    var state: State
}

@MainActor enum CapabilityProbe {
    static func run() async -> [CapabilityCheck] {
        var checks: [CapabilityCheck] = []
        func add(_ group: String, _ name: String, _ value: String, _ state: CapabilityCheck.State) { checks.append(CapabilityCheck(group: group, name: name, value: value, state: state)) }
        let info = Bundle.main.infoDictionary ?? [:]

        // System
        var system = utsname(); uname(&system)
        let machine = withUnsafeBytes(of: &system.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        add("System", "iPadOS", UIDevice.current.systemVersion, .info)
        add("System", "Model", machine, .info)
        add("System", "Physical Memory", Int64(ProcessInfo.processInfo.physicalMemory).formatted(.byteCount(style: .memory)), .info)
        add("System", "Thermal State", ["Nominal", "Fair", "Serious", "Critical"][min(3, ProcessInfo.processInfo.thermalState.rawValue)], .info)
        add("System", "Low Power Mode", ProcessInfo.processInfo.isLowPowerModeEnabled ? "On" : "Off", .info)
        let guest = Bundle.main.bundlePath.localizedCaseInsensitiveContains("LiveContainer") || ProcessInfo.processInfo.environment.keys.contains { $0.hasPrefix("LC_") }
        add("System", "Running as a LiveContainer Guest", guest ? "Yes" : "Not detected", .info)

        // Memory. What the signature grants and what iPadOS really allows are read separately; neither is worked out from the other.
        for (name, entitlement) in [("Increased Memory Limit", InstalledEntitlements.moreMemory), ("Extended Virtual Addressing", InstalledEntitlements.largerAddressSpace)] {
            let holds = InstalledEntitlements.holds(entitlement)
            add("Memory", name, holds.map { $0 ? "Active" : "Not active" } ?? "iPadOS does not say", holds.map { $0 ? .available : .limited } ?? .info)
        }
        add("Memory", "Most This App May Use", DeviceBudget.processLimit.map { Int64($0).formatted(.byteCount(style: .memory)) } ?? "Not reported", .info)
        add("Memory", "Free for This App Now", DeviceBudget.processLimit == nil ? "Not reported" : Int64(os_proc_available_memory()).formatted(.byteCount(style: .memory)), .info)
        add("Memory", "Address Space", DeviceBudget.addressSpace().map { Int64(clamping: $0).formatted(.byteCount(style: .memory)) } ?? "Not reported", .info)

        // Keys and authentication
        let keys = KeychainDeviceKeyStore(service: KeychainDeviceKeyStore.service + ".probe")
        let works = keys.canQueryKeychain()
        add("Security", "Keychain Query", works ? "Responding" : "Unavailable", works ? .available : .limited)
        add("Security", "Secure Enclave", SecureEnclave.isAvailable ? "Present" : "Not present", .info)
        let context = LAContext(); var error: NSError?
        if context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) {
            add("Security", "Biometrics", context.biometryType == .touchID ? "Touch ID" : "Face ID", .available)
        } else {
            add("Security", "Biometrics", error?.localizedDescription ?? "Unavailable", .unavailable)
        }
        add("Security", "Face ID Usage Text in Info.plist", info["NSFaceIDUsageDescription"] == nil ? "Missing" : "Present", info["NSFaceIDUsageDescription"] == nil ? .limited : .available)
        let available = UIApplication.shared.isProtectedDataAvailable
        add("Security", "Protected Data", available ? "Available" : "Currently locked", available ? .info : .limited)

        // Privacy permissions
        add("Permissions", "Camera", status(AVCaptureDevice.authorizationStatus(for: .video)), state(AVCaptureDevice.authorizationStatus(for: .video)))
        add("Permissions", "Microphone", status(AVCaptureDevice.authorizationStatus(for: .audio)), state(AVCaptureDevice.authorizationStatus(for: .audio)))
        let photos = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        add("Permissions", "Add to Photos", photos == .authorized ? "Allowed" : (photos == .notDetermined ? "Not asked yet" : "Not allowed"), photos == .authorized ? .available : (photos == .notDetermined ? .info : .unavailable))
        let notifications = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        add("Permissions", "Notifications", notifications == .authorized ? "Allowed" : (notifications == .notDetermined ? "Not asked yet" : "Not allowed"), notifications == .authorized ? .available : .info)
        for (key, name) in [("NSCameraUsageDescription", "Camera"), ("NSMicrophoneUsageDescription", "Microphone"), ("NSPhotoLibraryAddUsageDescription", "Photos"), ("NSLocalNetworkUsageDescription", "Local Network")] {
            add("Permissions", name + " Usage Text", info[key] == nil ? "Missing from the host Info.plist" : "Present", info[key] == nil ? .limited : .available)
        }

        // Background work and windows
        let modes = info["UIBackgroundModes"] as? [String] ?? []
        add("Background", "Background Audio", modes.contains("audio") ? "Declared" : "Not declared", modes.contains("audio") ? .available : .unavailable)
        let tasks = info["BGTaskSchedulerPermittedIdentifiers"] as? [String] ?? []
        add("Background", "Background Task Identifiers", tasks.isEmpty ? "None" : tasks.joined(separator: ", "), tasks.isEmpty ? .unavailable : .available)
        let keeper = BackgroundKeeper.shared
        add("Background", "Keeps Working After You Leave", keeper.summary, keeper.taskWorked || keeper.soundWorked ? .available : (keeper.enabled ? .info : .limited))
        if let refusal = keeper.refusal {
            add("Background", "System Task", refusal + (guest ? " In LiveContainer, open this app’s settings and turn on the fix for background task identifiers." : ""), .limited)
        }
        add("Background", "Silent Sound", BackgroundKeeper.soundAllowed ? "Allowed by the installed app" : "The installed app does not declare background audio", BackgroundKeeper.soundAllowed ? .available : .unavailable)
        add("Background", "Multiple Windows", UIApplication.shared.supportsMultipleScenes ? "Supported" : "Single window", UIApplication.shared.supportsMultipleScenes ? .available : .limited)
        let schemes = ["mailto:", "tel:", "maps:"].filter { UIApplication.shared.canOpenURL(URL(string: $0 + "x")!) }
        add("Background", "Opens Other Apps", schemes.isEmpty ? "None reported" : schemes.joined(separator: " "), schemes.isEmpty ? .limited : .available)
        add("Background", "Screen Capture Now", UIApplication.shared.connectedScenes.contains { ($0 as? UIWindowScene)?.traitCollection.sceneCaptureState == .active } ? "Recording or mirroring" : "None", .info)
        return checks
    }
    private static func status(_ value: AVAuthorizationStatus) -> String {
        switch value { case .authorized: return "Allowed"; case .notDetermined: return "Not asked yet"; case .denied: return "Denied"; case .restricted: return "Restricted"; @unknown default: return "Unknown" }
    }
    private static func state(_ value: AVAuthorizationStatus) -> CapabilityCheck.State {
        switch value { case .authorized: return .available; case .notDetermined: return .info; default: return .unavailable }
    }
    /// Plain text for the device checklist. Contains no paths, names or identifiers.
    static func report(_ checks: [CapabilityCheck]) -> String {
        var lines = ["File Manager capability report, " + Date().formatted(date: .abbreviated, time: .shortened),
                     "App " + AppVersion.text, ""]
        var group = ""
        for check in checks {
            if check.group != group { group = check.group; lines.append("## " + group) }
            lines.append("- " + check.name + ": " + check.value)
        }
        return lines.joined(separator: "\n")
    }
}

/// What this installation can use, by group, as text to copy.
struct DiagnosticsView: View {
    @EnvironmentObject private var model: AppModel
    @State private var checks: [CapabilityCheck] = []
    @State private var running = false
    var body: some View {
        SettingsForm("Device Capabilities") {
            if checks.isEmpty { Section { ForEach(0..<6, id: \.self) { _ in LabeledContent("Capability name", value: "Available").skeleton() } } }
            ForEach(groups, id: \.self) { group in
                Section(group) { ForEach(checks.filter { $0.group == group }) { check in row(check) } }
            }
            Section {
                Button { UIPasteboard.general.string = CapabilityProbe.report(checks); model.showToast("Report copied", symbol: "doc.on.doc.fill") } label: {
                    RowLabel("Copy Report", detail: "Plain text without names or paths.", symbol: "doc.on.doc")
                }
                .disabled(checks.isEmpty)
            } footer: {
                Text("Under LiveContainer, permissions, background modes, Face ID and the memory entitlements come from the host app, not from this one. “Active” means the installed app is signed with the entitlement; the sizes below it are what iPadOS allows right now. These checks show what this installation can actually use.")
            }
        }
        .motion(value: checks.isEmpty)
        .refreshable { await refresh() }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Run Again", systemImage: "arrow.clockwise") { Task { await refresh() } }.disabled(running)
            }
        }
        .task { await refresh() }
    }
    private func row(_ check: CapabilityCheck) -> some View {
        LabeledContent {
            Text(check.value).multilineTextAlignment(.trailing)
        } label: {
            Label { Text(check.name) } icon: { Image(systemName: symbol(check.state)).foregroundStyle(color(check.state)) }
        }
        .accessibilityElement(children: .combine)
    }
    private var groups: [String] { checks.reduce(into: [String]()) { if !$0.contains($1.group) { $0.append($1.group) } } }
    private func refresh() async {
        guard !running else { return }
        running = true; defer { running = false }
        checks = await CapabilityProbe.run()
    }
    private func symbol(_ state: CapabilityCheck.State) -> String {
        switch state { case .available: "checkmark.circle.fill"; case .limited: "exclamationmark.triangle.fill"; case .unavailable: "xmark.circle.fill"; case .info: "info.circle" }
    }
    private func color(_ state: CapabilityCheck.State) -> Color {
        switch state { case .available: Design.success; case .limited: Design.warning; case .unavailable: Design.danger; case .info: .secondary }
    }
}
