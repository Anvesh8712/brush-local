import SwiftUI

@main
struct BrushLocalApp: App {
    var body: some Scene {
        WindowGroup { BrushHome() }
    }
}

struct BrushHome: View {
    @StateObject private var hum = HumConnection()
    @StateObject private var guide = GuidedSession()
    @State private var showingGuide = false
    @State private var preparingGuide = false
    @State private var handledMotorStart = false
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("brushSessions") private var storedSessions = Data()
    @State private var started: Date?
    @State private var firstSample: Date?
    @State private var lastSample: Date?
    @State private var updatedAt = Date.distantPast
    @State private var error: String?

    private var sessions: [BrushSession] {
        (try? JSONDecoder().decode([BrushSession].self, from: storedSessions)) ?? []
    }

    private var streak: Int {
        let calendar = Calendar.current
        let byDay = Dictionary(grouping: sessions) { calendar.startOfDay(for: $0.date) }
        var day = calendar.startOfDay(for: .now)
        if (byDay[day]?.count ?? 0) < 2 {
            day = calendar.date(byAdding: .day, value: -1, to: day) ?? day
        }
        var result = 0
        while (byDay[day]?.count ?? 0) >= 2 {
            result += 1
            guard let previous = calendar.date(byAdding: .day, value: -1, to: day) else { break }
            day = previous
        }
        return result
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Your brush") {
                    Label(hum.status, systemImage: hum.ready ? "checkmark.circle" : "wave.3.right")
                    if let error { Text(error).foregroundStyle(.secondary) }
                    if hum.ready {
                        if started == nil {
                            Button("Start guided brushing") { startGuided() }.disabled(preparingGuide)
                            Button("Start recording") { start() }.disabled(preparingGuide)
                            if preparingGuide { ProgressView("Reading brush calibration") }
                        } else {
                            if let firstSample {
                                Text(firstSample, style: .timer).monospacedDigit()
                                LabeledContent("Motion data", value: "Receiving")
                            } else {
                                Text("Waiting for motion data…")
                            }
                            Button("End session") { finish(sendStop: true) }
                        }
                        if started == nil {
                            Button("Disconnect", action: hum.cancelConnection)
                        }
                    } else if hum.connecting {
                        Button("Cancel", action: hum.cancelConnection)
                    } else {
                        Button("Connect Hum Electric", action: hum.connect)
                    }
                }
                Section("Brushing history") {
                    LabeledContent("Twice-daily streak", value: "\(streak) days")
                    if sessions.isEmpty {
                        Text("Your recorded sessions will appear here.").foregroundStyle(.secondary)
                    }
                    ForEach(sessions) { session in
                        LabeledContent {
                            Text(Duration.seconds(session.duration).formatted(.time(pattern: .minuteSecond)))
                                .monospacedDigit()
                        } label: {
                            VStack(alignment: .leading) {
                                Text(session.date.formatted(date: .abbreviated, time: .shortened))
                                if let coverage = session.coverage {
                                    Text("Guided coverage \(coverage.formatted(.percent.precision(.fractionLength(0))))")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Brush Local")
        }
        .fullScreenCover(isPresented: $showingGuide) {
            GuidedBrushingView(guide: guide) { finish(sendStop: true) }
                .interactiveDismissDisabled()
        }
        .onAppear {
            hum.onMotion = { packet in
                if showingGuide {
                    guide.add(packet)
                    if guide.status == .completed { hum.stream(false) }
                }
                let now = Date()
                if firstSample == nil { firstSample = now }
                if now.timeIntervalSince(updatedAt) >= 0.25 {
                    lastSample = now
                    updatedAt = now
                }
            }
            hum.onStreamEnd = { finish(sendStop: false) }
            hum.setForeground(scenePhase == .active)
        }
        .onChange(of: hum.motorRunning) { _, running in
            if showingGuide {
                guide.setMotorPaused(!running)
            }
            if running {
                autoStartGuide()
            } else {
                handledMotorStart = false
            }
        }
        .onChange(of: hum.ready) { _, ready in
            if ready { autoStartGuide() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                hum.setForeground(true)
                autoStartGuide()
            } else if phase == .background {
                preparingGuide = false
                finish(sendStop: true)
                hum.setForeground(false)
            }
        }
    }

    private func autoStartGuide() {
        guard scenePhase == .active, hum.ready, hum.motorRunning, !handledMotorStart else { return }
        handledMotorStart = true
        guard started == nil, !preparingGuide else { return }
        startGuided(automatically: true)
    }

    private func startGuided(automatically: Bool = false) {
        guard let url = Bundle.main.url(forResource: "HumZones", withExtension: "json", subdirectory: "GuideAssets"),
              let data = try? Data(contentsOf: url),
              let model = try? JSONDecoder().decode(HumZoneModel.self, from: data) else {
            error = "The guided zone model could not be loaded."
            return
        }
        error = nil
        preparingGuide = true
        hum.prepareGuidance { calibration in
            guard preparingGuide else { return }
            preparingGuide = false
            guard scenePhase == .active, !automatically || hum.motorRunning else { return }
            guard let calibration else {
                error = "Could not read brush calibration. Reconnect and try again."
                return
            }
            guide.start(calibration: calibration, model: model)
            showingGuide = true
            start()
        }
    }

    private func start() {
        error = nil
        started = .now
        updatedAt = .distantPast
        hum.stream(true)
    }

    private func finish(sendStop: Bool) {
        guard let started else { return }
        let coverage = showingGuide ? guide.coverage : nil
        defer {
            showingGuide = false
            self.started = nil
            firstSample = nil
            lastSample = nil
        }
        if sendStop { hum.stream(false) }
        guard let firstSample, let lastSample else {
            error = "No motion data was received. The session was skipped."
            return
        }
        var history = sessions
        history.insert(BrushSession(date: started, duration: lastSample.timeIntervalSince(firstSample), coverage: coverage), at: 0)
        do {
            storedSessions = try JSONEncoder().encode(history)
        } catch {
            self.error = "Could not save the session."
        }
    }
}
