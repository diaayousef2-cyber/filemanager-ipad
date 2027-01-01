import SwiftUI
import FileManagerCore

/// How one download runs, chosen before it starts. What is left alone follows Download Settings.
struct DownloadChoices: Equatable {
    var begin = AddDownloadsModel.Begin.now
    var startAt = Date().addingTimeInterval(3_600)
    var priority = DownloadPriority.normal
    var speedLimit: Int64 = 0
    var connections: Int?
    var afterwards = DownloadAfterwards.nothing

    init() {}
    /// As a request already has it.
    init(_ request: DownloadRequest) {
        if let date = request.startAt { begin = .later; startAt = date } else if request.paused { begin = .held }
        priority = request.priority; speedLimit = request.speedLimit ?? 0; connections = request.connections; afterwards = request.afterwards
    }
    func apply(to request: inout DownloadRequest) {
        request.startAt = begin == .later ? startAt : nil; request.paused = begin == .held
        request.priority = priority; request.speedLimit = speedLimit == 0 ? nil : speedLimit
        request.connections = connections; request.afterwards = afterwards
    }
}

/// The rows for them, in the window that asks for the quality.
struct DownloadChoicesSection: View {
    @Binding var choices: DownloadChoices
    /// Connections as Download Settings have them.
    let usual: Int
    var live = false
    var body: some View {
        Section {
            if !live { ConnectionsStepper(value: choices.connections ?? usual) { choices.connections = $0 }.accessibilityIdentifier("streamOptions.connections") }
            Picker("Speed Limit", selection: $choices.speedLimit) {
                Text("None").tag(Int64(0))
                ForEach(DownloadSettings.limits, id: \.self) { Text(Format.rate(Double($0))).tag($0) }
            }
            .accessibilityIdentifier("streamOptions.speed")
            Picker("Priority", selection: $choices.priority) { ForEach(DownloadPriority.allCases.reversed()) { Text($0.title).tag($0) } }
                .accessibilityIdentifier("streamOptions.priority")
            if !live {
                Picker("Start", selection: $choices.begin) { ForEach(AddDownloadsModel.Begin.allCases) { Text($0.rawValue).tag($0) } }
                if choices.begin == .later { DatePicker("At", selection: $choices.startAt, in: Date()..., displayedComponents: [.date, .hourAndMinute]) }
                AfterwardsPicker(value: choices.afterwards) { choices.afterwards = $0 }
            }
        } header: { Text("This Download") }
        .motion(value: choices.begin)
    }
}
