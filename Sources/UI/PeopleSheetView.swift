import AppKit
import SwiftUI

/// "People…": scan for faces, review the people found, name / merge / hide / delete them, and correct individual faces. Faces are
/// found and grouped on this Mac and stored only in the catalog: nothing is written to photo files, sidecars or exports.
struct PeopleSheetView: View {
    @ObservedObject var catalog: CatalogModel
    @ObservedObject var model: FacesModel
    let onDone: () -> Void

    /// The people list/detail height: 360 pt, shrunk to fit the window (`SheetFitting`; the 330 pt of text and footer around it comes from an offscreen replica of the non-list content, about +-10 pt, not measured on the real sheet).
    @State private var listHeight = SheetFitting.scrollHeight(preferred: 360, windowHeight: SheetFitting.parentWindowHeight, minimum: 80, chrome: 330)

    @State private var nameText = ""
    @State private var selectedPersonNameSeen: String?
    @State private var pendingDelete: PersonSummary?
    @State private var duplicateName: (existingID: Int64, name: String)?

    /// What the name field shows after the people list changed. The field follows the stored name only while the user has not typed
    /// something else (`current == lastStored`); an edit in progress is never overwritten.
    static func refreshedNameText(current: String, lastStored: String?, stored: String?) -> String {
        current == (lastStored ?? "") ? (stored ?? "") : current
    }

    private var selectedPerson: PersonSummary? {
        if case .person(let id)? = model.selection { return model.people.first { $0.id == id } }
        return nil
    }

    var body: some View {
        SheetScaffold(title: "People", size: .large, status: SheetStatus.classifying(model.statusMessage),
                      actions: .done(returnKey: false), onDismiss: onDone) {
            Text("Faces are found and grouped on this Mac and stored only in your catalog. They are not written to your photo files, sidecars or exports. Grouping is automatic and cautious: check it, merge people who were split, and use “Not this person” on mistakes.")
                .font(.caption).foregroundStyle(Theme.textSecondary)

            scanRow
            if let summary = model.summary { Text(summary).font(.caption).foregroundStyle(Theme.textSecondary) }

            HStack(alignment: .top, spacing: Theme.Space.px14) {
                peopleList.frame(width: 250)
                Divider()
                detail.frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .frame(height: listHeight)
        }
        .task { await model.reload() }
        .onChange(of: model.selection) { _, _ in
            nameText = selectedPerson?.name ?? ""
            selectedPersonNameSeen = selectedPerson?.name
        }
        .onChange(of: model.people) { _, _ in
            nameText = Self.refreshedNameText(current: nameText, lastStored: selectedPersonNameSeen, stored: selectedPerson?.name)
            selectedPersonNameSeen = selectedPerson?.name
        }
        .confirmationDialog(
            "Delete “\(pendingDelete?.displayName ?? "")”?",
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }), titleVisibility: .visible
        ) {
            Button("Delete Person", role: .destructive) {
                if let person = pendingDelete { Task { await model.delete(person.id) } }
                pendingDelete = nil
            }
            Button("Cancel", role: .cancel) { pendingDelete = nil }
        } message: {
            Text("Its faces become unsorted and may be grouped again. Your photos are not changed.")
        }
        .alert("That name is taken", isPresented: Binding(get: { duplicateName != nil }, set: { if !$0 { duplicateName = nil } })) {
            Button("Merge Into “\(duplicateName?.name ?? "")”") {
                if let selected = selectedPerson, let existing = duplicateName?.existingID { Task { await model.merge(selected.id, into: existing) } }
                duplicateName = nil
            }
            Button("Cancel", role: .cancel) { duplicateName = nil }
        } message: {
            Text("Another person is already called that. Merge this person into them?")
        }
    }

    // MARK: Scan

    @ViewBuilder private var scanRow: some View {
        HStack {
            if model.isWorking {
                ProgressView(value: Double(model.progress?.completed ?? 0), total: Double(max(model.progress?.total ?? 1, 1)))
                    .frame(maxWidth: 220)
                Text(model.phase.isEmpty ? "\(model.progress?.completed ?? 0) of \(model.progress?.total ?? 0)" : "\(model.phase) \(model.progress?.completed ?? 0) of \(model.progress?.total ?? 0)")
                    .font(.caption).monospacedDigit()
                Button("Cancel") { model.cancel() }.buttonStyle(.flat)
            } else {
                Button(model.people.isEmpty && model.unsortedCount == 0 && model.smallFaceCount == 0 ? "Find Faces" : "Scan for New Faces") { catalog.beginFaceScan() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(FlatButtonStyle(prominent: true))
                Text("Scans every photo in the selected collection (or the whole Library), whatever filters are on; photos already scanned and unchanged are skipped.")
                    .font(.caption).foregroundStyle(Theme.textSecondary)
            }
        }
        if !model.isWorking {
            Toggle("Also find small faces (slower)", isOn: $model.findSmallFaces)
                .toggleStyle(.checkbox)
                .help("Searches each photo in pieces at full size, for group photos where faces are small. Small faces are never grouped automatically: they appear under “Small faces” and you give them to a person yourself. Scanning takes longer, and photos already scanned are searched again once.")
        }
    }

    // MARK: List

    private var peopleList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Space.px2) {
                if model.unsortedCount > 0 {
                    row(selection: .unsorted, title: "Unsorted faces", subtitle: "\(model.unsortedCount) face\(model.unsortedCount == 1 ? "" : "s")", crop: nil, dimmed: false)
                }
                ForEach(model.people) { person in
                    row(selection: .person(person.id), title: person.displayName + (person.isHidden ? " (hidden)" : ""),
                        subtitle: "\(person.photoCount) photo\(person.photoCount == 1 ? "" : "s")", crop: model.tileCrops[person.id], dimmed: person.isHidden)
                }
                if model.smallFaceCount > 0 {
                    row(selection: .smallFaces, title: "Small faces", subtitle: "\(model.smallFaceCount) face\(model.smallFaceCount == 1 ? "" : "s")", crop: nil, dimmed: false)
                }
                if model.people.isEmpty && model.unsortedCount == 0 && model.smallFaceCount == 0 && !model.isWorking {
                    Text("No faces yet. Choose “Find Faces”.").font(.caption).foregroundStyle(Theme.textSecondary).padding(Theme.Space.s)
                }
            }
        }
    }

    private func row(selection: FacesModel.Selection, title: String, subtitle: String, crop: Data?, dimmed: Bool) -> some View {
        let isSelected = model.selection == selection
        return HStack(spacing: Theme.Space.px10) {
            FaceImage(data: crop, size: 38)
            VStack(alignment: .leading, spacing: Theme.Space.px1) {
                Text(title).lineLimit(1)
                Text(subtitle).font(.caption).foregroundStyle(Theme.textSecondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Theme.Space.s).padding(.vertical, Theme.Space.px5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .selectionChip(isSelected: isSelected)
        .opacity(dimmed ? 0.55 : 1)
        .contentShape(Rectangle())
        .onTapGesture { model.selection = selection }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title), \(subtitle)")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
    }

    // MARK: Detail

    @ViewBuilder
    private var detail: some View {
        switch model.selection {
        case .person?:
            if let person = selectedPerson { personDetail(person) } else { hint }
        case .unsorted?:
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                Text("Unsorted faces").font(.subheadline.weight(.semibold))
                Text("Faces the grouping was not sure about. Right-click a face to give it to someone.").font(.caption).foregroundStyle(Theme.textSecondary)
                faceGrid(person: nil)
            }
        case .smallFaces?:
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                Text("Small faces").font(.subheadline.weight(.semibold))
                Text("Faces found by searching the photos at full size. They are never grouped automatically: right-click a face to give it to someone.")
                    .font(.caption).foregroundStyle(Theme.textSecondary)
                faceGrid(person: nil)
            }
        case nil:
            hint
        }
    }

    private var hint: some View {
        Text("Select a person to name them or review their faces.").foregroundStyle(Theme.textSecondary)
    }

    private func personDetail(_ person: PersonSummary) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            HStack {
                TextField("Name", text: $nameText)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { commitName(person) }
                    .accessibilityLabel("Person name")
                Button("Save Name") { commitName(person) }
                    .buttonStyle(.flat)
                    .disabled(nameText == (person.name ?? ""))
            }
            HStack {
                Button("Show Photos") {
                    catalog.personFilterID = person.id
                    onDone()
                }
                .buttonStyle(.flat)
                .help("Filter the Library to photos this person is in")
                Button(person.isHidden ? "Unhide" : "Hide") { Task { await model.setHidden(person.id, !person.isHidden) } }
                    .buttonStyle(.flat)
                    .help("A hidden person stays in the catalog but is left out of the Library's Person filter")
                Menu("Merge Into…") {
                    ForEach(model.people.filter { $0.id != person.id }) { other in
                        Button(other.displayName) { Task { await model.merge(person.id, into: other.id) } }
                    }
                }
                .disabled(model.people.count < 2)
                Button("Delete…") { pendingDelete = person }.buttonStyle(.flat)
            }
            Text("\(person.faceCount) face\(person.faceCount == 1 ? "" : "s") in \(person.photoCount) photo\(person.photoCount == 1 ? "" : "s"). Right-click a face to correct it.")
                .font(.caption).foregroundStyle(Theme.textSecondary)
            faceGrid(person: person)
        }
    }

    private func commitName(_ person: PersonSummary) {
        let typed = nameText
        Task {
            let result = await model.rename(person.id, to: typed)
            if case .duplicate(let existingID)? = result { duplicateName = (existingID, typed) }
        }
    }

    private func faceGrid(person: PersonSummary?) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            markBar(person: person)
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 78), spacing: Theme.Space.s)], spacing: Theme.Space.s) {
                    ForEach(model.selectedFaces) { face in
                        let marked = face.id.map { model.markedFaceIDs.contains($0) } ?? false
                        FaceImage(data: face.crop, size: 78)
                            .help(face.isConfirmed ? "Confirmed by you" : (face.isSmall ? "Small face: never grouped automatically" : "Grouped automatically"))
                            .overlay { if marked { RoundedRectangle(cornerRadius: Theme.Radius.m).strokeBorder(Theme.selectedOutline, lineWidth: 3) } }
                            .overlay(alignment: .topTrailing) {
                                if marked { Image(systemName: "checkmark.circle.fill").font(.callout).foregroundStyle(.white).padding(Theme.Space.px3) }
                            }
                            .overlay(alignment: .bottomTrailing) {
                                if face.isConfirmed { Image(systemName: "person.crop.circle.badge.checkmark").font(.caption).foregroundStyle(.white).padding(Theme.Space.px3) }
                            }
                            .contentShape(Rectangle())
                            .onTapGesture { if let id = face.id { model.toggleMark(id) } }
                            .contextMenu { faceMenu(face, person: person) }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(Self.faceAccessibilityLabel(isConfirmed: face.isConfirmed, isMarked: marked))
                            .accessibilityAddTraits(marked ? [.isButton, .isSelected] : .isButton)
                            .accessibilityAction { if let id = face.id { model.toggleMark(id) } }
                    }
                }
            }
        }
    }

    static func faceAccessibilityLabel(isConfirmed: Bool, isMarked: Bool) -> String {
        "Face" + (isConfirmed ? ", confirmed" : "") + (isMarked ? ", selected" : "")
    }

    /// Shown while faces are ticked (and for a moment after an assignment, for Undo): acts on ALL ticked faces.
    @ViewBuilder
    private func markBar(person: PersonSummary?) -> some View {
        let ids = model.markedInShownOrder
        if !ids.isEmpty || model.canUndoAssignment {
            ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Space.s) {
                // First, so it is never the item scrolled off the right edge of a narrow sheet right after an assignment.
                if model.canUndoAssignment {
                    Button("Undo Assign") { Task { await model.undoLastAssignment() } }.buttonStyle(.flat)
                        .help("Put the faces of the last assignment back")
                }
                if !ids.isEmpty {
                    Text("\(ids.count) selected").font(.caption.weight(.semibold))
                    Menu("Assign To…") {
                        ForEach(model.people.filter { $0.id != person?.id }) { other in
                            Button(other.displayName) { Task { await model.assign(ids, to: other.id) } }
                        }
                        Divider()
                        Button("New Person") { Task { await model.assignToNewPerson(ids) } }
                    }
                    .fixedSize()
                    if let person {
                        Button("Not “\(person.displayName)”") { Task { await model.notThisPerson(ids, from: person.id) } }.buttonStyle(.flat)
                        Button("Confirm") { Task { await model.assign(ids, to: person.id) } }.buttonStyle(.flat)
                            .disabled(model.selectedFaces.filter { $0.id.map(ids.contains) ?? false }.allSatisfy(\.isConfirmed))
                    }
                    Menu("Select Similar") {
                        ForEach(FaceSimilarityStrength.allCases) { strength in
                            Button(strength.title) { Task { await model.selectSimilar(strength: strength) } }
                        }
                    }
                    .fixedSize()
                    .help("Also tick the shown faces that look like the ticked ones. It only ticks: you review, then assign.")
                    Button("Select All Shown (\(model.selectedFaces.count))") { model.markAllShown() }.buttonStyle(.flat)
                    Button("Clear") { model.clearMarks() }.buttonStyle(.flat)
                }
            }
            .lineLimit(1)
            }
            .font(.caption)
        } else if !model.selectedFaces.isEmpty {
            Text("Click faces to select several, then give them all to someone.").font(.caption).foregroundStyle(Theme.textTertiary)
        }
    }

    @ViewBuilder
    private func faceMenu(_ face: Face, person: PersonSummary?) -> some View {
        if let faceID = face.id {
            let ids = model.targets(for: faceID)
            let count = ids.count
            let suffix = count > 1 ? " (\(count) faces)" : ""
            if let person {
                Button("Not “\(person.displayName)”\(suffix)") { Task { await model.notThisPerson(ids, from: person.id) } }
                Button("Confirm This Is “\(person.displayName)”\(suffix)") { Task { await model.assign(ids, to: person.id) } }
                    .disabled(model.selectedFaces.filter { $0.id.map(ids.contains) ?? false }.allSatisfy(\.isConfirmed))
            }
            Menu("Assign To…\(suffix)") {
                ForEach(model.people.filter { $0.id != person?.id }) { other in
                    Button(other.displayName) { Task { await model.assign(ids, to: other.id) } }
                }
                Divider()
                Button("New Person") { Task { await model.assignToNewPerson(ids) } }
            }
        }
    }
}

/// A face crop (or a placeholder) as a rounded square.
struct FaceImage: View {
    let data: Data?
    let size: CGFloat

    var body: some View {
        Group {
            if let data, let image = NSImage(data: data) {
                Image(nsImage: image).resizable().scaledToFill()
            } else {
                ZStack { Theme.raised; Image(systemName: "person.fill").foregroundStyle(Theme.textTertiary) }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.m))
        .accessibilityHidden(true)
    }
}

/// Presents `PeopleSheetView` when the Photo menu / toolbar requests it, unless another sheet or dialog is up (`blocked`).
struct PeopleSheetModifier: ViewModifier {
    @ObservedObject var catalog: CatalogModel
    let blocked: Bool

    func body(content: Content) -> some View {
        content
            .onChange(of: catalog.peopleSheetRequested) { _, requested in
                guard requested else { return }
                catalog.peopleSheetRequested = false
                if !blocked && !catalog.peopleSheetPresented {
                    catalog.faces.clear()
                    catalog.peopleSheetPresented = true
                }
            }
            .sheet(isPresented: $catalog.peopleSheetPresented, onDismiss: {
                catalog.faces.cancel()
            }) {
                PeopleSheetView(catalog: catalog, model: catalog.faces) { catalog.peopleSheetPresented = false }
            }
    }
}
