import SwiftUI
import os
import SwiftData
import UniformTypeIdentifiers

#if os(macOS)
import AppKit

/// Browse recorded meetings, read and correct them, and export.
///
/// A list and a page. Everything about one meeting is on its page, top to bottom:
/// who spoke, the summary, the transcript, and playback along the bottom. New
/// Meeting, Import and Delete are in the toolbar above the list they act on.
///
/// Deleting works as it does in Voice Memos and Notes. A swipe, the Delete key, the
/// toolbar or a right-click removes a meeting at once, with no dialog, into Recently
/// Deleted at the foot of the list, and ⌘Z brings it back.
struct MeetingsView: View {
    @Environment(MeetingRecorder.self) private var recorder
    @Environment(TranscriptionEngine.self) private var engine
    @Environment(AppSettings.self) private var settings
    @Environment(\.modelContext) private var modelContext
    @Environment(\.undoManager) private var undoManager

    @Query(sort: \Meeting.startedAt, order: .reverse) private var meetings: [Meeting]

    @State private var selection: Set<Meeting> = []
    @State private var searchText = ""
    /// Whether the list is showing Recently Deleted in place of the meetings.
    @State private var showsDeleted = false
    /// The deleted meetings waiting on the confirmation to erase them for good.
    @State private var pendingErase: [Meeting] = []
    /// Why the last start failed, until the user dismisses it.
    @State private var startError: String?
    @State private var importer = MeetingImporter()
    @State private var isDropTargeted = false

    /// Whether the list has the keyboard.
    ///
    /// Given to it when the window opens and whenever a meeting is picked. Left to
    /// the system, the keyboard stayed on the first toolbar button, and a click on a
    /// row did not move it: the Delete key went to that button, which did nothing
    /// with it, and the button wore a focus ring the whole time.
    @FocusState private var listHasKeyboard: Bool

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                // Losing a meeting the user believed was saved is the worst outcome
                // here, so a store that is not writing to disk says so up front.
                if !MeetingStoreStatus.shared.isPersistent {
                    Label(
                        "Meetings are not being saved to disk and will be lost when you quit.",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.caption)
                    .foregroundStyle(.white)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.red)
                    .help(MeetingStoreStatus.shared.failureReason ?? "")
                }

                if showsDeleted {
                    deletedList
                } else {
                    sidebar
                }
            }
            .navigationSplitViewColumnWidth(min: 260, ideal: 300, max: 400)
            .toolbar { listToolbar }
        } detail: {
            detail
        }
        .navigationTitle(showsDeleted ? "Recently Deleted" : "Meetings")
        .frame(minWidth: 760, minHeight: 480)
        // Erasing is the one delete that cannot be taken back, so it is the one
        // that asks.
        .confirmationDialog(
            pendingErase.count == 1
                ? "Delete \u{201C}\(pendingErase.first?.title ?? "")\u{201D} now?"
                : "Delete \(pendingErase.count) meetings now?",
            isPresented: Binding(
                get: { !pendingErase.isEmpty },
                set: { if !$0 { pendingErase = [] } }
            ),
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) { erase(pendingErase) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(pendingErase.count == 1
                 ? "Its transcript, summary and recording will be erased. This can\u{2019}t be undone."
                 : "Their transcripts, summaries and recordings will be erased. This can\u{2019}t be undone.")
        }
        .alert(
            "Couldn\u{2019}t Start Meeting",
            isPresented: Binding(
                get: { startError != nil },
                set: { if !$0 { startError = nil } }
            ),
            presenting: startError
        ) { _ in
            Button("OK") {}
        } message: { message in
            Text(message)
        }
        .alert(
            "Import",
            isPresented: Binding(
                get: { importer.lastError != nil },
                set: { if !$0 { importer.lastError = nil } }
            ),
            presenting: importer.lastError
        ) { _ in
            Button("OK") {}
        } message: { message in
            Text(message)
        }
        .task {
            // A meeting whose thirty days ran out while the window was closed.
            MeetingTrash.eraseExpired(in: modelContext)
            // Meetings still titled by their date or by a file's name.
            await recorder.writeMissingTitles(in: modelContext)
        }
        .onAppear {
            listHasKeyboard = true
        }
        .onChange(of: recorder.activeMeeting, initial: true) { _, meeting in
            // Follow the meeting being recorded, so its page is the one on screen.
            // From the start as well: a window opened mid-meeting showed it without
            // selecting it, and lost it from view the moment it stopped.
            if let meeting {
                showsDeleted = false
                selection = [meeting]
            }
        }
        .onChange(of: recorder.state) { old, new in
            // A start that fails goes from preparing straight back to idle, with the
            // reason only in the recorder's error. On the page, that read as the
            // selected meeting's error, and with none selected it was not shown at all.
            if old == .preparing, new == .idle, let error = recorder.lastError {
                startError = error
                recorder.clearError()
            }
        }
        .onChange(of: selection) { _, _ in
            listHasKeyboard = true
            // The recorder's error belongs to the meeting it happened in. Once the user
            // picks another, it would only mislead there. A running meeting keeps its
            // error, since its live page and the pill still need it.
            if recorder.state == .idle {
                recorder.clearError()
            }
        }
        .onChange(of: deletedMeetings.isEmpty) { _, isEmpty in
            // The last one recovered or erased: nothing is left to show there.
            if isEmpty { showsDeleted = false }
        }
    }

    // MARK: - Detail

    @ViewBuilder
    private var detail: some View {
        if selection.count > 1 {
            ContentUnavailableView(
                "\(selection.count) Meetings Selected",
                systemImage: "square.stack"
            )
        } else if let meeting = selection.first, showsDeleted {
            DeletedMeetingPage(
                meeting: meeting,
                daysLeft: meeting.daysUntilErased(),
                recover: { recover([meeting]) },
                erase: { pendingErase = [meeting] }
            )
        } else if let meeting = selection.first {
            // A new view per meeting, so what it holds starts fresh with each one: the
            // player, which opens the recording as the page appears, and any export
            // failure in progress.
            MeetingPageView(meeting: meeting, find: searchText.trimmingCharacters(in: .whitespaces))
                .id(meeting.persistentModelID)
        } else if recorder.state == .preparing {
            // The new meeting joins the list only once it records, so this is what
            // says the click was heard. It said "No Meeting Selected" for the seconds
            // the speaker models take to load.
            ProgressView("Preparing…")
        } else if showsDeleted {
            ContentUnavailableView(
                "Recently Deleted",
                systemImage: "trash",
                description: Text("Deleted meetings are kept here for \(MeetingTrash.daysKept) days.")
            )
        } else {
            ContentUnavailableView {
                Label("No Meeting Selected", systemImage: "waveform")
            } description: {
                Text("Start a meeting, import a recording, or pick one from the list.")
            } actions: {
                if recorder.state == .idle {
                    Button("New Meeting") { startMeeting() }
                        .buttonStyle(.borderedProminent)
                        .disabled(engine.isBusy)
                }
            }
        }
    }

    // MARK: - List Toolbar

    /// New Meeting, Import and Delete, in the toolbar above the list, as Notes has
    /// them. As icons, so that all three fit there: with a title on one of them the
    /// toolbar moved the other two into an overflow menu at the far side of the
    /// window.
    @ToolbarContentBuilder
    private var listToolbar: some ToolbarContent {
        if showsDeleted {
            ToolbarItemGroup {
                Button {
                    recover(Array(selection))
                } label: {
                    Label("Recover", systemImage: "arrow.uturn.backward")
                }
                .disabled(selection.isEmpty)
                .help(selection.count > 1 ? "Recover the selected meetings" : "Recover the selected meeting")

                Button(role: .destructive) {
                    pendingErase = Array(selection)
                } label: {
                    Label("Delete Now", systemImage: "trash")
                }
                .disabled(selection.isEmpty)
                .help("Delete for good")
            }
        } else {
            ToolbarItemGroup {
                newMeetingButton

                Button {
                    chooseRecordings()
                } label: {
                    Label("Import Recording\u{2026}", systemImage: "plus")
                }
                .keyboardShortcut("o", modifiers: .command)
                .help("Import a recording (⌘O), or drop one on the list")

                Button {
                    moveToTrash(Array(selection))
                } label: {
                    Label("Delete", systemImage: "trash")
                }
                .disabled(deletable(Array(selection)).isEmpty)
                .help(selection.count > 1 ? "Delete the selected meetings" : "Delete the selected meeting")
            }
        }
    }

    @ViewBuilder
    private var newMeetingButton: some View {
        switch recorder.state {
        case .idle:
            Button {
                startMeeting()
            } label: {
                // Red, the one colored thing in the toolbar. As a gray circle it was
                // the window's main command and the hardest one to recognize.
                Label {
                    Text("New Meeting")
                } icon: {
                    Image(systemName: "record.circle.fill")
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, .red)
                }
            }
            .keyboardShortcut("n", modifiers: .command)
            // A dictation holds the same microphone. Without this the button looked
            // available, did nothing when clicked, and said nothing about why.
            .disabled(engine.isBusy)
            .help(recorder.microphoneHeldReason ?? "New Meeting (⌘N)")

        // Saving has its own mark. A red record button through it read as still
        // recording, while the page said "Saving…".
        case .preparing, .finishing:
            ProgressView().controlSize(.small)
                .help(recorder.state == .preparing ? "Preparing…" : "Saving…")

        case .recording, .paused:
            // The live page carries Pause and Stop; here it only says where to find it.
            Button {
                if let meeting = recorder.activeMeeting { selection = [meeting] }
            } label: {
                Label("Show Recording", systemImage: recorder.isPaused ? "pause.circle.fill" : "record.circle.fill")
            }
            .foregroundStyle(recorder.isPaused ? .orange : .red)
            .help("Show the meeting being recorded")
        }
    }

    private func startMeeting() {
        Task { await recorder.start(in: modelContext) }
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        // Worked out once, since it searches every transcript, and both the list and
        // its overlay need it.
        let sections = self.sections
        let query = searchText.trimmingCharacters(in: .whitespaces)
        let deletedCount = deletedMeetings.count

        return List(selection: $selection) {
            // An import shows where its meeting will appear, and says what it is doing.
            if !importer.jobs.isEmpty {
                Section("In Progress") {
                    ForEach(importer.jobs) { job in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(job.name)
                                .fontWeight(.semibold)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.mini)
                                Text(job.phase)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 3)
                        .selectionDisabled()
                    }
                }
            }

            ForEach(sections, id: \.title) { section in
                Section(section.title) {
                    ForEach(section.meetings) { meeting in
                        MeetingRow(
                            meeting: meeting,
                            showsTime: section.showsTime,
                            recordingState: meeting == recorder.activeMeeting ? recorder.state : nil,
                            // The sentence the search found, so a result says why it
                            // is one.
                            note: query.isEmpty ? nil : meeting.excerpt(around: query)
                        )
                        .tag(meeting)
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) {
                                moveToTrash([meeting])
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                            .disabled(deletable([meeting]).isEmpty)
                        }
                        .contextMenu {
                            // The whole selection when the row is part of it, as in
                            // Finder; the row alone otherwise.
                            let targets = selection.contains(meeting) ? Array(selection) : [meeting]
                            // Its recording heard again, with the call taken out of the
                            // microphone, for a call recorded on loudspeakers.
                            Button("Transcribe Again") {
                                Task { await importer.transcribeAgain(meeting, settings: settings, in: modelContext) }
                            }
                            .disabled(targets.count > 1 || meeting.audioFileName == nil
                                      || meeting == recorder.activeMeeting
                                      || importer.jobs.contains { $0.meetingID == meeting.persistentModelID })
                            // The same into a new meeting, leaving this one and its
                            // corrections as they are.
                            Button("Transcribe a Copy") {
                                Task { await importer.transcribeAgain(meeting, asCopy: true, settings: settings, in: modelContext) }
                            }
                            .disabled(targets.count > 1 || meeting.audioFileName == nil
                                      || meeting == recorder.activeMeeting
                                      || importer.jobs.contains { $0.meetingID == meeting.persistentModelID })
                            Divider()
                            Button(targets.count > 1 ? "Delete \(targets.count) Meetings" : "Delete", role: .destructive) {
                                moveToTrash(targets)
                            }
                            .disabled(deletable(targets).isEmpty)
                        }
                    }
                }
            }
        }
        .overlay {
            if listedMeetings.isEmpty, importer.jobs.isEmpty {
                ContentUnavailableView("No Meetings", systemImage: "waveform",
                                       description: Text("Meetings you record or import appear here."))
            } else if sections.isEmpty, importer.jobs.isEmpty {
                ContentUnavailableView.search(text: searchText)
            }
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.accentColor, lineWidth: 2)
                    .padding(4)
                    .allowsHitTesting(false)
            }
        }
        // At the foot of the list, and only while it holds something.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if deletedCount > 0 {
                Button {
                    selection = []
                    showsDeleted = true
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "trash")
                        Text("Recently Deleted")
                        Spacer()
                        Text("\(deletedCount)")
                            .monospacedDigit()
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .background(.bar)
                .overlay(alignment: .top) { Divider() }
            }
        }
        .focused($listHasKeyboard)
        .searchable(text: $searchText, placement: .sidebar, prompt: "Search")
        // The Delete key, and Edit ▸ Delete.
        .onDeleteCommand {
            moveToTrash(Array(selection))
        }
        // A recording dropped on the list is imported.
        .dropDestination(for: URL.self) { urls, _ in
            importRecordings(urls)
            return !urls.isEmpty
        } isTargeted: { isDropTargeted = $0 }
    }

    /// Every finished meeting, and the one being recorded, that has not been deleted.
    ///
    /// Not the one still starting. That meeting is saved from the first second in case
    /// of a crash, and a start that fails deletes it again. Listed, it could be selected
    /// or deleted while the recorder still held it, and one side was left reading a
    /// model the store had dropped.
    private var listedMeetings: [Meeting] {
        meetings.filter { ($0.endedAt != nil || $0 == recorder.activeMeeting) && $0.deletedAt == nil }
    }

    /// The meetings matching the search, grouped by when they happened, as Notes does.
    private var sections: [MeetingSection] {
        let query = searchText.trimmingCharacters(in: .whitespaces)
        let matching = query.isEmpty ? listedMeetings : listedMeetings.filter {
            $0.title.localizedStandardContains(query) || $0.says(query)
        }
        return MeetingSection.group(matching)
    }

    // MARK: - Recently Deleted

    /// The deleted meetings, the last one deleted first.
    private var deletedMeetings: [Meeting] {
        meetings
            .filter { $0.deletedAt != nil }
            .sorted { ($0.deletedAt ?? .distantPast) > ($1.deletedAt ?? .distantPast) }
    }

    private var deletedList: some View {
        VStack(spacing: 0) {
            Button {
                selection = []
                showsDeleted = false
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left")
                        .font(.caption.weight(.semibold))
                    Text("Meetings")
                    Spacer()
                }
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            List(selection: $selection) {
                Section("Recently Deleted") {
                    ForEach(deletedMeetings) { meeting in
                        let days = meeting.daysUntilErased()
                        MeetingRow(
                            meeting: meeting,
                            showsTime: false,
                            recordingState: nil,
                            note: days == 1 ? "1 day left" : "\(days) days left"
                        )
                        .tag(meeting)
                        .swipeActions(edge: .leading, allowsFullSwipe: true) {
                            Button {
                                recover([meeting])
                            } label: {
                                Label("Recover", systemImage: "arrow.uturn.backward")
                            }
                            .tint(.accentColor)
                        }
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                pendingErase = [meeting]
                            } label: {
                                Label("Delete Now", systemImage: "trash")
                            }
                        }
                        .contextMenu {
                            let targets = selection.contains(meeting) ? Array(selection) : [meeting]
                            Button(targets.count > 1 ? "Recover \(targets.count) Meetings" : "Recover") {
                                recover(targets)
                            }
                            Button(targets.count > 1 ? "Delete \(targets.count) Meetings Now\u{2026}" : "Delete Now\u{2026}", role: .destructive) {
                                pendingErase = targets
                            }
                        }
                    }
                }
            }
            .focused($listHasKeyboard)
            .onDeleteCommand {
                pendingErase = Array(selection)
            }
        }
    }

    // MARK: - Deleting

    /// The meeting being recorded, or saved after Stop, is the recorder's until it is
    /// finished.
    private func deletable(_ meetings: [Meeting]) -> [Meeting] {
        meetings.filter { $0 != recorder.activeMeeting }
    }

    /// Take meetings out of the list at once. They wait in Recently Deleted, and
    /// Undo puts them straight back.
    private func moveToTrash(_ doomed: [Meeting]) {
        let doomed = deletable(doomed)
        guard !doomed.isEmpty else { return }

        // The meeting below the last one deleted takes its place, or the one above if
        // it was last, as in Notes and Mail. Left empty, the page needed another click
        // for every meeting deleted in a row.
        let listed = sections.flatMap(\.meetings)
        if let last = listed.lastIndex(where: { doomed.contains($0) }) {
            let next = listed[(last + 1)...].first { !doomed.contains($0) }
                ?? listed[..<last].last { !doomed.contains($0) }
            selection = next.map { [$0] } ?? []
        }

        MeetingTrash.delete(doomed, in: modelContext)

        undoManager?.registerUndo(withTarget: modelContext) { context in
            MainActor.assumeIsolated { MeetingTrash.recover(doomed, in: context) }
        }
        undoManager?.setActionName(doomed.count == 1 ? "Delete Meeting" : "Delete Meetings")
    }

    private func recover(_ meetings: [Meeting]) {
        guard !meetings.isEmpty else { return }
        MeetingTrash.recover(meetings, in: modelContext)
        selection = selection.subtracting(meetings)
    }

    private func erase(_ doomed: [Meeting]) {
        selection = selection.subtracting(doomed)
        MeetingTrash.erase(doomed, in: modelContext)
    }

    // MARK: - Importing

    private func chooseRecordings() {
        guard let window = NSApp.keyWindow else { return }

        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.audio, .movie]
        panel.prompt = "Import"

        // A sheet on the window, as opening is in any document app. Run modally, the
        // panel floated free of the window and blocked every other one in the app.
        Task {
            guard await panel.beginSheetModal(for: window) == .OK else { return }
            importRecordings(panel.urls)
        }
    }

    /// One after another, so two long files do not fight over the recognizer, and the
    /// last one imported is the one left selected.
    private func importRecordings(_ urls: [URL]) {
        Task {
            for url in urls {
                if let meeting = await importer.importRecording(at: url, settings: settings, in: modelContext) {
                    selection = [meeting]
                    // The same pass a recorded meeting gets when it ends. Not awaited:
                    // the meeting is listed and open while the model writes.
                    Task { await recorder.writeTitleAndSummary(for: meeting, in: modelContext) }
                }
            }
        }
    }
}

// MARK: - Deleted Meeting

/// A deleted meeting's page: what it is, how long it has left, and the two things
/// that can be done with it.
private struct DeletedMeetingPage: View {
    let meeting: Meeting
    let daysLeft: Int
    let recover: () -> Void
    let erase: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label(meeting.title, systemImage: "trash")
        } description: {
            Text(daysLeft == 1
                 ? "This meeting will be deleted for good in 1 day."
                 : "This meeting will be deleted for good in \(daysLeft) days.")
        } actions: {
            Button("Recover", action: recover)
                .buttonStyle(.borderedProminent)
            Button("Delete Now\u{2026}", role: .destructive, action: erase)
        }
    }
}

// MARK: - Sections

/// One heading of the list: Today, Yesterday, Previous 7 Days, and so on.
private struct MeetingSection {
    let title: String
    let meetings: [Meeting]
    /// Today's and yesterday's rows show a time, since the heading already says the day.
    let showsTime: Bool

    /// Meetings arrive newest first, so each heading's rows stay in that order.
    static func group(_ meetings: [Meeting], now: Date = .now) -> [MeetingSection] {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        var titles: [String] = []
        var buckets: [String: [Meeting]] = [:]

        for meeting in meetings {
            let day = calendar.startOfDay(for: meeting.startedAt)
            let daysAgo = calendar.dateComponents([.day], from: day, to: today).day ?? 0
            let title: String
            switch daysAgo {
            case ..<1: title = "Today"
            case 1: title = "Yesterday"
            case 2..<7: title = "Previous 7 Days"
            case 7..<30: title = "Previous 30 Days"
            default:
                title = meeting.startedAt.formatted(.dateTime.month(.wide).year())
            }
            if buckets[title] == nil { titles.append(title) }
            buckets[title, default: []].append(meeting)
        }

        return titles.map { title in
            MeetingSection(title: title, meetings: buckets[title] ?? [],
                           showsTime: title == "Today" || title == "Yesterday")
        }
    }
}

// MARK: - Row

private struct MeetingRow: View {
    let meeting: Meeting
    let showsTime: Bool
    /// The recorder's state on the row of the meeting it holds, nil on every other.
    let recordingState: MeetingRecorder.State?
    /// A third line: the sentence a search matched, or how long a deleted meeting
    /// has left.
    let note: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                switch recordingState {
                case .recording:
                    Image(systemName: "record.circle.fill")
                        .foregroundStyle(.red)
                        .symbolEffect(.pulse, options: .repeating)
                case .paused:
                    Image(systemName: "pause.circle.fill")
                        .foregroundStyle(.orange)
                case .finishing:
                    // Separating speakers and saving, which on a long meeting takes a
                    // while. The pulsing record mark read as still listening.
                    ProgressView().controlSize(.mini)
                default:
                    EmptyView()
                }
                Text(meeting.title)
                    .fontWeight(.semibold)
                    .lineLimit(1)
            }

            Text(facts)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)

            if let note {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 3)
    }

    /// When it was, how long it ran, and who spoke, as one line: "13:20 · 4:39 ·
    /// Nora, Jonathan". The title no longer carries the date, so the row has to.
    private var facts: String {
        var parts = [showsTime
            ? meeting.startedAt.formatted(date: .omitted, time: .shortened)
            : meeting.startedAt.formatted(date: .abbreviated, time: .omitted)]
        if meeting.endedAt != nil {
            parts.append(MeetingExporter.durationLabel(meeting.duration))
        }
        if meeting.hasSpeakerAttribution {
            // Their names once every one of them has been given one. "Speaker 1,
            // Speaker 2" says less than "2 speakers".
            let speakers = meeting.sortedSpeakers
            let named = speakers.allSatisfy { !$0.name.trimmingCharacters(in: .whitespaces).isEmpty }
            parts.append(named && speakers.count <= 3
                ? speakers.map(\.resolvedName).joined(separator: ", ")
                : speakers.count == 1 ? "1 speaker" : "\(speakers.count) speakers")
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Searching

extension Meeting {
    /// Whether the words are in the meeting, as it reads now.
    ///
    /// The speakers' lines where it has them, since those are what a correction
    /// changes. The transcript kept without speakers is a second copy that a
    /// correction never reaches, and a search of it found words the user had fixed
    /// and missed the ones they had typed.
    func says(_ words: String) -> Bool {
        hasSpeakerAttribution
            ? utterances.contains { $0.text.localizedStandardContains(words) }
            : rawTranscript.localizedStandardContains(words)
    }

    /// The words around the first place the meeting says something, for a search
    /// result to show. Nil when only the title matched.
    func excerpt(around words: String) -> String? {
        let text = hasSpeakerAttribution
            ? orderedUtterances.first { $0.text.localizedStandardContains(words) }?.text
            : rawTranscript
        guard let text, let match = text.localizedStandardRange(of: words) else { return nil }

        let start = text.index(match.lowerBound, offsetBy: -50, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(match.upperBound, offsetBy: 70, limitedBy: text.endIndex) ?? text.endIndex
        var excerpt = String(text[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
        if start > text.startIndex { excerpt = "\u{2026}" + excerpt }
        if end < text.endIndex { excerpt += "\u{2026}" }
        return excerpt
    }
}

#endif
