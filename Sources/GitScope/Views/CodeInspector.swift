import SwiftUI
import GitScopeCore

/// A file (optionally a line) to inspect, with the findings and eligible commits for that file.
struct LegacyCodeLocation {
    let path: String
    let line: Int?
    let module: String?
    let findings: [LegacyFinding]
    let commits: [Commit]
    let firstSeen: Date?
    let lastChanged: Date?
    init(path: String, line: Int?, metrics: RepositoryMetrics) {
        self.path = path; self.line = line
        let findings = metrics.legacy.findings.filter { $0.path == path }.sorted { ($0.line ?? 0) < ($1.line ?? 0) }
        self.findings = findings
        commits = metrics.hotspots.first { $0.path == path }?.commits ?? findings.first?.commits ?? []
        module = findings.first?.module ?? metrics.structure.modules.filter { $0.root.isEmpty || path.hasPrefix($0.root + "/") }.max { $0.root.count < $1.root.count }?.name
        firstSeen = findings.first?.firstSeen; lastChanged = findings.first?.lastChanged
    }
}

struct CodeLocation: Identifiable {
    enum Evidence {
        case legacy(LegacyCodeLocation)
        case quality(SourceQualityFinding)
    }

    let id = UUID()
    let evidence: Evidence

    init(path: String, line: Int?, metrics: RepositoryMetrics) {
        evidence = .legacy(LegacyCodeLocation(path: path, line: line, metrics: metrics))
    }

    init(finding: SourceQualityFinding) {
        evidence = .quality(finding)
    }

    var path: String {
        switch evidence {
        case .legacy(let location): location.path
        case .quality(let finding): finding.path
        }
    }

    var line: Int? {
        switch evidence {
        case .legacy(let location): location.line
        case .quality(let finding): finding.startLine
        }
    }

    func highlights(line: Int) -> Bool {
        if case .quality(let finding) = evidence { return finding.highlights(line: line) }
        return false
    }
}

extension LegacySignalKind {
    var color: Color {
        switch self {
        case .deprecatedAPI: return .red
        case .removedDependency: return .pink
        case .changingAfterMigration: return .orange
        case .notRevisitedAfterUpgrade: return .yellow
        case .deprecationMarker: return .purple
        case .legacyMarker: return .indigo
        case .legacyPath: return .blue
        case .fileAge: return .gray
        }
    }
    var icon: String {
        switch self {
        case .deprecatedAPI: return "exclamationmark.octagon"
        case .removedDependency: return "shippingbox"
        case .changingAfterMigration: return "arrow.triangle.2.circlepath"
        case .notRevisitedAfterUpgrade: return "clock.arrow.circlepath"
        case .deprecationMarker: return "tag"
        case .legacyMarker: return "text.bubble"
        case .legacyPath: return "folder"
        case .fileAge: return "hourglass"
        }
    }
}

struct SignalBadge: View {
    let kind: LegacySignalKind
    var body: some View {
        Label(kind.rawValue, systemImage: kind.icon)
            .font(.caption.weight(.medium))
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(kind.color.opacity(0.16), in: Capsule())
            .foregroundStyle(kind.color)
    }
}

/// Each signal with its concrete evidence text.
struct SignalList: View {
    let signals: [LegacySignal]
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(signals, id: \.self) { signal in
                VStack(alignment: .leading, spacing: 4) {
                    SignalBadge(kind: signal.kind)
                    Text(signal.detail).font(.callout).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
            }
        }
    }
}

struct CommitRow: View {
    let commit: Commit
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(commit.subject).fontWeight(.medium).lineLimit(2)
            Text("\(String(commit.id.prefix(10))) · \(commit.author) <\(commit.email)> · \(commit.date.formatted(date: .abbreviated, time: .shortened))")
                .font(.caption).foregroundStyle(.secondary)
        }.padding(.vertical, 4).textSelection(.enabled)
    }
}

/// Evidence and source context for the selected finding at the pinned revision.
struct CodeInspector: View {
    let location: CodeLocation
    let model: RepositoryViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var focus: Int?
    @State private var context: CodeContext?
    @State private var loadError: String?
    @State private var loading = false
    @State private var wrapLines = true

    init(location: CodeLocation, model: RepositoryViewModel) {
        self.location = location; self.model = model
        _focus = State(initialValue: location.line)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                switch location.evidence {
                case .legacy: Text("Legacy Evidence").font(.title2.bold())
                case .quality: Text("Code Quality Evidence").font(.title2.bold())
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text(location.path + (focus.map { ":\($0)" } ?? "")).font(.system(.body, design: .monospaced)).textSelection(.enabled)
            HStack(alignment: .top, spacing: 20) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        switch location.evidence {
                        case .legacy(let legacy):
                            Text(facts(legacy)).font(.caption).foregroundStyle(.secondary)
                            findingsSection(legacy)
                            commitsSection(legacy)
                        case .quality(let finding):
                            qualitySection(finding)
                            if let key = model.reviewKey(for: finding) {
                                FindingReviewEditor(key: key, finding: finding, model: model)
                            }
                            if let commits = model.metrics?.hotspots.first(where: { $0.path == finding.path })?.commits {
                                DisclosureGroup("Git History · \(commits.count) commits") {
                                    ForEach(commits.prefix(100)) { CommitRow(commit: $0) }
                                    if commits.count > 100 { Text("Showing the 100 most recent eligible commits.").font(.caption) }
                                }
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(width: 360)
                Divider()
                codeSection.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .padding(24).frame(minWidth: 1080, minHeight: 640)
        .task(id: focus) { await load() }
    }

    private func facts(_ location: LegacyCodeLocation) -> String {
        var parts: [String] = []
        if let module = location.module { parts.append("Module " + module) }
        if let first = location.firstSeen { parts.append("first recorded " + first.formatted(date: .abbreviated, time: .omitted)) }
        if let last = location.lastChanged { parts.append("last changed " + last.formatted(date: .abbreviated, time: .omitted)) }
        parts.append("\(location.commits.count) eligible commits")
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private func findingsSection(_ location: LegacyCodeLocation) -> some View {
        Text("Legacy findings in this file").font(.headline)
        if location.findings.isEmpty {
            Text("No legacy signals were found in this file with the current rules and filters.").font(.callout).foregroundStyle(.secondary)
        }
        ForEach(location.findings) { finding in
            Button { focus = finding.line } label: {
                VStack(alignment: .leading, spacing: 6) {
                    Text(finding.line.map { "Line \($0)" } ?? "Whole file").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    SignalList(signals: finding.signals)
                }
                .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .background(finding.line == focus && focus != nil ? Color.accentColor.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
            }.buttonStyle(.plain)
        }
    }

    @ViewBuilder private func commitsSection(_ location: LegacyCodeLocation) -> some View {
        Text("Commits that changed this file").font(.headline)
        if location.commits.isEmpty { Text("No eligible commits under the current shared filters.").font(.callout).foregroundStyle(.secondary) }
        ForEach(location.commits.prefix(100)) { commit in
            CommitRow(commit: commit)
            Divider()
        }
        if location.commits.count > 100 { Text("Showing the 100 most recent of \(location.commits.count).").font(.caption).foregroundStyle(.secondary) }
    }

    @ViewBuilder private func qualitySection(_ finding: SourceQualityFinding) -> some View {
        Text(finding.rule.rawValue).font(.headline)
        VStack(alignment: .leading, spacing: 6) {
            Text(finding.declarationName).font(.body.monospaced())
            if let evidence = finding.rule.designEvidence {
                Text(evidence.rawValue).font(.caption.weight(.semibold))
            }
            if finding.rule == .interfaceSegregation {
                Text("Requirements used \(finding.measuredValue) of \(finding.threshold)")
            } else {
                Text("Measured \(finding.measuredValue) · Threshold \(finding.threshold) · \(finding.importance.rawValue)")
            }
            Button("Lines \(finding.startLine)–\(finding.endLine)") { focus = finding.startLine }
                .buttonStyle(.link)
            Text(finding.evidence)
        }.textSelection(.enabled)
        if finding.rule == .complexity {
            Text("Counted decision points").font(.headline)
            Text("Complexity starts at 1. Each listed point adds 1. Switch branches are counted at their case labels.")
                .font(.caption).foregroundStyle(.secondary)
        } else if !finding.points.isEmpty {
            Text("Source evidence").font(.headline)
        }
        ForEach(finding.points) { point in
            Button("Line \(point.line) · \(point.construct)") { focus = point.line }
                .font(.callout.monospaced())
                .buttonStyle(.link)
        }
        if let guidance = finding.rule.reviewGuidance {
            Text("Why it matters").font(.headline)
            Text(guidance.risk)
            Text("When it may be acceptable").font(.headline)
            Text(guidance.acceptableWhen)
            Text("Confidence and limits").font(.headline)
            Text(guidance.confidence).fontWeight(.medium)
            Text(guidance.limitation)
        }
        Text("Refactoring recommendation").font(.headline)
        Text(finding.recommendation).textSelection(.enabled)
    }

    @ViewBuilder private var codeSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(focus == nil ? "Source at the selected revision" : "Source around the finding").font(.headline)
                Spacer()
                Toggle("Wrap lines", isOn: $wrapLines).toggleStyle(.checkbox)
            }
            if loading && context == nil { ProgressView().controlSize(.small) }
            if let loadError {
                Label("The file could not be read at this revision: \(loadError)", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            if let context {
                if let blame = context.blame {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Line \(focus ?? 0) was last changed by").font(.caption).foregroundStyle(.secondary)
                        Text(blame.summary).fontWeight(.medium)
                        Text("\(String(blame.commit.prefix(10))) · \(blame.author) <\(blame.email)> · \(blame.date.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8)).textSelection(.enabled)
                }
                ScrollView(wrapLines ? .vertical : [.vertical, .horizontal]) {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(context.lines, id: \.line) { line in
                            HStack(alignment: .top, spacing: 12) {
                                Text("\(line.line)").monospacedDigit().foregroundStyle(.secondary).frame(width: 52, alignment: .trailing)
                                Text(line.text.isEmpty ? " " : line.text)
                                    .fixedSize(horizontal: !wrapLines, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .font(.system(.callout, design: .monospaced))
                            .padding(.vertical, 2).padding(.trailing, 12)
                            .background(highlight(for: line.line))
                        }
                    }.textSelection(.enabled).padding(8)
                }
                .background(.background, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(.quaternary))
            }
        }
    }

    private func highlight(for line: Int) -> Color {
        if line == focus { return .orange.opacity(0.25) }
        if location.highlights(line: line) { return .teal.opacity(0.17) }
        return .clear
    }

    private func load() async {
        let requestedLine = focus
        loading = true
        loadError = nil
        context = nil
        do {
            let result = try await model.context(path: location.path, line: requestedLine)
            guard !Task.isCancelled, focus == requestedLine else { return }
            context = result
        } catch {
            guard !Task.isCancelled, focus == requestedLine else { return }
            loadError = error.localizedDescription
        }
        loading = false
    }
}


private struct FindingReviewEditor: View {
    let key: FindingReviewKey
    let finding: SourceQualityFinding
    let model: RepositoryViewModel
    @State private var status: FindingReviewStatus
    @State private var comment: String
    @State private var saving = false
    @State private var feedback: String?
    @State private var showHistory = false

    init(key: FindingReviewKey, finding: SourceQualityFinding, model: RepositoryViewModel) {
        self.key = key
        self.finding = finding
        self.model = model
        _status = State(initialValue: model.qualityReviews[key]?.status ?? .notReviewed)
        _comment = State(initialValue: model.qualityReviews[key]?.comment ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Review Decision").font(.headline)
            Picker("Review Status", selection: $status) {
                ForEach(FindingReviewStatus.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Text("Review Comment (optional)").font(.caption)
            TextEditor(text: $comment)
                .font(.body)
                .frame(minHeight: 70)
                .accessibilityLabel("Review Comment")
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(.quaternary))
            Button(saving ? "Saving…" : "Save Review") {
                let newStatus = status
                let newComment = comment
                saving = true
                feedback = nil
                Task {
                    defer { saving = false }
                    do {
                        try await model.saveReview(key: key, finding: finding, status: newStatus, comment: newComment)
                        feedback = "Review saved."
                    } catch {
                        feedback = "Review could not be saved. \(error.localizedDescription)"
                    }
                }
            }.buttonStyle(.borderedProminent)
            Button("Decision History") { showHistory = true }.buttonStyle(.link)
            if let feedback { Text(feedback).font(.caption) }
        }
        .disabled(saving)
        .sheet(isPresented: $showHistory) {
            FindingReviewHistoryView(root: URL(fileURLWithPath: key.repository, isDirectory: true),
                                     model: model, matching: key)
        }
    }
}

struct FindingReviewHistoryView: View {
    let root: URL
    let model: RepositoryViewModel
    var matching: FindingReviewKey? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var reviews: [FindingReview] = []
    @State private var loaded = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Review History").font(.title2.bold())
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text(root.lastPathComponent).foregroundStyle(.secondary)
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle")
            } else if !loaded {
                ProgressView()
            } else if reviews.isEmpty {
                Text(matching == nil ? "No review decisions have been saved for this repository."
                     : "No review decisions have been saved for this finding.")
            } else {
                List(reviews.indices, id: \.self) { index in
                    let entry = reviews[index]
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.key.rule.rawValue + " · " + entry.status.title).font(.headline)
                        Text("\(entry.key.path):\(entry.startLine) · \(entry.declaration)").font(.callout.monospaced())
                        Text("\(entry.key.revision) · \(entry.date.formatted())")
                            .font(.caption).foregroundStyle(.secondary)
                        if let comment = entry.comment { Text(comment) }
                    }.padding(.vertical, 4).textSelection(.enabled)
                }
            }
        }
        .padding(24).frame(minWidth: 760, minHeight: 440)
        .task {
            do {
                let history = try await model.reviewHistory(root: root)
                reviews = history.filter { entry in
                    guard let matching else { return true }
                    return entry.key.rule == matching.rule && entry.key.path == matching.path
                        && entry.key.element == matching.element
                }
            } catch { errorMessage = error.localizedDescription }
            loaded = true
        }
    }
}
