import SwiftUI
import UIKit
import AVFoundation
import Photos
import UserNotifications
import LocalAuthentication
import CryptoKit
import os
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
        add("System", "Physical memory", ByteCountFormatter.string(fromByteCount: Int64(ProcessInfo.processInfo.physicalMemory), countStyle: .memory), .info)
        let available = os_proc_available_memory()
        add("System", "Memory this app may still use", available > 0 ? ByteCountFormatter.string(fromByteCount: Int64(available), countStyle: .memory) : "Not reported", available > 0 ? .info : .limited)
        add("System", "Thermal state", ["Nominal", "Fair", "Serious", "Critical"][min(3, ProcessInfo.processInfo.thermalState.rawValue)], .info)
        add("System", "Low Power Mode", ProcessInfo.processInfo.isLowPowerModeEnabled ? "On" : "Off", .info)
        let guest = Bundle.main.bundlePath.localizedCaseInsensitiveContains("LiveContainer") || ProcessInfo.processInfo.environment.keys.contains { $0.hasPrefix("LC_") }
        add("System", "Running as a LiveContainer guest", guest ? "Yes" : "Not detected", .info)

        // Keys and authentication
        let keys = KeychainDeviceKeyStore(service: KeychainDeviceKeyStore.service + ".probe")
        let works = keys.keychainWorks()
        add("Security", "Keychain (Face ID key, attempt counter)", works ? "Works" : "Unavailable", works ? .available : .limited)
        add("Security", "Secure Enclave", SecureEnclave.isAvailable ? "Present" : "Not present", .info)
        let context = LAContext(); var error: NSError?
        if context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) {
            add("Security", "Biometrics", context.biometryType == .touchID ? "Touch ID" : "Face ID", .available)
        } else {
            add("Security", "Biometrics", error?.localizedDescription ?? "Unavailable", .unavailable)
        }
        add("Security", "Face ID usage text in Info.plist", info["NSFaceIDUsageDescription"] == nil ? "Missing" : "Present", info["NSFaceIDUsageDescription"] == nil ? .limited : .available)
        let protected = probeFileProtection()
        add("Security", "Complete file protection", protected ? "Applied" : "Not applied", protected ? .available : .limited)

        // Privacy permissions
        add("Permissions", "Camera", status(AVCaptureDevice.authorizationStatus(for: .video)), state(AVCaptureDevice.authorizationStatus(for: .video)))
        add("Permissions", "Microphone", status(AVCaptureDevice.authorizationStatus(for: .audio)), state(AVCaptureDevice.authorizationStatus(for: .audio)))
        let photos = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        add("Permissions", "Add to Photos", photos == .authorized ? "Allowed" : (photos == .notDetermined ? "Not asked yet" : "Not allowed"), photos == .authorized ? .available : (photos == .notDetermined ? .info : .unavailable))
        let notifications = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        add("Permissions", "Notifications", notifications == .authorized ? "Allowed" : (notifications == .notDetermined ? "Not asked yet" : "Not allowed"), notifications == .authorized ? .available : .info)
        for (key, name) in [("NSCameraUsageDescription", "Camera"), ("NSMicrophoneUsageDescription", "Microphone"), ("NSPhotoLibraryAddUsageDescription", "Photos"), ("NSLocalNetworkUsageDescription", "Local network")] {
            add("Permissions", name + " usage text", info[key] == nil ? "Missing from the host Info.plist" : "Present", info[key] == nil ? .limited : .available)
        }

        // Background work and windows
        let modes = info["UIBackgroundModes"] as? [String] ?? []
        add("Background", "Background audio", modes.contains("audio") ? "Declared" : "Not declared", modes.contains("audio") ? .available : .unavailable)
        let tasks = info["BGTaskSchedulerPermittedIdentifiers"] as? [String] ?? []
        add("Background", "Background task identifiers", tasks.isEmpty ? "None" : tasks.joined(separator: ", "), tasks.isEmpty ? .unavailable : .available)
        add("Background", "Multiple windows", UIApplication.shared.supportsMultipleScenes ? "Supported" : "Single window", UIApplication.shared.supportsMultipleScenes ? .available : .limited)
        let schemes = ["mailto:", "tel:", "maps:"].filter { UIApplication.shared.canOpenURL(URL(string: $0 + "x")!) }
        add("Background", "Opens other apps", schemes.isEmpty ? "None reported" : schemes.joined(separator: " "), schemes.isEmpty ? .limited : .available)
        add("Background", "Screen capture now", UIApplication.shared.connectedScenes.contains { ($0 as? UIWindowScene)?.traitCollection.sceneCaptureState == .active } ? "Recording or mirroring" : "None", .info)
        return checks
    }
    private static func status(_ value: AVAuthorizationStatus) -> String {
        switch value { case .authorized: return "Allowed"; case .notDetermined: return "Not asked yet"; case .denied: return "Denied"; case .restricted: return "Restricted"; @unknown default: return "Unknown" }
    }
    private static func state(_ value: AVAuthorizationStatus) -> CapabilityCheck.State {
        switch value { case .authorized: return .available; case .notDetermined: return .info; default: return .unavailable }
    }
    private static func probeFileProtection() -> Bool {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("protection-probe-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        guard (try? Data([1]).write(to: url, options: .completeFileProtection)) != nil,
              let value = try? FileManager.default.attributesOfItem(atPath: url.path)[.protectionKey] as? FileProtectionType else { return false }
        return value == .complete
    }
    /// Plain text for the device checklist. Contains no paths, names or identifiers.
    static func report(_ checks: [CapabilityCheck]) -> String {
        var lines = ["File Manager capability report, " + Date().formatted(date: .abbreviated, time: .shortened),
                     "App " + (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"), ""]
        var group = ""
        for check in checks {
            if check.group != group { group = check.group; lines.append("## " + group) }
            lines.append("- " + check.name + ": " + check.value)
        }
        return lines.joined(separator: "\n")
    }
}

struct DiagnosticsView: View {
    @State private var checks: [CapabilityCheck] = []
    @State private var running = false
    @State private var copied = false
    var body: some View {
        List {
            if checks.isEmpty && running { HStack { ProgressView(); Text("Checking…").foregroundStyle(.secondary) } }
            ForEach(groups, id: \.self) { group in
                Section(group) {
                    ForEach(checks.filter { $0.group == group }) { check in
                        LabeledContent {
                            Text(check.value).multilineTextAlignment(.trailing)
                        } label: {
                            Label { Text(check.name) } icon: { Image(systemName: symbol(check.state)).foregroundStyle(color(check.state)) }
                        }
                    }
                }
            }
            Section {
                Text("Under LiveContainer, permissions, background modes and Face ID come from the host app's settings. These checks show what this installation can actually use.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Device Capabilities")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button(copied ? "Copied" : "Copy Report", systemImage: "doc.on.doc") {
                    UIPasteboard.general.string = CapabilityProbe.report(checks); copied = true
                }.disabled(checks.isEmpty)
                Button("Run Again", systemImage: "arrow.clockwise") { Task { await refresh() } }.disabled(running)
            }
        }
        .task { await refresh() }
    }
    private var groups: [String] { checks.reduce(into: [String]()) { if !$0.contains($1.group) { $0.append($1.group) } } }
    private func refresh() async { running = true; copied = false; checks = await CapabilityProbe.run(); running = false }
    private func symbol(_ state: CapabilityCheck.State) -> String {
        switch state { case .available: return "checkmark.circle.fill"; case .limited: return "exclamationmark.triangle.fill"; case .unavailable: return "xmark.circle.fill"; case .info: return "info.circle" }
    }
    private func color(_ state: CapabilityCheck.State) -> Color {
        switch state { case .available: return .green; case .limited: return .orange; case .unavailable: return .red; case .info: return .secondary }
    }
}
