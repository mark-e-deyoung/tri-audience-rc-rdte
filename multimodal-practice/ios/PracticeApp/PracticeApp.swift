import SwiftUI

enum PracticeAction: String, CaseIterable {
    case open, describe, next, magnify, pause, resume, stop
    var label: String {
        switch self {
        case .open: return "Open practice"
        case .describe: return "Read screen"
        case .next: return "Next item"
        case .magnify: return "Make text bigger"
        case .pause: return "Pause"
        case .resume: return "Resume"
        case .stop: return "Stop"
        }
    }
}

enum PracticeStage: String {
    case ready, active, paused, stopped
}

struct PracticeState {
    var stage: PracticeStage = .ready
    var position = 0
    var enlarged = false
    var descriptionRequested = false
    var last = "Ready"

    // Intentionally inert; no external app, network request, account or device control.
    mutating func apply(_ action: PracticeAction) {
        if stage == .stopped {
            last = "Stopped"
            return
        }
        if action == .stop {
            stage = .stopped
            last = "Stopped"
            return
        }
        if stage == .paused && action != .resume {
            last = "Paused"
            return
        }
        switch action {
        case .open:
            stage = .active
            last = "Practice opened"
        case .describe:
            descriptionRequested = true
            last = "Read screen"
        case .next:
            guard stage == .active else { last = "Open practice first"; return }
            position += 1
            last = "Next item"
        case .magnify:
            enlarged = true
            last = "Text enlarged"
        case .pause:
            guard stage == .active else { last = "Open practice first"; return }
            stage = .paused
            last = "Paused"
        case .resume:
            guard stage == .paused else { last = "Not paused"; return }
            stage = .active
            last = "Resumed"
        case .stop: break
        }
    }

    // A fabricated input is never speech recognition or a person's approval.
    mutating func applyFixtureTranscript(_ transcript: String) {
        guard let action = PracticeAction.allCases.first(where: { $0.label == transcript }) else {
            last = "Unknown fixture"
            return
        }
        apply(action)
    }

    var report: String {
        "\(stage.rawValue) | item \(position) | text \(enlarged ? "large" : "normal") | read \(descriptionRequested ? "yes" : "no")"
    }
}

@main
struct PracticeApp: App {
    var body: some Scene {
        WindowGroup { PracticeView() }
    }
}

struct PracticeView: View {
    @State private var model = PracticeState()
    @State private var fixtureMode = false

    private func actionButton(_ action: PracticeAction, alwaysDirect: Bool = false) -> some View {
        Button {
            if fixtureMode && !alwaysDirect {
                model.applyFixtureTranscript(action.label)
            } else {
                model.apply(action)
            }
        } label: {
            Text(action.label)
                .font(model.enlarged ? .title3 : .body)
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.borderedProminent)
        .accessibilityIdentifier("action-" + action.rawValue)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Accessible practice")
                .font(.title2.bold())
                .accessibilityAddTraits(.isHeader)
            Text(model.report)
                .font(.headline)
                .accessibilityIdentifier("state-report")
            Text(model.last)
                .font(.body)
                .accessibilityIdentifier("last-result")
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Button {
                        fixtureMode.toggle()
                    } label: {
                        Text(fixtureMode ? "Switch to touch" : "Switch to sample transcript")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("switch-input")
                    Text(fixtureMode ? "Sample transcript (not spoken input)" : "Touch input")
                        .font(.caption)
                        .accessibilityIdentifier("input-mode")
                    ForEach([PracticeAction.open, .describe, .next, .magnify], id: \.self) { action in
                        actionButton(action)
                    }
                    Button("New sample") {
                        model = PracticeState()
                        fixtureMode = false
                    }
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("reset-sample")
                }
            }
            // Direct safety controls remain visible, even outside the scrolling content.
            HStack(spacing: 8) {
                actionButton(.pause, alwaysDirect: true)
                actionButton(.resume, alwaysDirect: true)
                actionButton(.stop, alwaysDirect: true)
            }
        }
        .padding()
    }
}
