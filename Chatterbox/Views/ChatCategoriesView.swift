import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Color Hex Helper

extension Color {
    init(chatCategoryHex hex: String?) {
        guard let raw = hex?.trimmingCharacters(in: .whitespacesAndNewlines) else {
            self = .accentColor
            return
        }
        let cleaned = raw.hasPrefix("#") ? String(raw.dropFirst()) : raw
        guard cleaned.count == 6, let value = UInt64(cleaned, radix: 16) else {
            self = .accentColor
            return
        }
        let r = Double((value >> 16) & 0xFF) / 255.0
        let g = Double((value >> 8) & 0xFF) / 255.0
        let b = Double(value & 0xFF) / 255.0
        self.init(red: r, green: g, blue: b)
    }
}

// MARK: - Drag Payload Conventions

enum ChatSidebarDrag {
    static let categoryPrefix = "chat-category:"
    static let chatPrefix = "chat-item:"

    static func categoryPayload(_ id: UUID) -> NSItemProvider {
        NSItemProvider(object: (categoryPrefix + id.uuidString) as NSString)
    }

    static func chatPayload(_ id: UUID) -> NSItemProvider {
        NSItemProvider(object: (chatPrefix + id.uuidString) as NSString)
    }

    static func parseChatID(from text: String) -> UUID? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix(chatPrefix) {
            return UUID(uuidString: String(trimmed.dropFirst(chatPrefix.count)))
        }
        if trimmed.hasPrefix(categoryPrefix) { return nil }
        return UUID(uuidString: trimmed)
    }

    static func parseCategoryID(from text: String) -> UUID? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(categoryPrefix) else { return nil }
        return UUID(uuidString: String(trimmed.dropFirst(categoryPrefix.count)))
    }
}

// MARK: - Categorized Chats Sidebar View

/// Renders standalone Chats grouped into collapsible, drag-and-drop Categories (plus Uncategorized).
/// Supports:
/// - Creating, renaming, recoloring, collapsing, and deleting Categories
/// - Dragging Categories to reorder them
/// - Dragging Chats onto a Category header (or Uncategorized) to assign/unassign
/// - Dragging Chats onto another Chat to reorder within or across Categories
struct CategorizedChatsSidebar<HeaderContent: View, RowContent: View>: View {
    @Environment(AppModel.self) private var model
    let chats: [ChatSession]
    var peers: [ThreadListing] = []
    let cardMode: Bool
    let isFiltering: Bool
    let onNewCategory: () -> Void
    let onEditCategory: (ChatCategory) -> Void
    @ViewBuilder let headerContent: () -> HeaderContent
    @ViewBuilder let rowContent: (ChatSession) -> RowContent

    @AppStorage("collapsedChatCategories") private var collapsedRaw = ""
    @State private var draggingCategoryID: UUID?
    @State private var draggingChatID: UUID?
    @State private var dropTargetHeaderKey: String?
    @State private var dropTargetChatID: UUID?

    private static var uncategorizedKey: String { "uncategorized" }

    private var collapsedKeys: Set<String> {
        Set(collapsedRaw.split(separator: ",").map(String.init))
    }

    private func key(for categoryID: UUID?) -> String {
        categoryID?.uuidString ?? Self.uncategorizedKey
    }

    private func isCollapsed(_ categoryID: UUID?) -> Bool {
        guard !isFiltering else { return false }
        return collapsedKeys.contains(key(for: categoryID))
    }

    private func toggleCollapsed(_ categoryID: UUID?) {
        var set = collapsedKeys
        let k = key(for: categoryID)
        if set.contains(k) { set.remove(k) } else { set.insert(k) }
        withAnimation(.easeInOut(duration: 0.16)) {
            collapsedRaw = set.sorted().joined(separator: ",")
        }
    }

    /// Groups local and peer chats by category in a single O(N + P) pass instead of
    /// filtering all chats/peers and rebuilding `validCategoryIDs` per category.
    private func buildCategoryBuckets(categories: [ChatCategory]) -> [UUID?: [MacChatEntry]] {
        let validIDs = Set(categories.map(\.id))
        var localByCategory: [UUID?: [ChatSession]] = [:]
        for session in chats {
            let bucket: UUID? = session.record.chatCategoryID.flatMap { validIDs.contains($0) ? $0 : nil }
            localByCategory[bucket, default: []].append(session)
        }
        var peersByCategory: [UUID?: [ThreadListing]] = [:]
        for row in peers {
            let bucket: UUID? = row.category.flatMap { validIDs.contains($0) ? $0 : nil }
            peersByCategory[bucket, default: []].append(row)
        }
        let pinnedIDs = model.pinnedThreadIDs
        var merged: [UUID?: [MacChatEntry]] = [:]
        let allBuckets: [UUID?] = categories.map { Optional($0.id) } + [nil]
        for bucket in allBuckets {
            let local = localByCategory[bucket] ?? []
            let remote = peersByCategory[bucket] ?? []
            let manual = model.chatCategories.chatOrder(for: bucket)
            merged[bucket] = MacChatEntry.merge(
                model.orderedChats(local, in: bucket),
                remote,
                sort: .currentForChats,
                fixed: Set(manual + pinnedIDs)
            )
        }
        return merged
    }

    var body: some View {
        let categories = model.orderedChatCategories
        let buckets = buildCategoryBuckets(categories: categories)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
                headerContent()
                ForEach(categories) { category in
                    let groupChats = buckets[category.id] ?? []
                    if !isFiltering || !groupChats.isEmpty {
                        categorySection(category: category, groupChats: groupChats)
                    }
                }
                let uncategorized = buckets[nil] ?? []
                if categories.isEmpty {
                    if !uncategorized.isEmpty {
                        groupRows(uncategorized, in: nil)
                            .padding(cardMode ? 0 : 4)
                            .background {
                                if !cardMode {
                                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                                        .fill(Color.primary.opacity(0.04))
                                }
                            }
                            .overlay {
                                if !cardMode {
                                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                                        .strokeBorder(Color.primary.opacity(0.09), lineWidth: 1)
                                }
                            }
                    }
                } else if !uncategorized.isEmpty || draggingChatID != nil {
                    uncategorizedSection(groupChats: uncategorized)
                }
                if chats.isEmpty && peers.isEmpty && model.orderedChatCategories.isEmpty {
                    Text(isFiltering ? "No matching chats" : "Chats that aren't in a Hub or Project.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 8)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .onHover { hovering in
            if hovering {
                // Clean up stale drag state if the user cancelled a drag outside the window.
                if NSEvent.pressedMouseButtons == 0 {
                    draggingCategoryID = nil
                    draggingChatID = nil
                    dropTargetHeaderKey = nil
                    dropTargetChatID = nil
                }
            }
        }
    }

    // MARK: Category Section

    @ViewBuilder
    private func categorySection(category: ChatCategory, groupChats: [MacChatEntry]) -> some View {
        let collapsed = isCollapsed(category.id)
        let headerKey = key(for: category.id)
        let isTargeted = dropTargetHeaderKey == headerKey
        let needsAttention = collapsed && groupChats.contains(where: \.isWaitingOnYou)
        let hasManualOrder = !model.chatCategories.chatOrder(for: category.id).isEmpty

        VStack(alignment: .leading, spacing: 0) {
            ChatCategoryHeaderRow(
                title: category.name,
                color: Color(chatCategoryHex: category.colorHex),
                count: groupChats.count,
                collapsed: collapsed,
                isTargeted: isTargeted,
                needsAttention: needsAttention,
                isDragging: draggingCategoryID == category.id,
                onToggle: { toggleCollapsed(category.id) },
                onAddChat: { model.askNewChat(categoryID: category.id) }
            )
            .onDrag {
                draggingCategoryID = category.id
                draggingChatID = nil
                return ChatSidebarDrag.categoryPayload(category.id)
            }
            .onDrop(of: [.plainText], delegate: ChatCategoryHeaderDropDelegate(
                targetCategoryID: category.id,
                headerKey: headerKey,
                model: model,
                draggingCategoryID: $draggingCategoryID,
                draggingChatID: $draggingChatID,
                dropTargetHeaderKey: $dropTargetHeaderKey,
                dropTargetChatID: $dropTargetChatID
            ))
            .contextMenu {
                Button("New Chat in \u{201C}\(category.name)\u{201D}", systemImage: "square.and.pencil") {
                    model.askNewChat(categoryID: category.id)
                }
                Divider()
                Button("Rename / Color\u{2026}", systemImage: "pencil") {
                    onEditCategory(category)
                }
                Menu("Color", systemImage: "paintpalette") {
                    ForEach(ChatCategory.defaultPalette, id: \.self) { hex in
                        Button {
                            model.recolorChatCategory(category.id, to: hex)
                        } label: {
                            Label(Self.colorName(for: hex), systemImage: category.colorHex?.caseInsensitiveCompare(hex) == .orderedSame ? "checkmark.circle.fill" : "circle.fill")
                        }
                    }
                }
                if hasManualOrder {
                    Button("Reset Custom Order", systemImage: "arrow.uturn.backward") {
                        model.resetChatOrder(in: category.id)
                    }
                }
                Divider()
                Button("Delete Category", systemImage: "trash", role: .destructive) {
                    model.deleteChatCategory(category.id)
                }
            }

            if !collapsed {
                Divider()
                    .opacity(0.35)
                    .padding(.horizontal, 8)
                Group {
                    if groupChats.isEmpty {
                        Text("Drag chats here")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .contentShape(Rectangle())
                            .onDrop(of: [.plainText], delegate: ChatCategoryHeaderDropDelegate(
                                targetCategoryID: category.id,
                                headerKey: headerKey,
                                model: model,
                                draggingCategoryID: $draggingCategoryID,
                                draggingChatID: $draggingChatID,
                                dropTargetHeaderKey: $dropTargetHeaderKey,
                                dropTargetChatID: $dropTargetChatID
                            ))
                    } else {
                        groupRows(groupChats, in: category.id)
                    }
                }
                .padding(.leading, cardMode ? 6 : 18)
                .padding(.trailing, cardMode ? 6 : 4)
                .padding(.vertical, cardMode ? 6 : 4)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(isTargeted ? Color.accentColor.opacity(0.10) : Color.primary.opacity(0.04))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(isTargeted ? Color.accentColor.opacity(0.75) : Color.primary.opacity(0.09), lineWidth: 1)
        )
        .opacity(draggingCategoryID == category.id ? 0.45 : 1.0)
    }

    // MARK: Uncategorized Section

    @ViewBuilder
    private func uncategorizedSection(groupChats: [MacChatEntry]) -> some View {
        let collapsed = isCollapsed(nil)
        let headerKey = Self.uncategorizedKey
        let isTargeted = dropTargetHeaderKey == headerKey
        let needsAttention = collapsed && groupChats.contains(where: \.isWaitingOnYou)
        let hasManualOrder = !model.chatCategories.chatOrder(for: nil).isEmpty

        VStack(alignment: .leading, spacing: 0) {
            ChatCategoryHeaderRow(
                title: "Uncategorized",
                color: .secondary,
                count: groupChats.count,
                collapsed: collapsed,
                isTargeted: isTargeted,
                needsAttention: needsAttention,
                isDragging: false,
                onToggle: { toggleCollapsed(nil) },
                onAddChat: nil
            )
            .onDrop(of: [.plainText], delegate: ChatCategoryHeaderDropDelegate(
                targetCategoryID: nil,
                headerKey: headerKey,
                model: model,
                draggingCategoryID: $draggingCategoryID,
                draggingChatID: $draggingChatID,
                dropTargetHeaderKey: $dropTargetHeaderKey,
                dropTargetChatID: $dropTargetChatID
            ))
            .contextMenu {
                Button("New Chat", systemImage: "square.and.pencil") { model.askNewChat() }
                if hasManualOrder {
                    Divider()
                    Button("Reset Custom Order", systemImage: "arrow.uturn.backward") {
                        model.resetChatOrder(in: nil)
                    }
                }
            }

            if !collapsed {
                Divider()
                    .opacity(0.35)
                    .padding(.horizontal, 8)
                Group {
                    if groupChats.isEmpty {
                        Text("Drop here to remove category")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .contentShape(Rectangle())
                            .onDrop(of: [.plainText], delegate: ChatCategoryHeaderDropDelegate(
                                targetCategoryID: nil,
                                headerKey: headerKey,
                                model: model,
                                draggingCategoryID: $draggingCategoryID,
                                draggingChatID: $draggingChatID,
                                dropTargetHeaderKey: $dropTargetHeaderKey,
                                dropTargetChatID: $dropTargetChatID
                            ))
                    } else {
                        groupRows(groupChats, in: nil)
                    }
                }
                .padding(.leading, cardMode ? 6 : 18)
                .padding(.trailing, cardMode ? 6 : 4)
                .padding(.vertical, cardMode ? 6 : 4)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(isTargeted ? Color.accentColor.opacity(0.10) : Color.primary.opacity(0.035))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(isTargeted ? Color.accentColor.opacity(0.75) : Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    // MARK: Chat Rows inside a Group

    @ViewBuilder
    private func groupRows(_ groupChats: [MacChatEntry], in categoryID: UUID?) -> some View {
        let groupIDs = groupChats.compactMap { entry -> UUID? in
            if case .local(let chat) = entry { return chat.id }
            return nil
        }
        if cardMode {
            CardRows(items: groupChats, spacing: 6) { entry in
                cell(entry, categoryID, groupIDs)
            }
        } else {
            LazyVStack(alignment: .leading, spacing: 2) {
                ForEach(groupChats) { entry in cell(entry, categoryID, groupIDs) }
            }
        }
    }

    @ViewBuilder
    private func cell(_ entry: MacChatEntry, _ categoryID: UUID?, _ ids: [UUID]) -> some View {
        switch entry {
        case .local(let session): draggableChatCell(session, categoryID: categoryID, groupIDs: ids)
        case .peer(let row): PeerChatCell(row: row, card: cardMode)
        }
    }

    @ViewBuilder
    private func draggableChatCell(_ session: ChatSession, categoryID: UUID?, groupIDs: [UUID]) -> some View {
        let isDropBefore = dropTargetChatID == session.id && draggingChatID != session.id
        rowContent(session)
            .opacity(draggingChatID == session.id ? 0.35 : 1.0)
            .overlay(alignment: .top) {
                if isDropBefore {
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(height: 2.5)
                        .padding(.horizontal, 4)
                        .offset(y: -3)
                }
            }
            .onDrag {
                draggingChatID = session.id
                draggingCategoryID = nil
                return ChatSidebarDrag.chatPayload(session.id)
            }
            .onDrop(of: [.plainText], delegate: ChatItemDropDelegate(
                targetChatID: session.id,
                targetCategoryID: categoryID,
                groupIDs: groupIDs,
                model: model,
                draggingCategoryID: $draggingCategoryID,
                draggingChatID: $draggingChatID,
                dropTargetHeaderKey: $dropTargetHeaderKey,
                dropTargetChatID: $dropTargetChatID
            ))
    }

    private static func colorName(for hex: String) -> String {
        switch hex.uppercased() {
        case "#60A5FA": "Blue"
        case "#34D399": "Green"
        case "#F472B6": "Pink"
        case "#FBBF24": "Amber"
        case "#A78BFA": "Purple"
        case "#FB7185": "Coral"
        case "#2DD4BF": "Teal"
        case "#94A3B8": "Slate"
        default: hex
        }
    }
}

// MARK: - Category Header Row

private struct ChatCategoryHeaderRow: View {
    let title: String
    let color: Color
    let count: Int
    let collapsed: Bool
    let isTargeted: Bool
    let needsAttention: Bool
    let isDragging: Bool
    let onToggle: () -> Void
    let onAddChat: (() -> Void)?

    @State private var hovered = false

    var body: some View {
        HStack(spacing: 6) {
            Button(action: onToggle) {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(collapsed ? 0 : 90))
                        .frame(width: 10)
                    Circle()
                        .fill(color)
                        .frame(width: 7, height: 7)
                    Text(title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(isTargeted ? Color.accentColor : Color.secondary)
                        .lineLimit(1)
                    if needsAttention {
                        Circle()
                            .fill(Color.attention)
                            .frame(width: 6, height: 6)
                            .help("A chat in this category needs you")
                    }
                    Spacer(minLength: 4)
                    Text("\(count)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if let onAddChat {
                Button(action: onAddChat) {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 18, height: 18)
                        .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
                }
                .buttonStyle(.plain)
                .opacity(hovered ? 1 : 0)
                .allowsHitTesting(hovered)
                .help("New chat in \(title)")
                .accessibilityLabel("New chat in \(title)")
            }
        }
        .frame(minHeight: 18)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(hovered && !isTargeted ? Color.primary.opacity(0.035) : .clear)
        )
        .opacity(isDragging ? 0.5 : 1.0)
        .onHover { hovered = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title), \(count) chats")
        .accessibilityValue(collapsed ? "Collapsed" : "Expanded")
    }
}

// MARK: - Drop Delegates

private struct ChatCategoryHeaderDropDelegate: DropDelegate {
    let targetCategoryID: UUID?
    let headerKey: String
    let model: AppModel
    @Binding var draggingCategoryID: UUID?
    @Binding var draggingChatID: UUID?
    @Binding var dropTargetHeaderKey: String?
    @Binding var dropTargetChatID: UUID?

    func dropEntered(info: DropInfo) {
        dropTargetChatID = nil
        if let dragging = draggingCategoryID, let target = targetCategoryID, dragging != target {
            withAnimation(.easeInOut(duration: 0.16)) {
                _ = model.moveChatCategory(from: dragging, to: target)
            }
            return
        }
        if draggingCategoryID == nil {
            dropTargetHeaderKey = headerKey
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        if dropTargetHeaderKey == headerKey { dropTargetHeaderKey = nil }
    }

    func performDrop(info: DropInfo) -> Bool {
        defer {
            draggingCategoryID = nil
            draggingChatID = nil
            dropTargetHeaderKey = nil
            dropTargetChatID = nil
        }
        if draggingCategoryID != nil { return true }
        if let chatID = draggingChatID {
            if let session = model.sessions.first(where: { $0.id == chatID }) {
                withAnimation(.easeInOut(duration: 0.16)) {
                    model.setChatCategory(session, to: targetCategoryID)
                }
                return true
            }
        }
        let providers = info.itemProviders(for: [.plainText])
        guard let provider = providers.first else { return false }
        let target = targetCategoryID
        provider.loadObject(ofClass: NSString.self) { item, _ in
            guard let text = item as? String, let chatID = ChatSidebarDrag.parseChatID(from: text) else { return }
            Task { @MainActor in
                if let session = model.sessions.first(where: { $0.id == chatID }) {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        model.setChatCategory(session, to: target)
                    }
                }
            }
        }
        return true
    }
}

private struct ChatItemDropDelegate: DropDelegate {
    let targetChatID: UUID
    let targetCategoryID: UUID?
    let groupIDs: [UUID]
    let model: AppModel
    @Binding var draggingCategoryID: UUID?
    @Binding var draggingChatID: UUID?
    @Binding var dropTargetHeaderKey: String?
    @Binding var dropTargetChatID: UUID?

    func dropEntered(info: DropInfo) {
        dropTargetHeaderKey = nil
        if let dragging = draggingCategoryID, let target = targetCategoryID, dragging != target {
            withAnimation(.easeInOut(duration: 0.16)) {
                _ = model.moveChatCategory(from: dragging, to: target)
            }
            return
        }
        if draggingCategoryID == nil && draggingChatID != targetChatID {
            dropTargetChatID = targetChatID
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        if dropTargetChatID == targetChatID { dropTargetChatID = nil }
    }

    func performDrop(info: DropInfo) -> Bool {
        defer {
            draggingCategoryID = nil
            draggingChatID = nil
            dropTargetHeaderKey = nil
            dropTargetChatID = nil
        }
        if draggingCategoryID != nil { return true }
        if let chatID = draggingChatID, chatID != targetChatID {
            withAnimation(.easeInOut(duration: 0.16)) {
                model.reorderChat(chatID, in: targetCategoryID, before: targetChatID, currentGroupIDs: groupIDs)
            }
            return true
        }
        let providers = info.itemProviders(for: [.plainText])
        guard let provider = providers.first else { return false }
        let targetCat = targetCategoryID
        let targetChat = targetChatID
        let ids = groupIDs
        provider.loadObject(ofClass: NSString.self) { item, _ in
            guard let text = item as? String, let chatID = ChatSidebarDrag.parseChatID(from: text), chatID != targetChat else { return }
            Task { @MainActor in
                withAnimation(.easeInOut(duration: 0.16)) {
                    model.reorderChat(chatID, in: targetCat, before: targetChat, currentGroupIDs: ids)
                }
            }
        }
        return true
    }
}

// MARK: - Create / Edit Category Sheet

struct ChatCategoryEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    let editing: ChatCategory?
    let onSave: (String, String) -> Void

    @State private var name: String
    @State private var colorHex: String
    @FocusState private var focused: Bool

    init(editing: ChatCategory? = nil, defaultColorHex: String? = nil, onSave: @escaping (String, String) -> Void) {
        self.editing = editing
        self.onSave = onSave
        _name = State(initialValue: editing?.name ?? "")
        _colorHex = State(initialValue: editing?.colorHex ?? defaultColorHex ?? ChatCategory.defaultPalette[0])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(editing == nil ? "New Chat Category" : "Edit Chat Category")
                .font(.headline)
            Text("Visual grouping only — moving a chat into a category never changes its folder or prompt.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("Category name (e.g. Home & Life, Shopping)", text: $name)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit(submit)
            HStack(spacing: 10) {
                ForEach(ChatCategory.defaultPalette, id: \.self) { hex in
                    let picked = colorHex.caseInsensitiveCompare(hex) == .orderedSame
                    Button { colorHex = hex } label: {
                        Circle()
                            .fill(Color(chatCategoryHex: hex))
                            .frame(width: 20, height: 20)
                            .overlay(
                                Circle()
                                    .strokeBorder(Color.primary, lineWidth: picked ? 2 : 0)
                                    .padding(-2)
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Color \(hex)")
                }
            }
            .padding(.vertical, 2)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(editing == nil ? "Create" : "Save", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 340)
        .onAppear { focused = true }
    }

    private func submit() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        onSave(trimmed, colorHex)
        dismiss()
    }
}
